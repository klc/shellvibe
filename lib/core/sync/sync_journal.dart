import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../shared/database/app_database.dart';
import 'sync_row_codec.dart';
import 'sync_row_writer.dart';

/// How long a deleted row stays recoverable.
///
/// Automatic sync carries a mistaken delete to every other device within
/// seconds, which closes the window in which the user could say "wait, that
/// was wrong". The trash reopens it.
const Duration kSyncTrashRetention = Duration(days: 30);

/// The local outbox for automatic sync.
///
/// Every method here is meant to be called **inside the transaction that made
/// the change**. Recording the operation separately would let a crash land the
/// write and lose the operation, and an operation that never existed is a
/// change that silently never syncs.
/// How far a device has got through joining automatic sync.
enum SyncJoinState {
  /// Has not joined. The resting state, and what every device that synced
  /// under the old flow reports -- it never ran a seed step, so claiming it
  /// finished one would be a claim about rows that were never sent.
  none('none'),

  /// The ground is merged in and this device's own rows are queued. Not
  /// finished: they still have to go out.
  applied('applied'),

  /// Joined. Rows sent, ground rewritten.
  done('done');

  const SyncJoinState(this.wireName);

  final String wireName;

  static SyncJoinState fromWireName(String value) {
    for (final state in SyncJoinState.values) {
      if (state.wireName == value) return state;
    }

    // An unknown value means a newer build wrote it. Treating it as `none`
    // repeats a join, which merges and is therefore safe; treating it as
    // `done` would skip one.
    return SyncJoinState.none;
  }
}

final class SyncJournal {
  final AppDatabase db;

  /// This device's id, as the server knows it.
  ///
  /// Written into every version row, because it breaks ties: two devices can
  /// produce the same clock while offline, and the merge rule only has to be
  /// deterministic. Defaults to a local placeholder for a device that has no
  /// account yet, whose operations never leave it.
  final String deviceId;

  final String Function() _newId;

  SyncJournal({
    required this.db,
    this.deviceId = 'local',
    String Function()? newId,
  }) : _newId = newId ?? const Uuid().v4;

  /// Runs [write] and records an `upsert` for the row it touched.
  ///
  /// The write is wrapped rather than followed, so nothing outside this method
  /// needs to remember to record afterwards -- a write that forgets is a
  /// change that silently never syncs.
  ///
  /// The operation carries the whole row, not a field diff: conflicts are
  /// resolved at entity level, so the winning operation has to reconstruct the
  /// row on its own. A diff would leave the losing side's untouched fields
  /// wiped rather than merged.
  Future<T> upsert<T>({
    required String entityType,
    required String entityId,
    required Future<T> Function() write,
  }) => db.transaction(() async {
    final result = await write();

    // The write left no row: there is nothing to tell anyone about, and
    // inventing an operation for it would send a payload that does not exist.
    if (!await SyncRowWriter.exists(db, entityType, entityId)) return result;

    await _recordUpsert(entityType, entityId);

    // An id that is written again is no longer deleted. Leaving the tombstone
    // would make this device drop its own row the next time it reconciled.
    await dropTombstone(entityType: entityType, entityId: entityId);

    return result;
  });

  /// Runs [write], which deletes the row, and records the delete -- along with
  /// everything the database deletes or rewrites on its way out.
  ///
  /// The body is read before [write] runs: after the delete there is nothing
  /// left to keep, and the body is what makes the delete undoable.
  ///
  /// The cascade matters as much as the row itself. Deleting a host takes its
  /// port forwards and bookmarks with it, and deleting an identity leaves
  /// every host that used it with a null. A device that is only told about the
  /// host keeps the orphans forever, and nothing about that looks like a bug
  /// until someone opens the tunnel list on the other device.
  Future<T> delete<T>({
    required String entityType,
    required String entityId,
    required Future<T> Function() write,
  }) => db.transaction(() async {
    final body = await SyncRowCodec.read(db, entityType, entityId);

    // Read both sets of consequences while the rows are still there.
    final cascaded = body == null
        ? const <({String type, String id})>[]
        : await _cascadeTargets(entityType, entityId);
    //
    // The columns nulled by the cascaded rows count too: deleting a workspace
    // takes the jump host of a host filed somewhere else.
    final rewritten = body == null
        ? const <({String type, String id})>[]
        : [
            for (final gone in [(type: entityType, id: entityId), ...cascaded])
              ...await _setNullTargets(gone.type, gone.id),
          ];

    final bodies = <({String type, String id}), String>{
      for (final target in cascaded)
        if (await SyncRowCodec.read(db, target.type, target.id) case final row?)
          target: jsonEncode(row),
    };

    final result = await write();

    // The row was not there to begin with. Recording a delete for it would
    // put a tombstone in the way of an `upsert` that may still be in flight
    // from another device.
    if (body == null) return result;

    await _recordDelete(entityType, entityId, jsonEncode(body));

    for (final entry in bodies.entries) {
      await _recordDelete(entry.key.type, entry.key.id, entry.value);
    }

    // These rows still exist; the database only nulled a column. They are
    // changes like any other, so they go out as upserts.
    for (final target in rewritten.toSet()) {
      if (!await SyncRowWriter.exists(db, target.type, target.id)) continue;

      await _recordUpsert(target.type, target.id);
    }

    return result;
  });

