import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/api/api_exception.dart';
import 'package:shellvibe/core/sync/e2ee_cloud_sync_service.dart';
import 'package:shellvibe/core/sync/sync_engine.dart';
import 'package:shellvibe/core/sync/sync_journal.dart';
import 'package:shellvibe/core/sync/sync_row_codec.dart';
import 'package:shellvibe/features/cloud_backup/data/cloud_backup_api.dart';
import 'package:shellvibe/features/cloud_backup/domain/cloud_backup_service.dart';
import 'package:shellvibe/features/cloud_backup/domain/sync_join_service.dart';
import 'package:shellvibe/features/cloud_backup/domain/sync_snapshot_service.dart';
import 'package:shellvibe/features/vault/data/vault_key_service.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/database/tables.dart' show hostGroupMemberId;
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

import '../../../support/fast_crypto.dart';
import '../../../support/in_memory_operation_log.dart';

/// Whether every device of an account ends up holding the same thing.
///
/// Two and three devices make random changes, sync at random moments through
/// a log that ends its pages where it likes, leave the account, carry on
/// changing things and are added back, and the account is reset under them.
/// At the end each one is compared with
/// what the changes themselves say the answer is: for every row its latest
/// write by `(clock, device)`, shown as far as the rows it needs exist. Being
/// equal to each other would not be enough -- three devices that all lost the
/// same edit are.
///
/// A failure prints its seed. `SYNC_SEEDS=400 SYNC_FIRST_SEED=1000` runs
/// more, or others.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final runs = int.parse(Platform.environment['SYNC_SEEDS'] ?? '10');
  final first = int.parse(Platform.environment['SYNC_FIRST_SEED'] ?? '0');

  for (final devices in [2, 3]) {
    for (final cap in [null, 7]) {
      test('$devices devices converge on the latest write of every row, '
          'pages of ${cap ?? 100}', () async {
        final failures = <String>[];
        for (var seed = first; seed < first + runs; seed++) {
          final failure = await _Account(seed, cap).run(devices);
          if (failure != null) failures.add(failure);
        }

        expect(failures, isEmpty, reason: '${failures.length} of $runs seeds');
      }, timeout: const Timeout(Duration(minutes: 5)));
    }
  }
}

const _passphrase = 'a joining passphrase';

typedef _Write = ({int clock, String device, Map<String, dynamic>? row});

final class _Account {
  _Account(this.seed, int? pageCap)
    : random = Random(seed),
      log = InMemoryOperationLog()..pageCap = pageCap;

  final int seed;
  final Random random;
  final InMemoryOperationLog log;
  final _Vault vault = _Vault();
  final Uint8List syncKey = BackupEnvelope().generateSyncKey();

  /// The latest write of every row, as `type/id`, by whoever made it.
  final Map<String, _Write> latest = {};
  final List<String> trace = [];
  var _ids = 0;

  Future<String?> run(int count) async {
    FlutterSecureStorage.setMockInitialValues({});
    final devices = [
      for (var i = 0; i < count; i++)
        await _Device.open(String.fromCharCode(97 + i), this),
    ];

    try {
      for (var step = 0; step < 60; step++) {
        final device = devices[random.nextInt(devices.length)];
        await _step(device);
        await _record(device);

        // The account's encryption reset from the web panel: the snapshot and
        // the log are gone, and what the devices hold is all there is.
        if (random.nextInt(60) == 0) {
          vault.stored.clear();
          log.operations.clear();
          for (final d in devices) {
            await d.journal.writeJoinState(SyncJoinState.none);
            d.away = true;
          }
          trace.add('reset');
        }
      }
      for (final device in devices) {
        await device.join();
        await _record(device);
      }
      for (var round = 0; round < 3; round++) {
        for (final device in devices) {
          await device.engine.syncOnce();
        }
      }

      final expected = _expected();
      final differences = [
        for (final device in devices)
          ..._compare(device.id, expected, await device.rows()),
      ];

      return differences.isEmpty
          ? null
          : 'seed $seed:\n  ${differences.take(8).join('\n  ')}\n'
                '  ${trace.join('; ')}';
    } on Object catch (e, stack) {
      return 'seed $seed threw $e\n$stack\n  ${trace.join('; ')}';
    } finally {
      for (final device in devices) {
        await device.db.close();
      }
    }
  }