  /// Queues the row as it stands, references this device cannot show
  /// included.
  ///
  /// Those columns read null here because their target is missing, not
  /// because anyone cleared them. Sent as null, the next edit of the row
  /// cleared them on every device.
  Future<void> _recordUpsert(String entityType, String entityId) async {
    final row = (await currentRow(entityType, entityId))!;

    await _write(
      entityType: entityType,
      entityId: entityId,
      operation: 'upsert',
      payload: jsonEncode(row),
    );
    await settle(entityType, entityId, row);
  }

  Future<void> _recordDelete(
    String entityType,
    String entityId,
    String body,
  ) async {
    final clock = await _nextClock();

    await _write(
      entityType: entityType,
      entityId: entityId,
      operation: 'delete',
      payload: null,
      clock: clock,
    );
    await _dropUnresolved(entityType, entityId);

    await db
        .into(db.syncTombstones)
        .insertOnConflictUpdate(
          SyncTombstonesCompanion.insert(
            entityType: entityType,
            entityId: entityId,
            body: Value(body),
            logicalClock: clock,
            deletedAt: DateTime.now(),
          ),
        );
  }

  /// Operations waiting to be sent, oldest first.
  Future<List<PendingOperation>> pending() => (db.select(
    db.pendingOperations,
  )..orderBy([(t) => OrderingTerm.asc(t.logicalClock)])).get();

  /// The operation waiting to be sent for one row, if there is one.
  ///
  /// At most one: [_write] coalesces a row's changes into a single operation.
  Future<PendingOperation?> pendingFor({
    required String entityType,
    required String entityId,
  }) =>
      (db.select(db.pendingOperations)..where(
            (t) =>
                t.entityType.equals(entityType) & t.entityId.equals(entityId),
          ))
          .getSingleOrNull();

  /// Drops [operation] without sending it: something newer replaced the row.
  Future<void> discardPending(PendingOperation operation) => (db.delete(
    db.pendingOperations,
  )..where((t) => t.id.equals(operation.id))).go();

  /// Drops the operations that were accepted by the server.
  ///
  /// Only the rows still holding the clock they were sent with: a row that
  /// changed again while the request was in flight is a newer operation that
  /// has not been sent, and dropping it would lose that change.
  Future<void> clearSent(Iterable<PendingOperation> sent) async {
    for (final operation in sent) {
      await (db.delete(db.pendingOperations)..where(
            (t) =>
                t.id.equals(operation.id) &
                t.logicalClock.equals(operation.logicalClock),
          ))
          .go();
    }
  }

  /// Rows this device deleted that can still be brought back.
  ///
  /// Not one that is back already. A newer edit from another device, or a
  /// restored backup, brings a deleted row back without the trash being
  /// asked, and offering the deleted copy would put it over that edit.
  Future<List<SyncTombstone>> trash() async {
    final entries =
        await (db.select(db.syncTombstones)
              ..where((t) => t.body.isNotNull() & _isTombstone(t))
              ..orderBy([(t) => OrderingTerm.desc(t.deletedAt)]))
            .get();

    return [
      for (final entry in entries)
        if (!await SyncRowWriter.exists(db, entry.entityType, entry.entityId))
          entry,
    ];
  }

  /// Drops the note that a row was deleted here: it is back.
  Future<void> dropTombstone({
    required String entityType,
    required String entityId,
  }) =>
      (db.delete(db.syncTombstones)..where(
            (t) =>
                t.entityType.equals(entityType) & t.entityId.equals(entityId),
          ))
          .go();

  /// Whether what this device holds for a row is the write made at [clock]
  /// by [deviceId], or a later one.
  ///
  /// Entity level last-writer-wins, ordered by `(clock, deviceId)`. The
  /// device id breaks the tie so two devices that produced the same clock
  /// offline still reach the same answer -- determinism is the only thing a
  /// merge rule has to provide.
  ///
  /// The very same write counts as held, unless its row is not here: builds
  /// before this one let a delete from another device take rows along
  /// without keeping what they said.
  Future<bool> covers({
    required String entityType,
    required String entityId,
    required int clock,
    required String deviceId,
    required bool isDelete,
  }) async {
    final version = await versionFor(
      entityType: entityType,
      entityId: entityId,
    );
    if (version == null) return false;
    if (version.logicalClock != clock) return version.logicalClock > clock;

    final byDevice = version.deviceId.compareTo(deviceId);
    if (byDevice != 0) return byDevice > 0;

    return isDelete || await currentRow(entityType, entityId) != null;
  }

  /// The clock a row currently stands at on this device.
  ///
  /// Null for a row that has never taken part in sync, which is the state
  /// every row is in on a device that has just turned it on.
  Future<SyncEntityVersion?> versionFor({
    required String entityType,
    required String entityId,
  }) =>
      (db.select(db.syncEntityVersions)..where(
            (t) =>
                t.entityType.equals(entityType) & t.entityId.equals(entityId),
          ))
          .getSingleOrNull();

  /// Records the clock a row now stands at.
  ///
  /// Called for a local change and for an applied remote operation alike:
  /// both move the row to a new point in the log, and the next comparison has
  /// to see the same thing either way.
  Future<void> setVersion({
    required String entityType,
    required String entityId,
    required int logicalClock,
    required String deviceId,
  }) => db
      .into(db.syncEntityVersions)
      .insertOnConflictUpdate(
        SyncEntityVersionsCompanion.insert(
          entityType: entityType,
          entityId: entityId,
          logicalClock: logicalClock,
          deviceId: deviceId,
        ),
      );

  /// Forgets where a row stands, so the log can say it again.
  Future<void> forgetVersion(String entityType, String entityId) =>
      (db.delete(db.syncEntityVersions)..where(
            (t) =>
                t.entityType.equals(entityType) & t.entityId.equals(entityId),
          ))
          .go();

  /// The tombstone for a row, when this device deleted it.
  ///
  /// Carries the clock the delete was made at, which is what decides whether a
  /// late `upsert` is newer than the delete or older than it.
  Future<SyncTombstone?> tombstoneFor({
    required String entityType,
    required String entityId,
  }) =>
      (db.select(db.syncTombstones)..where(
            (t) =>
                t.entityType.equals(entityType) & t.entityId.equals(entityId),
          ))
          .getSingleOrNull();

  /// Empties the body of every tombstone past [retention], keeping the id.
  ///
  /// The id has to outlive the body: without it a late `upsert` would bring
  /// the row back.
  Future<int> purgeTrash({Duration retention = kSyncTrashRetention}) async {
    final cutoff = DateTime.now().subtract(retention);

    // `<=`, not `<`: timestamps are stored to the second, so a row deleted in
    // the same second as the cutoff would otherwise never expire under a zero
    // retention. At the end of its window is expired.
    final purged =
        (db.update(db.syncTombstones)..where(
              (t) =>
                  t.body.isNotNull() &
                  _isTombstone(t) &
                  t.deletedAt.isSmallerOrEqualValue(cutoff),
            ))
            .write(const SyncTombstonesCompanion(body: Value(null)));

    // What a missing parent keeps out of its table goes at the same age: the
    // parent was deleted, and past the window nobody can put it back.
    final unresolved =
        (db.delete(db.syncTombstones)..where(
              (t) =>
                  _isTombstone(t).not() &
                  t.deletedAt.isSmallerOrEqualValue(cutoff),
            ))
            .go();

    // Bodies older builds kept in the outbox, which nothing reads; see
    // [_write]. Their copy of a deleted row would otherwise outlive the trash
    // for as long as the operation waits to be sent. Queued together with the
    // purge rather than after it: the caller does not wait for either.
    final cleared =
        (db.update(db.pendingOperations)
              ..where((t) => t.beforeImage.isNotNull()))
            .write(const PendingOperationsCompanion(beforeImage: Value(null)));

    return (await Future.wait([purged, cleared, unresolved])).first;
  }

  /// Puts a deleted row back.
  ///
  /// Automatic sync carries a mistaken delete to every other device in
  /// seconds, which closes the window where someone could say "wait, that was
  /// wrong". The trash is what reopens it, and it is local: the row goes back
  /// as an ordinary `upsert` at a new clock, higher than the delete that took
  /// it away, so the other devices see a row being written rather than a
  /// delete being argued with.
  ///
  /// Returns false when the body has already been emptied -- the thirty days
  /// are up, or the trash was emptied by hand -- in which case there is
  /// nothing left to restore. The id stays either way: without it a late
  /// `upsert` from a device that had not heard about the delete would bring
  /// the row back on its own.
  Future<bool> restoreFromTrash({
    required String entityType,
    required String entityId,
  }) async {
    final tombstone = await tombstoneFor(
      entityType: entityType,
      entityId: entityId,
    );

    final body = tombstone?.body;
    if (body == null || body.isEmpty) return false;

    // Back already, since the entry was shown. There is nothing to restore,
    // and the deleted copy must not go over what brought it back.
    if (await SyncRowWriter.exists(db, entityType, entityId)) {
      await dropTombstone(entityType: entityType, entityId: entityId);

      return true;
    }

    final row = jsonDecode(body) as Map<String, dynamic>;

    return db.transaction(() async {
      // Its jump host or parent group may be gone as well, which is no reason
      // not to bring the row back.
      await db.customStatement('PRAGMA defer_foreign_keys = ON;');

      final result = await upsert(
        entityType: entityType,
        entityId: entityId,
        write: () => SyncRowWriter.write(db, entityType, row),
      );
      await clearDanglingSelfReferences();

      // The row could not be written because something it points at is gone
      // as well -- its workspace, or the host a port forward belonged to.
      // Leaving the tombstone alone is right: nothing was restored, and the
      // entry has to stay offerable once the thing it needs comes back.
      if (result.written) await writeUnresolved();

      return result.written;
    });
  }