  /// Notes every write that now stands on [device] under its own name.
  Future<void> _record(_Device device) async {
    final versions = await (device.db.select(
      device.db.syncEntityVersions,
    )..where((v) => v.deviceId.equals(device.id))).get();
    for (final v in versions) {
      final key = '${v.entityType}/${v.entityId}';
      final known = latest[key];
      if (known != null) {
        final byClock = v.logicalClock.compareTo(known.clock);
        final order = byClock != 0
            ? byClock
            : device.id.compareTo(known.device);
        if (order <= 0) continue;
      }
      latest[key] = (
        clock: v.logicalClock,
        device: device.id,
        row: await device.journal.currentRow(v.entityType, v.entityId),
      );
    }
  }

  static const Map<String, List<(String, String)>> _needs = {
    'identities': [('workspaceId', 'workspaces')],
    'snippets': [('workspaceId', 'workspaces')],
    'host_groups': [('workspaceId', 'workspaces')],
    'hosts': [('workspaceId', 'workspaces')],
    'runbooks': [('workspaceId', 'workspaces')],
    'bookmarks': [('workspaceId', 'workspaces')],
    'host_group_members': [('hostId', 'hosts'), ('groupId', 'host_groups')],
    'port_forward_rules': [('hostId', 'hosts')],
    'runbook_steps': [('runbookId', 'runbooks')],
  };

  /// What the writes in [latest] come to in a database.
  Map<String, String> _expected() {
    final shown = <String, Map<String, dynamic>>{};
    for (final type in SyncRowCodec.syncableTypes) {
      for (final MapEntry(:key, :value) in latest.entries) {
        final row = value.row;
        if (row == null || !key.startsWith('$type/')) continue;
        final needs = _needs[type] ?? const [];
        if (needs.every((n) => shown.containsKey('${n.$2}/${row[n.$1]}'))) {
          shown[key] = {...row};
        }
      }
    }
    for (final MapEntry(:key, value: row) in shown.entries.toList()) {
      final references =
          SyncJournal.optionalReferences[key.split('/').first] ?? const {};
      for (final MapEntry(key: column, value: target) in references.entries) {
        if (!shown.containsKey('$target/${row[column]}')) row[column] = null;
      }
      if (key.startsWith('bookmarks/') &&
          row['hostId'] == null &&
          row['templateId'] == null) {
        shown.remove(key);
      }
    }

    return shown.map((key, row) => MapEntry(key, jsonEncode(row)));
  }

  static List<String> _compare(
    String device,
    Map<String, String> expected,
    Map<String, String> actual,
  ) => [
    for (final key in {...expected.keys, ...actual.keys})
      if (expected[key] != actual[key])
        '$device $key: expected ${expected[key]}, has ${actual[key]}',
  ];