  /// Empties the trash now, at the user's request.
  Future<int> emptyTrash() =>
      (db.update(db.syncTombstones)
            ..where((t) => t.body.isNotNull() & _isTombstone(t)))
          .write(const SyncTombstonesCompanion(body: Value(null)));

  // -- Rows this device cannot show in full ---------------------------------
  //
  // A row's last write is one thing, what fits in this database another. A
  // host can name an identity that is on a later page, or that another device
  // has deleted; a port forward can belong to a host that is gone. The row is
  // then shown without the reference, or not at all -- and what it said is
  // kept here, so that every device that has seen the same writes shows the
  // same rows whatever order they came in.
  //
  // Kept rather than turned into operations of this device's own. A delete or
  // a cleared column sent on another device's behalf carries a new clock, and
  // would overrule an edit of that row this device has not seen yet.
  //
  // ponytail: kept in `sync_tombstones` under a prefixed type rather than in
  // a table of their own, which would cost a schema version. Give them one if
  // they ever need a column that table does not have.

  static const String _unresolvedPrefix = 'unresolved:';

  static Expression<bool> _isTombstone($SyncTombstonesTable t) =>
      t.entityType.like('$_unresolvedPrefix%').not();

  /// Nullable references, by the codec's column name, and what they point at.
  static const Map<String, Map<String, String>> optionalReferences = {
    'host_groups': {'parentId': 'host_groups'},
    'hosts': {
      'identityId': 'identities',
      'startupSnippetId': 'snippets',
      'jumpHostId': 'hosts',
    },
    'runbook_steps': {'snippetId': 'snippets'},
    'templates': {'onOpenRunbookId': 'runbooks'},
    'template_panes': {
      'startupSnippetId': 'snippets',
      'startupRunbookId': 'runbooks',
    },
    'bookmarks': {'hostId': 'hosts', 'templateId': 'templates'},
  };

  /// What is kept for a row: all of it when the row is not in its table, or
  /// only the references it is shown without.
  Future<Map<String, dynamic>?> _unresolvedFor(
    String entityType,
    String entityId,
  ) async {
    final kept = await tombstoneFor(
      entityType: '$_unresolvedPrefix$entityType',
      entityId: entityId,
    );
    final body = kept?.body;

    return body == null ? null : jsonDecode(body) as Map<String, dynamic>;
  }

  Future<void> _dropUnresolved(String entityType, String entityId) =>
      dropTombstone(
        entityType: '$_unresolvedPrefix$entityType',
        entityId: entityId,
      );

  /// Everything kept, as `{type: {id: body}}`. A snapshot carries it so a
  /// device that starts from there knows the same writes.
  Future<Map<String, Map<String, dynamic>>> unresolvedRows() async {
    final rows = <String, Map<String, dynamic>>{};
    final kept = await (db.select(
      db.syncTombstones,
    )..where((t) => _isTombstone(t).not() & t.body.isNotNull())).get();
    for (final entry in kept) {
      final type = entry.entityType.substring(_unresolvedPrefix.length);
      (rows[type] ??= {})[entry.entityId] = jsonDecode(entry.body!);
    }

    return rows;
  }

  /// The row as its last write left it, or null when it was deleted or never
  /// existed.
  Future<Map<String, dynamic>?> currentRow(
    String entityType,
    String entityId,
  ) async {
    final row = await SyncRowCodec.read(db, entityType, entityId);
    final kept = await _unresolvedFor(entityType, entityId);
    if (row == null) return kept?['id'] == null ? null : kept;
    if (kept == null) return row;

    return {
      ...row,
      for (final column
          in optionalReferences[entityType]?.keys ?? const <String>[])
        if (row[column] == null && kept[column] != null) column: kept[column],
    };
  }

  /// Keeps whatever of [row], the row's last write, its table does not show.
  ///
  /// Returns whether that changed what was kept.
  Future<bool> settle(
    String entityType,
    String entityId,
    Map<String, dynamic> row,
  ) async {
    final shown = await SyncRowCodec.read(db, entityType, entityId);
    final missing = shown == null
        ? row
        : {
            for (final column
                in optionalReferences[entityType]?.keys ?? const <String>[])
              if (row[column] != null && shown[column] == null)
                column: row[column],
          };

    return _keepUnresolved(entityType, entityId, missing);
  }

  Future<bool> _keepUnresolved(
    String entityType,
    String entityId,
    Map<String, dynamic> missing,
  ) async {
    final before = await _unresolvedFor(entityType, entityId);
    if (missing.isEmpty) {
      if (before == null) return false;
      await _dropUnresolved(entityType, entityId);

      return true;
    }

    final body = jsonEncode(missing);
    if (before != null && jsonEncode(before) == body) return false;

    await db
        .into(db.syncTombstones)
        .insert(
          SyncTombstonesCompanion.insert(
            entityType: '$_unresolvedPrefix$entityType',
            entityId: entityId,
            body: Value(body),
            logicalClock: 0,
            deletedAt: DateTime.now(),
          ),
          // The age stays: it says how long the parent has been gone.
          onConflict: DoUpdate(
            (_) => SyncTombstonesCompanion(body: Value(body)),
          ),
        );

    return true;
  }

  /// Ids of every row of [entityType] this device holds, shown or not.
  Future<Set<String>> heldIds(String entityType) async {
    final shown = await db.customSelect('SELECT id FROM $entityType').get();

    return {
      for (final row in shown) row.read<String>('id'),
      ...?(await unresolvedRows())[entityType]?.keys,
    };
  }

  /// Deletes a row another device deleted, keeping what the rows it takes
  /// along, or that pointed at it, last said.
  Future<void> applyDelete(String entityType, String entityId) async {
    final gone = [
      (type: entityType, id: entityId),
      ...await _cascadeTargets(entityType, entityId),
    ];
    final affected = <({String type, String id}), Map<String, dynamic>>{};
    for (final row in gone) {
      for (final target in [row, ...await _setNullTargets(row.type, row.id)]) {
        final current = await currentRow(target.type, target.id);
        if (current != null) affected[target] = current;
      }
    }

    await SyncRowWriter.deleteRow(db, entityType, entityId);
    // Its stored output goes with it, as when it is deleted here.
    if (entityType == 'snippets') {
      await db.runHistoryDao.clear(snippetId: entityId);
    } else if (entityType == 'runbooks') {
      await db.runHistoryDao.clear(runbookId: entityId);
    }

    await _dropUnresolved(entityType, entityId);
    affected.remove(gone.first);
    for (final MapEntry(key: target, value: row) in affected.entries) {
      await settle(target.type, target.id, row);
    }
  }

  /// Clears self-references whose target is not here, keeping what they were.
  /// See [SyncRowWriter.clearDanglingSelfReferences]; returns how many.
  Future<int> clearDanglingSelfReferences() async {
    final dangling = <(String, String, Map<String, dynamic>)>[];
    for (final (table, column) in const [
      ('hosts', 'jump_host_id'),
      ('host_groups', 'parent_id'),
    ]) {
      final rows = await db
          .customSelect(
            'SELECT id FROM $table WHERE $column IS NOT NULL '
            'AND $column NOT IN (SELECT id FROM $table)',
          )
          .get();
      for (final row in rows) {
        final id = row.read<String>('id');
        dangling.add((table, id, (await currentRow(table, id))!));
      }
    }
    if (dangling.isEmpty) return 0;

    await SyncRowWriter.clearDanglingSelfReferences(db);
    for (final (table, id, row) in dangling) {
      await settle(table, id, row);
    }

    return dangling.length;
  }

  /// Writes what was kept and fits now, and returns how many rows changed.
  ///
  /// Run once nothing more is on its way: at the end of a pull or a join.
  Future<int> writeUnresolved() => db.transaction(() async {
    var changed = 0;

    // Again while it helps: a host can wait for a jump host that is itself
    // waiting for its workspace.
    for (var progress = true; progress;) {
      progress = false;
      final kept = await unresolvedRows();
      if (kept.isEmpty) break;
      await db.customStatement('PRAGMA defer_foreign_keys = ON;');

      for (final type in SyncRowCodec.syncableTypes) {
        for (final MapEntry(key: id, value: body)
            in (kept[type] ?? const <String, dynamic>{}).entries) {
          if (!await _fitsBetter(type, body as Map<String, dynamic>)) continue;

          final row = await currentRow(type, id);
          if (row == null) {
            await _dropUnresolved(type, id);
            continue;
          }
          try {
            await SyncRowWriter.write(db, type, row);
            // Kept from an operation nobody had tried to write yet, and
            // malformed. See the same catch in the engine.
            // ignore: avoid_catching_errors
          } on TypeError {
            await _dropUnresolved(type, id);
            continue;
          } on FormatException {
            await _dropUnresolved(type, id);
            continue;
          }
          if (await settle(type, id, row)) {
            changed++;
            progress = true;
          }
        }
      }

      await clearDanglingSelfReferences();
    }

    return changed;
  });

  /// Whether trying [body] again can come to anything: a row that is missing
  /// altogether, or a reference whose target has arrived.
  Future<bool> _fitsBetter(String entityType, Map<String, dynamic> body) async {
    if (body['id'] != null) return true;

    for (final MapEntry(key: column, value: target)
        in (optionalReferences[entityType] ?? const {}).entries) {
      final id = body[column];
      if (id is String && await SyncRowWriter.exists(db, target, id)) {
        return true;
      }
    }

    return false;
  }