  Future<void> _step(_Device d) async {
    final db = d.db;
    final id = '${d.id}${_ids++}';
    Future<String?> any(String table) async {
      final rows = await db
          .customSelect('SELECT id FROM $table ORDER BY id')
          .get();

      return rows.isEmpty
          ? null
          : rows[random.nextInt(rows.length)].read<String>('id');
    }

    Future<String?> maybe(String table) async =>
        random.nextBool() ? any(table) : null;
    void did(String what) => trace.add('${d.id} $what');

    switch (random.nextInt(30)) {
      case 0 || 1 || 2:
        final workspace = await any('workspaces');
        if (workspace == null) return;
        final jump = await maybe('hosts');
        final identity = await maybe('identities');
        final snippet = await maybe('snippets');
        await db.hostsDao.insertHost(
          HostsCompanion.insert(
            id: 'h$id',
            workspaceId: workspace,
            label: 'h$id',
            hostname: 'h$id',
            jumpHostId: Value(jump),
            identityId: Value(identity),
            startupSnippetId: Value(snippet),
            createdAt: DateTime(2026),
          ),
        );
        did('+h$id in $workspace jump=$jump id=$identity snip=$snippet');
      case 3 || 4:
        final host = await any('hosts');
        if (host == null) return;
        await db.hostsDao.updateHostById(
          host,
          HostsCompanion(label: Value('edit $id')),
        );
        did('edit $host "$id"');
      case 5:
        final host = await any('hosts');
        if (host == null) return;
        final identity = await maybe('identities');
        await db.hostsDao.updateHostById(
          host,
          HostsCompanion(identityId: Value(identity)),
        );
        did('$host id=$identity');
      case 6:
        final host = await any('hosts');
        if (host == null) return;
        await db.hostsDao.deleteHost(host);
        did('-$host');
      case 7:
        final workspace = await any('workspaces');
        if (workspace == null) return;
        await db.identitiesDao.insertIdentity(
          IdentitiesCompanion.insert(
            id: 'i$id',
            workspaceId: workspace,
            title: 'i$id',
            username: 'u',
            authType: 'key',
            createdAt: DateTime(2026),
          ),
        );
        did('+i$id in $workspace');
      case 8:
        final identity = await any('identities');
        if (identity == null) return;
        random.nextBool()
            ? await db.identitiesDao.deleteIdentity(identity)
            : await db.identitiesDao.updateIdentityById(
                identity,
                IdentitiesCompanion(title: Value('edit $id')),
              );
        did('delete or edit $identity');
      case 9:
        final workspace = await any('workspaces');
        if (workspace == null) return;
        await db.snippetsDao.insertSnippet(
          SnippetsCompanion.insert(
            id: 's$id',
            workspaceId: workspace,
            title: 's$id',
            code: 'uptime',
          ),
        );
        did('+s$id');
      case 10:
        final snippet = await any('snippets');
        if (snippet == null) return;
        await db.snippetsDao.deleteSnippet(snippet);
        did('-$snippet');
      case 11 || 12:
        final host = await any('hosts');
        if (host == null) return;
        await db.tunnelsDao.insertRule(
          PortForwardRulesCompanion.insert(
            id: 'p$id',
            hostId: host,
            type: 'local',
            localPort: _ids,
          ),
        );
        did('+p$id on $host');
      case 13:
        final rule = await any('port_forward_rules');
        if (rule == null) return;
        final row = (await db.tunnelsDao.getRuleById(rule))!;
        await db.tunnelsDao.updateRule(
          row.toCompanion(false).copyWith(localPort: Value(1000 + _ids)),
        );
        did('edit $rule');
      case 14:
        final workspace = await any('workspaces');
        if (workspace == null) return;
        final parent = await maybe('host_groups');
        await d.journal.upsert(
          entityType: 'host_groups',
          entityId: 'g$id',
          write: () => db
              .into(db.hostGroups)
              .insert(
                HostGroupsCompanion.insert(
                  id: 'g$id',
                  workspaceId: workspace,
                  name: 'g$id',
                  parentId: Value(parent),
                ),
              ),
        );
        did('+g$id parent=$parent');
      case 15:
        final group = await any('host_groups');
        if (group == null) return;
        await d.journal.delete(
          entityType: 'host_groups',
          entityId: group,
          write: () =>
              (db.delete(db.hostGroups)..where((g) => g.id.equals(group))).go(),
        );
        did('-$group');
      case 16:
        final host = await any('hosts');
        final group = await any('host_groups');
        if (host == null || group == null) return;
        final member = hostGroupMemberId(host, group);
        await d.journal.upsert(
          entityType: 'host_group_members',
          entityId: member,
          write: () => db
              .into(db.hostGroupMembers)
              .insertOnConflictUpdate(
                HostGroupMembersCompanion.insert(
                  id: member,
                  hostId: host,
                  groupId: group,
                ),
              ),
        );
        did('tag $host $group');
      case 17:
        final workspace = await any('workspaces');
        final host = await any('hosts');
        if (workspace == null || host == null) return;
        await db.bookmarksDao.insertBookmark(
          BookmarksCompanion.insert(
            id: 'b$id',
            workspaceId: workspace,
            hostId: Value(host),
            createdAt: DateTime(2026),
          ),
        );
        did('+b$id on $host');
      case 18:
        final workspace = await any('workspaces');
        if (workspace == null) return;
        await db.runbooksDao.insertRunbook(
          RunbooksCompanion.insert(
            id: 'r$id',
            workspaceId: workspace,
            title: 'r$id',
            createdAt: DateTime(2026),
          ),
        );
        did('+r$id');
      case 19:
        final runbook = await any('runbooks');
        if (runbook == null) return;
        final snippet = await maybe('snippets');
        await db.runbooksDao.replaceSteps(runbook, [
          for (var i = 0; i < 2; i++)
            RunbookStepsCompanion.insert(
              id: 't$id-$i',
              runbookId: runbook,
              stepOrder: i,
              command: 'step $id',
              snippetId: Value(snippet),
            ),
        ]);
        did('steps t$id of $runbook snip=$snippet');
      case 20:
        final runbook = await any('runbooks');
        if (runbook == null) return;
        await db.runbooksDao.deleteRunbook(runbook);
        did('-$runbook');
      case 21:
        await db.workspacesDao.insertWorkspace(
          WorkspacesCompanion.insert(
            id: 'w$id',
            name: 'w$id',
            createdAt: DateTime(2026),
          ),
        );
        did('+w$id');
      case 22:
        final workspace = await any('workspaces');
        if (workspace == null) return;
        if (workspace == 'default' || random.nextBool()) {
          await db.workspacesDao.updateWorkspaceName(workspace, 'edit $id');
          did('edit $workspace');
        } else {
          await d.journal.delete(
            entityType: 'workspaces',
            entityId: workspace,
            write: () => (db.delete(
              db.workspaces,
            )..where((w) => w.id.equals(workspace))).go(),
          );
          did('-$workspace');
        }
      case 23:
        final trash = await d.journal.trash();
        if (trash.isEmpty) return;
        final entry = trash[random.nextInt(trash.length)];
        final done = await d.journal.restoreFromTrash(
          entityType: entry.entityType,
          entityId: entry.entityId,
        );
        did('restore ${entry.entityType}/${entry.entityId} $done');
      case 24:
        if (d.away) return;
        // What removing the device from the account does; see
        // `SyncNotifier.leaveAccount`. Builds up to 1.16 forgot the versions
        // and the outbox as well, so there the outbox is sent first: what it
        // held is lost to a device that already left that way.
        if (random.nextBool()) {
          await d.journal.writeJoinState(SyncJoinState.none);
          did('leaves');
        } else {
          await d.engine.syncOnce();
          await d.journal.forgetAccount();
          did('leaves, forgetting its versions');
        }
        d.away = true;
      case 25:
        if (d.away) return;
        await d.writeGround();
        did('writes the ground');
      default:
        if (d.away) {
          await d.join();
          did('joins');
        } else {
          await d.engine.syncOnce();
          did('syncs');
        }
    }
  }
}