  /// The clocks this device is working from, creating the row on first use.
  Future<SyncStateData> readState() async {
    final existing = await (db.select(
      db.syncState,
    )..where((t) => t.id.equals(1))).getSingleOrNull();

    if (existing != null) return existing;

    await db
        .into(db.syncState)
        .insert(
          const SyncStateCompanion(id: Value(1)),
          mode: InsertMode.insertOrIgnore,
        );

    return (db.select(db.syncState)..where((t) => t.id.equals(1))).getSingle();
  }

  /// Adopts a clock seen from elsewhere.
  ///
  /// Lamport: this device's clock never goes backwards, and the next change it
  /// makes is ordered after everything it has seen.
  Future<void> observeClock(int clock) async {
    final state = await readState();
    if (clock <= state.lastSeenClock) return;

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      SyncStateCompanion(lastSeenClock: Value(clock)),
    );
  }

  /// Queues an `upsert` for every syncable row this device has never recorded
  /// a version for, and returns how many.
  ///
  /// This is what a device brings to a sync it is joining. Rows written before
  /// sync existed produced no operation -- nothing was listening -- so they
  /// live only on this device, and `push()` sends the outbox rather than the
  /// database. Without this step a desktop with sixty hosts switches sync on
  /// and sends nothing at all, and every other device sees an account that
  /// looks empty.
  ///
  /// Rows that already carry a version are skipped, which is exactly the rows
  /// the ground just wrote. Sending those back would spend the write budget
  /// re-uploading what was just downloaded.
  ///
  /// A clock per row, each above the ground's, so a row the ground did not
  /// carry wins over anything the ground said at the time it was taken. Not
  /// one clock for the batch: a server that pages by clock cannot split a
  /// page inside one, so of a hundred-and-fifty rows sharing a clock the
  /// other devices received the first hundred and never the rest. Rows go in
  /// dependency order, so a parent's clock is below its children's.
  ///
  /// Call inside the transaction that applies the ground. Queued separately,
  /// a crash in between leaves a device that believes it has joined and has
  /// not sent anything.
  /// [queue] false records the versions without queueing anything to send.
  /// That is the first device's case: it has just written the ground, so the
  /// rows are already where a joining device will find them, and sending them
  /// again would spend the write budget telling nobody something they can
  /// already read. The versions are still needed -- a row standing at no clock
  /// loses to any operation that mentions it, however old.
  Future<int> seedUnversioned({bool queue = true}) async {
    var seeded = 0;

    for (final entityType in SyncRowCodec.syncableTypes) {
      final rows = await db.customSelect('SELECT id FROM $entityType').get();

      for (final row in rows) {
        final entityId = row.read<String>('id');

        final version = await versionFor(
          entityType: entityType,
          entityId: entityId,
        );
        if (version != null) continue;

        final payload = await SyncRowCodec.read(db, entityType, entityId);
        if (payload == null) continue;

        if (queue) {
          await _write(
            entityType: entityType,
            entityId: entityId,
            operation: 'upsert',
            payload: jsonEncode(payload),
          );
        } else {
          await setVersion(
            entityType: entityType,
            entityId: entityId,
            logicalClock: await _nextClock(),
            deviceId: deviceId,
          );
        }

        seeded++;
      }
    }

    return seeded;
  }

  /// Queues a row the account may not have, at the clock it already stands
  /// at. A row that is gone goes out as the delete it was.
  ///
  /// For a device joining an account it has synced with before. Not at a new
  /// clock: the content is as old as its version says, and must go on losing
  /// to an edit made since that this device has not seen.
  ///
  /// Never a row at clock zero. That is what a vault reset leaves an identity
  /// at after emptying it: a copy that is only waiting for the account's.
  Future<void> offer({
    required String entityType,
    required String entityId,
  }) async {
    final version = await versionFor(
      entityType: entityType,
      entityId: entityId,
    );
    if (version == null ||
        version.logicalClock == 0 ||
        await pendingFor(entityType: entityType, entityId: entityId) != null) {
      return;
    }

    final row = await currentRow(entityType, entityId);
    await db
        .into(db.pendingOperations)
        .insert(
          PendingOperationsCompanion.insert(
            id: _newId(),
            entityType: entityType,
            entityId: entityId,
            operation: row == null ? 'delete' : 'upsert',
            payload: Value(row == null ? null : jsonEncode(row)),
            logicalClock: version.logicalClock,
            createdAt: DateTime.now(),
          ),
        );
  }

  /// Drops the queued operation the log turned out to have already.
  Future<void> confirmSent({
    required String entityType,
    required String entityId,
    required int clock,
    required String deviceId,
  }) async {
    final pending = await pendingFor(
      entityType: entityType,
      entityId: entityId,
    );
    if (pending == null || pending.logicalClock != clock) return;

    final version = await versionFor(
      entityType: entityType,
      entityId: entityId,
    );
    if (version?.logicalClock == clock && version?.deviceId == deviceId) {
      await discardPending(pending);
    }
  }

  /// Puts this device's name on the versions of everything queued.
  ///
  /// Operations go out under it, and the row here has to stand where they put
  /// it on the other devices: a row offered again was last written by another
  /// one, and a change made before signing in was recorded without a name.
  Future<void> claimPending() => db.customUpdate(
    'UPDATE sync_entity_versions SET device_id = ? WHERE EXISTS ('
    'SELECT 1 FROM pending_operations p '
    'WHERE p.entity_type = sync_entity_versions.entity_type '
    'AND p.entity_id = sync_entity_versions.entity_id '
    'AND p.logical_clock = sync_entity_versions.logical_clock)',
    variables: [Variable.withString(deviceId)],
    updates: {db.syncEntityVersions},
  );

  /// How far this device has got through joining.
  Future<SyncJoinState> readJoinState() async =>
      SyncJoinState.fromWireName((await readState()).joinState);

  Future<void> writeJoinState(SyncJoinState state) async {
    await readState();

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      SyncStateCompanion(joinState: Value(state.wireName)),
    );
  }

  /// Forgets what ties this device to the account it synced with, so the next
  /// join starts from nothing.
  ///
  /// The versions go because the seed step skips every row that has one: left
  /// in place, rows the old account already held would never reach the new
  /// one. The outbox was meant for the old account, and the cursors are
  /// positions in its log. The clock stays, because it only moves forward. So
  /// does the trash, which is the user's to empty.
  ///
  /// Only for another account. A device added to the same one again needs the
  /// versions: they say which rows here are newer than the ones the ground
  /// carries. Without them the ground went over every edit made since it was
  /// written, and brought back what had been deleted.
  Future<void> forgetAccount() => db.transaction(() async {
    await db.delete(db.syncEntityVersions).go();
    await db.delete(db.pendingOperations).go();
    await (db.delete(
      db.syncTombstones,
    )..where((t) => _isTombstone(t).not())).go();
    await rewindPull();
    await writeJoinState(SyncJoinState.none);
  });

  /// Marks the log as pulled through [clock].
  ///
  /// Only ever called after the operations it covers are durably written. A
  /// cursor advanced first turns an interrupted sync into permanent data loss:
  /// the skipped operations are never offered again.
  Future<void> acknowledgePull(int clock) async {
    await observeClock(clock);

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      SyncStateCompanion(pulledThroughClock: Value(clock)),
    );
  }

  /// Marks the log as pulled through position [seq], having seen clocks up
  /// to [maxClock] on the way.
  ///
  /// The same rule as [acknowledgePull]: only after the operations it covers
  /// are durably written. Neither cursor moves backwards: a server that
  /// answers below a position already acknowledged would otherwise replay the
  /// log over newer edits.
  ///
  /// The clock cursor comes along. Nothing pages by it while a position is
  /// held, but a restore compares against it and a pull that has lost its
  /// position is judged by it. Left where the upgrade found it, both would
  /// reach back past everything pulled since.
  Future<void> acknowledgePullSeq(int seq, {required int maxClock}) async {
    await observeClock(maxClock);

    final state = await readState();
    final current = state.pulledThroughSeq;

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      SyncStateCompanion(
        pulledThroughSeq: Value(
          current != null && seq < current ? current : seq,
        ),
        pulledThroughClock: Value(
          maxClock > state.pulledThroughClock
              ? maxClock
              : state.pulledThroughClock,
        ),
      ),
    );
  }

  /// Sets where a restored snapshot leaves the position cursor.
  ///
  /// [seq] null forgets it, and the next pull starts again from the clock
  /// cursor. Otherwise it never moves backwards, for the reason the clock
  /// does not: an older snapshot restored on purpose must not replay a log
  /// this device has already applied past.
  Future<void> restorePullSeq(int? seq) async {
    final state = await readState();
    final current = state.pulledThroughSeq;
    if (seq != null && current != null && seq <= current) return;

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      SyncStateCompanion(pulledThroughSeq: Value(seq)),
    );
  }

  /// Sends the next pull back to the start of the log.
  ///
  /// For a join, which sets the cursors to where its ground was taken and
  /// reads on from there. And for a build that syncs a table the build before
  /// it did not: that one stepped over the table's operations and moved its
  /// cursors past them.
  /// Replaying is safe -- everything else loses to the version rows it already
  /// wrote -- and a log pruned past the start answers with an expired cursor,
  /// which joins again from the ground.
  Future<void> rewindPull() async {
    await readState();

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      const SyncStateCompanion(
        pulledThroughClock: Value(0),
        pulledThroughSeq: Value(null),
      ),
    );
  }

  Future<int> _nextClock() async {
    final state = await readState();
    final next = state.lastSeenClock + 1;

    await (db.update(db.syncState)..where((t) => t.id.equals(1))).write(
      SyncStateCompanion(lastSeenClock: Value(next)),
    );

    return next;
  }

  /// Writes one operation, replacing any pending operation for the same row.
  ///
  /// Replacing rather than appending is the coalescing rule: with entity level
  /// last-writer-wins the intermediate states mean nothing to any receiver, so
  /// sending them would spend a 30-per-minute write budget on states nobody
  /// applies.
  ///
  /// `before_image` is no longer written. Nothing ever read it, and on a
  /// device whose outbox does not drain -- sync switched off -- it kept the
  /// body of a deleted identity, secrets included, long after the trash had
  /// let it go.
  Future<void> _write({
    required String entityType,
    required String entityId,
    required String operation,
    required String? payload,
    int? clock,
  }) async {
    final existing =
        await (db.select(db.pendingOperations)..where(
              (t) =>
                  t.entityType.equals(entityType) & t.entityId.equals(entityId),
            ))
            .getSingleOrNull();

    if (existing != null) {
      await (db.delete(
        db.pendingOperations,
      )..where((t) => t.id.equals(existing.id))).go();
    }

    final assigned = clock ?? await _nextClock();

    await db
        .into(db.pendingOperations)
        .insert(
          PendingOperationsCompanion.insert(
            id: _newId(),
            entityType: entityType,
            entityId: entityId,
            operation: operation,
            payload: Value(payload),
            logicalClock: assigned,
            createdAt: DateTime.now(),
          ),
        );

    // The row now stands at this clock. Recording it here rather than leaving
    // it implied by the outbox is what survives the send: a cleared outbox
    // would otherwise leave this device with no idea what clock its own row
    // carries, and it would accept every incoming operation.
    await setVersion(
      entityType: entityType,
      entityId: entityId,
      logicalClock: assigned,
      deviceId: deviceId,
    );
  }

  /// Rows the database deletes when their parent goes, by foreign key.
  ///
  /// Mirrors `ON DELETE CASCADE` in the schema. Kept as data rather than
  /// discovered at run time: SQLite does not report what a cascade removed, so
  /// the only way to record those deletes is to know what they will be.
  static const Map<String, List<(String, String)>> cascades = {
    'workspaces': [
      ('identities', 'workspace_id'),
      ('vault_env_vars', 'workspace_id'),
      ('host_groups', 'workspace_id'),
      ('hosts', 'workspace_id'),
      ('snippets', 'workspace_id'),
      ('runbooks', 'workspace_id'),
      ('templates', 'workspace_id'),
      ('bookmarks', 'workspace_id'),
    ],
    'hosts': [
      ('host_group_members', 'host_id'),
      ('port_forward_rules', 'host_id'),
      ('bookmarks', 'host_id'),
    ],
    'host_groups': [('host_group_members', 'group_id')],
    'runbooks': [('runbook_steps', 'runbook_id')],
    'templates': [
      ('template_panes', 'template_id'),
      ('bookmarks', 'template_id'),
    ],
  };

  /// Rows the database rewrites when their parent goes, by foreign key.
  ///
  /// Mirrors `ON DELETE SET NULL`. These rows survive with a column cleared,
  /// so they are ordinary changes and go out as upserts.
  static const Map<String, List<(String, String)>> setNulls = {
    'host_groups': [('host_groups', 'parent_id')],
    'identities': [('hosts', 'identity_id')],
    'hosts': [('hosts', 'jump_host_id')],
    'snippets': [
      ('hosts', 'startup_snippet_id'),
      ('template_panes', 'startup_snippet_id'),
      ('runbook_steps', 'snippet_id'),
    ],
    'runbooks': [
      ('templates', 'on_open_runbook_id'),
      ('template_panes', 'startup_runbook_id'),
    ],
  };

  /// Everything a delete of [entityType]/[entityId] takes with it, including
  /// what those rows take with them in turn.
  Future<List<({String type, String id})>> _cascadeTargets(
    String entityType,
    String entityId,
  ) async {
    final found = <({String type, String id})>[];
    final seen = <String>{'$entityType/$entityId'};
    var frontier = [(type: entityType, id: entityId)];

    while (frontier.isNotEmpty) {
      final next = <({String type, String id})>[];

      for (final parent in frontier) {
        for (final (childTable, column)
            in cascades[parent.type] ?? const <(String, String)>[]) {
          for (final id in await _idsWhere(childTable, column, parent.id)) {
            if (!seen.add('$childTable/$id')) continue;

            final child = (type: childTable, id: id);
            found.add(child);
            next.add(child);
          }
        }
      }

      frontier = next;
    }

    return found;
  }

  Future<List<({String type, String id})>> _setNullTargets(
    String entityType,
    String entityId,
  ) async {
    final targets = <({String type, String id})>[];

    for (final (table, column)
        in setNulls[entityType] ?? const <(String, String)>[]) {
      for (final id in await _idsWhere(table, column, entityId)) {
        // A row that points at itself is the row being deleted.
        if (table == entityType && id == entityId) continue;

        targets.add((type: table, id: id));
      }
    }

    return targets;
  }

  /// Ids in [table] whose [column] holds [value].
  ///
  /// Raw SQL because the table and column are values here, not types. Both
  /// come from the constant maps above and never from a caller.
  Future<List<String>> _idsWhere(
    String table,
    String column,
    String value,
  ) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM $table WHERE $column = ?',
          variables: [Variable.withString(value)],
        )
        .get();

    return rows.map((r) => r.read<String>('id')).toList();
  }
}