final class _Device {
  _Device._(this.id, this.account, this.db, this.engine, this.joining);

  final String id;
  final _Account account;
  final AppDatabase db;
  final SyncEngine engine;
  final SyncJoinService joining;

  /// Not in the account: never joined, or removed from it since.
  bool away = true;

  SyncJournal get journal => db.syncJournal!;

  static Future<_Device> open(String id, _Account account) async {
    final db = AppDatabase(NativeDatabase.memory());
    final journal = SyncJournal(db: db, deviceId: id);
    db.syncJournal = journal;
    final vaultKeys = VaultKeyService(
      encryptionEngine: fastEncryptionEngine(),
      secureStorageService: SecureStorageService(),
    );
    await vaultKeys.getDek();

    String? pendingUpload;
    ({int revision, int clock})? mark;
    var uploads = 0;
    final engine = SyncEngine(
      db: db,
      journal: journal,
      api: account.log,
      syncKey: SecretKey(account.syncKey),
      vaultKey: vaultKeys.getDek,
    );

    return _Device._(
      id,
      account,
      db,
      engine,
      SyncJoinService(
        db: db,
        journal: journal,
        engine: engine,
        ground: SyncSnapshotService(
          backups: CloudBackupService(
            api: account.vault,
            sync: E2EECloudSyncService(
              vaultKeyService: vaultKeys,
              cryptoEngine: fastEncryptionEngine(),
            ),
            readPendingUploadId: () async => pendingUpload,
            writePendingUploadId: (value) async => pendingUpload = value,
            newUploadId: () => '$id-${uploads++}',
          ),
          readMark: () async => mark,
          writeMark: ({required int revision, required int clock}) async =>
              mark = (revision: revision, clock: clock),
        ),
      ),
    );
  }

  Future<void> join() async {
    final result = await joining.join(
      secret: _passphrase,
      deviceId: id,
      maxSizeBytes: 0,
      syncKey: account.syncKey,
    );
    if (!result.succeeded) throw StateError('${result.message}');
    if (result.unreadable > 0) throw StateError('unreadable operations');
    away = false;
  }

  Future<void> writeGround() => joining.ground.write(
    db: db,
    passphrase: _passphrase,
    deviceId: id,
    maxSizeBytes: 0,
    syncKey: account.syncKey,
  );

  Future<Map<String, String>> rows() async => {
    for (final type in SyncRowCodec.syncableTypes)
      for (final row in await db.customSelect('SELECT id FROM $type').get())
        '$type/${row.read<String>('id')}': jsonEncode(
          await SyncRowCodec.read(db, type, row.read<String>('id')),
        ),
  };
}

/// The sync vault, in memory, refusing a write on top of an old revision.
final class _Vault implements VaultTransport {
  final List<BackupRevision> stored = [];

  @override
  VaultKind get kind => VaultKind.sync;

  @override
  Future<VaultHead> head() async => VaultHead(
    id: 'vault',
    currentRevision: stored.length,
    currentHash: stored.isEmpty ? null : stored.last.ciphertextSha256,
    updatedAt: stored.isEmpty ? null : DateTime.now(),
  );

  @override
  Future<List<BackupRevision>> revisions() async =>
      stored.reversed.toList(growable: false);

  @override
  Future<BackupRevision> revision(int revision) async =>
      stored.firstWhere((r) => r.revision == revision);

  @override
  Future<BackupRevision> upload({
    required int baseRevision,
    required String uploadId,
    required String deviceId,
    required int schemaVersion,
    required int encryptionVersion,
    required String ciphertext,
    required String ciphertextSha256,
  }) async {
    if (baseRevision != stored.length) {
      throw ApiException(
        statusCode: 409,
        code: ApiErrorCode.syncConflict,
        message: 'The base revision does not match current vault head.',
        details: {'current_revision': stored.length},
      );
    }
    final written = BackupRevision(
      id: 'rev-${stored.length + 1}',
      revision: stored.length + 1,
      baseRevision: baseRevision,
      deviceId: deviceId,
      schemaVersion: schemaVersion,
      encryptionVersion: encryptionVersion,
      ciphertextSha256: ciphertextSha256,
      sizeBytes: ciphertext.length,
      ciphertext: ciphertext,
    );
    stored.add(written);

    return written;
  }

  @override
  Future<void> deleteVault() async => stored.clear();
}
