import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/crypto/encryption_engine.dart';
import 'package:shellvibe/core/sync/backup_envelope.dart';
import 'package:shellvibe/core/sync/backup_scope.dart';
import 'package:shellvibe/core/sync/sync_aliases.dart';
import 'package:shellvibe/core/sync/sync_engine.dart';
import 'package:shellvibe/core/sync/sync_journal.dart';
import 'package:shellvibe/core/sync/sync_row_writer.dart';
import 'package:shellvibe/features/cloud_backup/data/sync_operations_api.dart';
import 'package:shellvibe/features/vault/data/vault_key_service.dart';
import 'package:shellvibe/shared/database/app_database.dart';

import '../../../support/in_memory_operation_log.dart';

/// Two devices, one log, and the question the whole design turns on: do they
/// end up holding the same thing?
///
/// The log is in memory because the interesting behaviour is convergence, not
/// request plumbing. Everything else -- the sync key, the aliases, the
/// ciphertext, the clocks -- is the real implementation.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late InMemoryOperationLog log;
  late SecretKey syncKey;

  setUp(() {
    log = InMemoryOperationLog();
    syncKey = SecretKey(BackupEnvelope().generateSyncKey());
  });

  /// One device: its own database, journal and engine over the shared log.
  ///
  /// Every device gets a vault key of its own, as a real one does.
  /// [vaultKey] replaces the lookup, to stand in for a locked vault.
  Future<_Device> device(
    String id, {
    BackupScope? scope,
    Future<SecretKey> Function()? vaultKey,
  }) async {
    final db = AppDatabase(NativeDatabase.memory());
    final journal = SyncJournal(db: db, deviceId: id);
    db.syncJournal = journal;

    addTearDown(db.close);

    final dek = SecretKey(EncryptionEngine().generateKey());

    return _Device(
      db: db,
      journal: journal,
      dek: dek,
      engine: SyncEngine(
        db: db,
        journal: journal,
        api: log,
        syncKey: syncKey,
        scope: scope ?? BackupScope.full,
        vaultKey: vaultKey ?? () async => dek,
      ),
    );
  }

  /// [original] as the server could rewrite it: every field outside the
  /// ciphertext is the server's to change.
  SyncOperationDto rewritten(
    SyncOperationDto original, {
    String? operation,
    String? deviceId,
    int? logicalClock,
    String? encryptedPayload,
  }) => SyncOperationDto(
    id: original.id,
    deviceId: deviceId ?? original.deviceId,
    logicalClock: logicalClock ?? original.logicalClock,
    entityType: original.entityType,
    entityId: original.entityId,
    operation: operation ?? original.operation,
    encryptedPayload: encryptedPayload ?? original.encryptedPayload,
  );

  group('convergence', () {
    test('a host written on one device arrives on the other', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1', label: 'web');

      await a.engine.syncOnce();
      await b.engine.syncOnce();

      final host = await b.host('h1');

      expect(host, isNotNull);
      expect(host!.label, 'web');
      expect(host.hostname, 'h1.example.com');
    });

    test('a delete travels too', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      await a.deleteHost('h1');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      expect(await b.host('h1'), isNull);
    });

    test('both devices reach the same row after concurrent edits', () async {
      // Offline on both sides, then both come back. The rule only has to be
      // deterministic -- whichever side loses, both must agree on it.
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1', label: 'from a');
      await b.writeHost('h1', label: 'from b');

      await a.engine.push();
      await b.engine.push();

      await a.engine.pull();
      await b.engine.pull();

      final fromA = await a.host('h1');
      final fromB = await b.host('h1');

      expect(
        fromA!.label,
        fromB!.label,
        reason: 'The two devices swapped values instead of converging.',
      );
      // Same clock, so the device id decides. Which one wins does not matter;
      // that both pick the same one does.
      expect(fromA.label, 'from b');
    });

    test('the higher clock wins', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1', label: 'first');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      // b now knows a's clock, so its edit is ordered after it.
      await b.writeHost('h1', label: 'second');
      await b.engine.syncOnce();
      await a.engine.syncOnce();

      expect((await a.host('h1'))!.label, 'second');
    });

    test('a device does not apply its own operations back', () async {
      final a = await device('device-a');

      await a.writeHost('h1', label: 'mine');
      await a.engine.push();

      // Change it again locally, then pull: the echo of the first operation
      // must not put the old label back.
      await a.writeHost('h1', label: 'newer');
      await a.engine.pull();

      expect((await a.host('h1'))!.label, 'newer');
    });
  });

  group('deletes and resurrection', () {
    test('a late upsert does not bring back a deleted row', () async {
      // The failure that turns up in every write-up of a home-grown sync:
      // delete and rewrite processed out of order.
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      // b edits while a deletes, and a's delete is the later clock.
      await b.writeHost('h1', label: 'still here');
      await b.engine.push();

      await a.engine.pull();
      await a.deleteHost('h1');
      await a.engine.push();

      await a.engine.pull();

      expect(
        await a.host('h1'),
        isNull,
        reason: 'The row this device deleted came back.',
      );
    });
  });

  group('category switches', () {
    test(
      'a device with identities off neither sends nor applies them',
      () async {
        final a = await device('device-a');
        final b = await device(
          'device-b',
          scope: BackupScope.of(const [BackupCategory.hosts]),
        );

        await a.writeIdentity('i1');
        await a.writeHost('h1');
        await a.engine.syncOnce();

        await b.engine.syncOnce();

        expect(await b.db.select(b.db.identities).get(), isEmpty);
        expect(await b.host('h1'), isNotNull);
      },
    );

    test('a host arrives without the identity that was filtered out', () async {
      // The nullable reference is cleared rather than failing the write. The
      // host works; it simply has no credentials on this device.
      final a = await device('device-a');
      final b = await device(
        'device-b',
        scope: BackupScope.of(const [BackupCategory.hosts]),
      );

      await a.writeIdentity('i1');
      await a.writeHost('h1', identityId: 'i1');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      expect((await b.host('h1'))!.identityId, isNull);
    });
  });

  group('identity secrets', () {
    test('arrive under the receiving device\'s own vault key', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeIdentity('i1', password: 'hunter2');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      final stored = (await b.identity('i1'))!.passwordEncrypted!;
      expect(await b.open(stored), 'hunter2');
      expect(
        () => a.open(stored),
        throwsA(anything),
        reason: 'still under the sending device\'s key',
      );
    });

    test('a vault variable does too', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeEnvVar('e1', value: 's3cret');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      final stored = await (b.db.select(
        b.db.vaultEnvVars,
      )..where((v) => v.id.equals('e1'))).getSingle();
      expect(await b.open(stored.valueEncrypted), 's3cret');
    });

    test('never reach the server in the clear', () async {
      final a = await device('device-a');

      await a.writeIdentity('i1', password: 'hunter2');
      await a.engine.push();

      expect(
        log.operations.single.encryptedPayload,
        isNot(contains('hunter2')),
      );
    });

    test('behind a locked vault nothing is applied or acknowledged', () async {
      final a = await device('device-a');
      var locked = true;
      final bKey = SecretKey(EncryptionEngine().generateKey());
      final b = await device(
        'device-b',
        vaultKey: () async {
          if (locked) throw StateError('vault locked');
          return bKey;
        },
      );

      await a.writeIdentity('i1', password: 'hunter2');
      await a.writeHost('h1', identityId: 'i1');
      await a.engine.syncOnce();

      await expectLater(b.engine.pull(), throwsStateError);
      expect(await b.host('h1'), isNull);
      expect((await b.journal.readState()).pulledThroughSeq, isNull);

      locked = false;
      await b.engine.pull();

      expect((await b.host('h1'))!.identityId, 'i1');
      final stored = (await b.identity('i1'))!.passwordEncrypted!;
      expect(
        await EncryptionEngine().decrypt(
          encryptedBase64: stored,
          secretKey: bKey,
        ),
        'hunter2',
      );
    });

    test('a locked vault holds back sending, not receiving', () async {
      // An identity waiting in the outbox used to stop the whole pass, so a
      // device left locked never saw another host arrive either.
      final a = await device('device-a');
      var locked = true;
      late final _Device b;
      b = await device(
        'device-b',
        vaultKey: () async {
          if (locked) throw const VaultLockedException();
          return b.dek;
        },
      );

      await b.writeIdentity('i1', password: 'hunter2');
      await a.writeHost('h1');
      await a.engine.syncOnce();

      await expectLater(
        b.engine.syncOnce(),
        throwsA(isA<VaultLockedException>()),
      );
      expect(await b.host('h1'), isNotNull);
      expect(await b.journal.pending(), hasLength(1));
      expect(log.operations.where((o) => o.deviceId == 'device-b'), isEmpty);

      // Sent after a has already pulled past its clock, and it still has to
      // arrive: that is what paging by position is for.
      locked = false;
      await b.engine.syncOnce();
      await a.engine.syncOnce();

      final stored = (await a.identity('i1'))!.passwordEncrypted!;
      expect(await a.open(stored), 'hunter2');
    });
  });

  group('the log', () {
    test('a pruned cursor asks for the snapshot instead', () async {
      final a = await device('device-a');

      log.expireCursors = true;

      await expectLater(a.engine.pull(), throwsA(isA<SyncCursorExpired>()));
    });

    test('an operation sent late still arrives', () async {
      // b's edit is recorded at clock 1 and sent only after a has pulled
      // through clock 2. Paged by clock, a would never be offered it.
      final a = await device('device-a');
      final b = await device('device-b');

      await b.writeHost('late', label: 'from b');
      await a.writeHost('h1');
      await a.writeHost('h2');
      await a.engine.syncOnce();
      await b.engine.syncOnce();
      await a.engine.syncOnce();

      expect((await a.host('late'))!.label, 'from b');
    });

    test('an empty log still gives a position to start from', () async {
      final a = await device('device-a');

      await a.engine.pull();

      expect((await a.journal.readState()).pulledThroughSeq, 0);
    });

    test('a server that pages by clock is still followed by clock', () async {
      final a = await device('device-a');
      final b = await device('device-b');
      log.answersByClock = true;

      await a.writeHost('h1');
      await a.engine.syncOnce();
      await b.engine.pull();

      final state = await b.journal.readState();
      expect(await b.host('h1'), isNotNull);
      expect(state.pulledThroughClock, greaterThan(0));
      expect(state.pulledThroughSeq, isNull);
    });

    test('the cursor only moves after the rows are written', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1');
      await a.engine.syncOnce();

      final before = (await b.journal.readState()).pulledThroughSeq;
      await b.engine.pull();
      final after = (await b.journal.readState()).pulledThroughSeq;

      expect(before, isNull);
      expect(after, greaterThan(0));
      expect(await b.host('h1'), isNotNull);
    });

    test('a pull by position moves the clock cursor too', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1');
      await a.writeHost('h2');
      await a.engine.syncOnce();
      await b.engine.pull();

      final state = await b.journal.readState();
      expect(state.pulledThroughSeq, isNotNull);
      expect(state.pulledThroughClock, state.lastSeenClock);
      expect(state.pulledThroughClock, greaterThan(0));
    });

    test(
      'a page that ends inside a clock does not lose the rest of it',
      () async {
        // Two devices, each on its own counter, so both produce a clock 1 and
        // both produce a clock 2. The page cap then lands in the middle of the
        // clock 2 pair -- and an exclusive cursor moved to 2 would ask for
        // everything *after* it next time, leaving the other half of the pair
        // in a part of the log nobody asks for again.
        final b = await device('device-b');
        final c = await device('device-c');

        await b.writeHost('b1');
        await b.writeHost('b2');
        await c.writeHost('c1');
        await c.writeHost('c2');

        await b.engine.push();
        await c.engine.push();

        // Positions have no ties; this is the clock-paged log of an older
        // server, and the arithmetic that still has to cope with it.
        log.answersByClock = true;
        log.pageCap = 3;

        final d = await device('device-d');
        final result = await d.engine.pull();

        // Four rows, and at least four applications: the operations that
        // shared the boundary clock are read again on the next page and
        // written a second time. Idempotent, and the price of not losing one.
        expect(result.pulled, greaterThanOrEqualTo(4));
        for (final id in ['b1', 'b2', 'c1', 'c2']) {
          expect(await d.host(id), isNotNull, reason: '$id never arrived');
        }
      },
    );

    test(
      'operations this device cannot open are counted, not hidden',
      () async {
        final a = await device('device-a');

        await a.writeHost('h1');
        await a.writeHost('h2');
        await a.engine.push();

        final other = AppDatabase(NativeDatabase.memory());
        addTearDown(other.close);
        final otherJournal = SyncJournal(db: other, deviceId: 'device-c');
        other.syncJournal = otherJournal;

        final stranger = SyncEngine(
          db: other,
          journal: otherJournal,
          api: log,
          syncKey: SecretKey(BackupEnvelope().generateSyncKey()),
        );

        final result = await stranger.pull();

        // Skipped rather than fatal -- a rotated key or an operation that does
        // not belong to this account must not stop the pass -- and counted,
        // because silence here is a device that syncs forever and never sees
        // anything.
        expect(result.unreadable, 2);
        expect(result.pulled, 0);
        expect(await other.select(other.hosts).get(), isEmpty);
      },
    );

    test('the server cannot turn an upsert into a delete', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1', label: 'first');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      await a.writeHost('h1', label: 'second');
      await a.engine.push();
      log.operations.last = rewritten(log.operations.last, operation: 'delete');

      final result = await b.engine.pull();

      expect(result.unreadable, 1);
      expect((await b.host('h1'))!.label, 'first');
    });

    test('the server cannot raise a clock or swap the device', () async {
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1', label: 'first');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      // b's own edit, later than anything a has sent.
      await b.writeHost('h1', label: 'from b');

      await a.writeHost('h1', label: 'from a');
      await a.engine.push();
      final sent = log.operations.last;
      log.operations
        ..removeLast()
        ..add(rewritten(sent, logicalClock: sent.logicalClock + 1000))
        ..add(rewritten(sent, deviceId: 'device-z'));

      final result = await b.engine.pull();

      expect(result.unreadable, 2);
      expect((await b.host('h1'))!.label, 'from b');
    });

    group('operations from builds that did not seal them', () {
      /// [sealed] as a pre-1.6.0 build sent it: the same authentic body,
      /// without the sealed kind, device and clock.
      Future<String> unsealed(SyncOperationDto sealed) async {
        final crypto = EncryptionEngine();
        final body =
            jsonDecode(
                    await crypto.decrypt(
                      encryptedBase64: sealed.encryptedPayload,
                      secretKey: syncKey,
                    ),
                  )
                  as Map<String, dynamic>
              ..remove('o')
              ..remove('d')
              ..remove('c');

        return crypto.encrypt(plaintext: jsonEncode(body), secretKey: syncKey);
      }

      test('cannot be served as a delete', () async {
        final a = await device('device-a');
        final b = await device('device-b');

        await a.writeHost('h1', label: 'live');
        await a.engine.syncOnce();
        await b.engine.syncOnce();

        final sent = log.operations.last;
        log.operations.add(
          rewritten(
            sent,
            operation: 'delete',
            deviceId: 'device-old',
            logicalClock: 1 << 40,
            encryptedPayload: await unsealed(sent),
          ),
        );

        final result = await b.engine.pull();

        expect(result.unreadable, 1);
        expect((await b.host('h1'))!.label, 'live');
      });

      test('cannot put back an older copy of a row', () async {
        final a = await device('device-a');
        final b = await device('device-b');

        await a.writeHost('h1', label: 'old');
        await a.engine.push();
        final old = log.operations.last;

        await a.writeHost('h1', label: 'new');
        await a.engine.syncOnce();
        await b.engine.syncOnce();

        log.operations.add(
          rewritten(
            old,
            deviceId: 'device-old',
            logicalClock: 1 << 40,
            encryptedPayload: await unsealed(old),
          ),
        );

        await b.engine.pull();

        expect((await b.host('h1'))!.label, 'new');
      });

      test('still bring a row this device has not seen, and lose to the next '
          'edit', () async {
        // What a device still on an older build sends, and the reason they
        // are not refused outright.
        final a = await device('device-a');
        final b = await device('device-b');

        await a.writeHost('h1', label: 'from an old build');
        await a.engine.push();
        final sent = log.operations.removeLast();
        log.operations.add(
          rewritten(
            sent,
            deviceId: 'device-old',
            logicalClock: 1 << 40,
            encryptedPayload: await unsealed(sent),
          ),
        );

        await b.engine.pull();
        expect((await b.host('h1'))!.label, 'from an old build');

        await a.writeHost('h1', label: 'edited since');
        await a.engine.push();
        await b.engine.pull();

        expect(
          (await b.host('h1'))!.label,
          'edited since',
          reason: 'the server\'s clock was not taken as the row\'s version',
        );
      });
    });

    test('an upsert that carries no row is skipped, not fatal', () async {
      // An operation from a build that did not seal its kind, flipped from
      // delete to upsert. It used to throw inside the apply transaction and
      // fail the same page on every pull after it.
      final a = await device('device-a');
      final b = await device('device-b');

      await a.writeHost('h1');
      await a.engine.syncOnce();
      await b.engine.syncOnce();

      final aliases = SyncAliases(syncKey: syncKey);
      log.operations.add(
        SyncOperationDto(
          id: 'legacy-1',
          deviceId: 'device-old',
          logicalClock: 50,
          entityType: await aliases.forType('hosts'),
          entityId: await aliases.forEntity(
            entityType: 'hosts',
            entityId: 'h1',
          ),
          operation: 'upsert',
          encryptedPayload: await EncryptionEngine().encrypt(
            plaintext: jsonEncode({'t': 'hosts', 'i': 'h1'}),
            secretKey: syncKey,
          ),
        ),
      );
      await a.writeHost('h2');
      await a.engine.push();

      final result = await b.engine.pull();

      expect(result.unreadable, 1);
      expect(await b.host('h2'), isNotNull, reason: 'the log moved on');
    });

    test('the server never sees a table name or a row id', () async {
      final a = await device('device-a');

      await a.writeHost('production-db', label: 'production');
      await a.engine.push();

      final stored = log.operations.single;

      expect(stored.entityType, isNot(contains('hosts')));
      expect(stored.entityId, isNot(contains('production')));
      expect(stored.encryptedPayload, isNot(contains('production')));
      expect(stored.entityType.length, 32);
    });
  });

  group('what the log cannot be trusted with', () {
    /// An operation sealed under the account's key, as a device would send
    /// it, but with contents no build of this app writes.
    Future<SyncOperationDto> sealed({
      required String type,
      required String id,
      required int clock,
      Map<String, Object?>? row,
      String from = 'device-x',
    }) async {
      final aliases = SyncAliases(syncKey: syncKey);

      return SyncOperationDto(
        id: 'raw-$type-$id-$clock',
        deviceId: from,
        logicalClock: clock,
        entityType: await aliases.forType(type),
        entityId: await aliases.forEntity(entityType: type, entityId: id),
        operation: 'upsert',
        encryptedPayload: await EncryptionEngine().encrypt(
          plaintext: jsonEncode({
            't': type,
            'i': id,
            'o': 'upsert',
            'd': from,
            'c': clock,
            'r': row,
          }),
          secretKey: syncKey,
        ),
      );
    }

    test('a clock the server wrote alone moves neither clock nor cursor '
        'out of reach', () async {
      // Anyone holding the account's token can push, sync key or not. An
      // operation nobody can open used to drag the Lamport clock to its
      // value -- every later edit overflowing -- and, paged by clock, the
      // cursor past everything any device will ever send.
      final a = await device('device-a');
      final b = await device('device-b');
      log.answersByClock = true;

      await a.writeHost('h1');
      await a.engine.push();
      log.operations.add(
        const SyncOperationDto(
          id: 'forged',
          deviceId: 'device-x',
          logicalClock: 1 << 62,
          entityType: 'x',
          entityId: 'y',
          operation: 'upsert',
          encryptedPayload: 'not sealed under any key',
        ),
      );

      await b.engine.pull();
      final state = await b.journal.readState();
      expect(state.lastSeenClock, lessThan(1 << 20));
      expect(state.pulledThroughClock, lessThan(1 << 20));

      // And the log is still followed past it.
      await a.engine.syncOnce();
      await a.writeHost('h2');
      await a.engine.push();
      await b.engine.pull();
      expect(await b.host('h2'), isNotNull);
    });

    test(
      'a table this build does not know is not counted as unreadable',
      () async {
        // The count exists to say the key does not match the account. An
        // operation from a newer build is readable; reporting it that way sent
        // the user after a key problem they did not have.
        final b = await device('device-b');
        log.operations.add(
          await sealed(
            type: 'future_table',
            id: 'f1',
            clock: 5,
            row: {'id': 'f1'},
          ),
        );

        final result = await b.engine.pull();

        expect(result.unreadable, 0);
        expect(result.skipped, 1);
      },
    );

    test('a row missing a required field is skipped, not fatal', () async {
      // It threw inside the apply transaction, rolled the page back and
      // failed the same way on every pull after it.
      final a = await device('device-a');
      final b = await device('device-b');

      log.operations.add(
        await sealed(
          type: 'hosts',
          id: 'bad',
          clock: 5,
          row: {'id': 'bad', 'workspaceId': 'default'},
        ),
      );
      await a.writeHost('h1');
      await a.engine.push();

      await b.engine.pull();

      expect(await b.host('bad'), isNull);
      expect(await b.host('h1'), isNotNull, reason: 'the log moved on');
    });

    test('a child sent ahead of its parent is written once the parent '
        'arrives on a later page', () async {
      // Renamed before it was sent, the workspace is coalesced to a clock
      // above the host created in it. With a page boundary between them the
      // host was skipped for good: the cursor had already moved past it.
      final a = await device('device-a');
      final b = await device('device-b');

      await a.db.workspacesDao.insertWorkspace(
        WorkspacesCompanion.insert(
          id: 'w2',
          name: 'Two',
          createdAt: DateTime.now(),
        ),
      );
      await a.db.hostsDao.insertHost(
        HostsCompanion.insert(
          id: 'h1',
          workspaceId: 'w2',
          label: 'h1',
          hostname: 'h1.example.com',
          createdAt: DateTime.now(),
        ),
      );
      await a.db.workspacesDao.updateWorkspaceName('w2', 'Renamed');
      await a.engine.push();

      log.pageCap = 1;
      await b.engine.pull();

      expect(await b.host('h1'), isNotNull);
      final version = await b.journal.versionFor(
        entityType: 'hosts',
        entityId: 'h1',
      );
      expect(version?.deviceId, 'device-a');
    });

    test(
      'a seeded join reaches every row on a server that pages by clock',
      () async {
        // One clock for the whole seed, and a server that cannot end a page
        // inside a clock: the other devices received the first hundred rows
        // and never the rest.
        final a = await device('device-a');
        final b = await device('device-b');
        log.answersByClock = true;

        for (var i = 0; i < 150; i++) {
          await a.db
              .into(a.db.hosts)
              .insert(
                HostsCompanion.insert(
                  id: 'h$i',
                  workspaceId: 'default',
                  label: 'h$i',
                  hostname: 'h$i.example.com',
                  createdAt: DateTime.now(),
                ),
              );
        }
        await a.journal.seedUnversioned();
        await a.engine.push();

        await b.engine.pull();

        expect(await b.db.select(b.db.hosts).get(), hasLength(150));
      },
    );
  });

  group('rows that name one that is not here', () {
    Future<void> link(
      _Device d, {
      Value<String?> jump = const Value.absent(),
    }) => d.db.hostsDao.updateHostById(
      'h1',
      HostsCompanion(jumpHostId: jump, label: const Value('linked')),
    );

    test('keep the reference across a page boundary', () async {
      // The bastion was added last, so it is on a later page. The reference
      // was cleared with the first one, and the next edit made here cleared
      // it on every device.
      final a = await device('device-a');
      final b = await device('device-b');
      await a.writeHost('h1');
      await a.engine.push();
      await a.writeHost('bastion');
      await link(a, jump: const Value('bastion'));
      // The order a seed can leave them in: the bastion after its user.
      final [bastion, h1] = (await a.journal.pending()).toList();
      await a.journal.discardPending(h1);
      await a.journal.discardPending(bastion);
      for (final o in [h1, bastion]) {
        await a.db.into(a.db.pendingOperations).insert(o);
        await a.engine.push();
      }

      log.pageCap = 1;
      await b.engine.pull();
      expect((await b.host('h1'))!.jumpHostId, 'bastion');

      await b.db.hostsDao.updateHostById(
        'h1',
        const HostsCompanion(label: Value('renamed')),
      );
      await b.engine.syncOnce();
      await a.engine.syncOnce();
      expect((await a.host('h1'))!.label, 'renamed');
      expect((await a.host('h1'))!.jumpHostId, 'bastion');
    });

    test('are still waiting after a restart, and an edit keeps what they '
        'say', () async {
      final a = await device('device-a');
      final b = await device('device-b');
      await a.writeHost('bastion');
      await a.writeHost('h1');
      await link(a, jump: const Value('bastion'));
      final late = (await a.journal.pending()).firstWhere(
        (o) => o.entityId == 'bastion',
      );
      await a.journal.discardPending(late);
      await a.engine.push();
      await b.engine.pull();
      expect((await b.host('h1'))!.jumpHostId, isNull);

      // Edited here while the bastion is still on its way, by a user who
      // cannot have cleared what was never shown.
      await b.db.hostsDao.updateHostById(
        'h1',
        const HostsCompanion(label: Value('renamed')),
      );

      // Another engine over the same database: a restart.
      final restarted = SyncEngine(
        db: b.db,
        journal: b.journal,
        api: log,
        syncKey: syncKey,
        vaultKey: () async => b.dek,
      );
      await a.db.into(a.db.pendingOperations).insert(late);
      await a.engine.push();
      await restarted.syncOnce();
      expect((await b.host('h1'))!.jumpHostId, 'bastion');

      await a.engine.pull();
      expect((await a.host('h1'))!.label, 'renamed');
      expect((await a.host('h1'))!.jumpHostId, 'bastion');
    });

    test('a child of a row deleted elsewhere comes back with it', () async {
      // Added on b while a was deleting the host, and unknown there. It went
      // with the host on every device but was written off on none, so the
      // three disagreed about it once the host was restored.
      final a = await device('device-a');
      final b = await device('device-b');
      final c = await device('device-c');
      await a.writeHost('h1');
      for (final d in [a, b, c]) {
        await d.engine.syncOnce();
      }
      await b.db.tunnelsDao.insertRule(
        PortForwardRulesCompanion.insert(
          id: 'p1',
          hostId: 'h1',
          type: 'local',
          localPort: 8080,
        ),
      );
      await b.engine.push();
      await c.engine.pull();
      await a.db.hostsDao.deleteHost('h1');
      for (final d in [a, b, c]) {
        await d.engine.syncOnce();
        expect(await d.db.tunnelsDao.getRuleById('p1'), isNull);
      }

      await a.journal.restoreFromTrash(entityType: 'hosts', entityId: 'h1');
      for (final d in [a, b, c, a]) {
        await d.engine.syncOnce();
      }
      for (final d in [a, b, c]) {
        expect(await d.db.tunnelsDao.getRuleById('p1'), isNotNull);
      }
    });
  });

  group('this device\'s own operations', () {
    test('coming back never touch a change waiting to be sent', () async {
      final a = await device('device-a');
      await a.writeHost('h1', label: 'sent');
      await a.writeHost('h2', label: 'sent');
      await a.engine.push();
      await a.writeHost('h1', label: 'waiting');
      await a.db.hostsDao.deleteHost('h2');
      final waiting = await a.journal.pending();

      // Even from the very start of the log.
      await a.journal.rewindPull();
      final result = await a.engine.pull();

      expect(result.pulled, 0);
      expect((await a.host('h1'))!.label, 'waiting');
      expect(await a.host('h2'), isNull);
      expect(await a.journal.pending(), waiting);
    });

    test('a late edit that beats a delete empties its place in the '
        'trash', () async {
      final a = await device('device-a');
      final b = await device('device-b');
      await a.writeHost('h1', label: 'first');
      await a.engine.syncOnce();
      await b.engine.syncOnce();
      await b.writeHost('pad');
      await b.writeHost('h1', label: 'edited on b');
      await a.db.hostsDao.deleteHost('h1');
      for (final d in [a, b, a]) {
        await d.engine.syncOnce();
      }

      expect((await a.host('h1'))!.label, 'edited on b');
      expect(
        await a.journal.tombstoneFor(entityType: 'hosts', entityId: 'h1'),
        isNull,
      );
    });
  });

  group('rows from another build', () {
    test('a column the sender does not know is left as it is', () async {
      // A phone one release behind renames a runbook. Its row has no
      // `variables`, `tags` or `defaultHostIds`, and writing it as null wiped
      // them on the desktop.
      final b = await device('device-b');

      final full = {
        'id': 'r1',
        'workspaceId': 'default',
        'title': 'Deploy',
        'description': null,
        'createdAt': DateTime(2026).toIso8601String(),
        'defaultHostIds': '["h1"]',
        'variables': '[{"name":"TOKEN","secret":true}]',
        'tags': '["prod"]',
      };
      await SyncRowWriter.write(b.db, 'runbooks', full);

      await SyncRowWriter.write(b.db, 'runbooks', {
        for (final MapEntry(:key, :value) in full.entries)
          if (!const {'defaultHostIds', 'variables', 'tags'}.contains(key))
            key: value,
        'title': 'Deploy v2',
      });

      final runbook = await (b.db.select(
        b.db.runbooks,
      )..where((r) => r.id.equals('r1'))).getSingle();
      expect(runbook.title, 'Deploy v2');
      expect(runbook.defaultHostIds, '["h1"]');
      expect(runbook.variables, '[{"name":"TOKEN","secret":true}]');
      expect(runbook.tags, '["prod"]');
    });

    test('a column sent as null is still cleared', () async {
      final b = await device('device-b');
      final row = {
        'id': 's1',
        'workspaceId': 'default',
        'title': 'ls',
        'code': 'ls',
        'tags': null,
        'variables': '[{"name":"X"}]',
      };
      await SyncRowWriter.write(b.db, 'snippets', row);
      await SyncRowWriter.write(b.db, 'snippets', {...row, 'variables': null});

      final snippet = await (b.db.select(
        b.db.snippets,
      )..where((s) => s.id.equals('s1'))).getSingle();
      expect(snippet.variables, isNull);
    });

    test('a host edited where identities are off keeps its identity '
        'everywhere else', () async {
      // The device that does not sync identities holds the host without
      // one. Its next edit of the host sent that null, and every other
      // device lost the identity the host logs in with.
      final a = await device('device-a');
      final b = await device(
        'device-b',
        scope: BackupScope.of(const [BackupCategory.hosts]),
      );

      await a.writeIdentity('i1');
      await a.writeHost('h1', identityId: 'i1');
      await a.engine.syncOnce();
      await b.engine.syncOnce();
      expect((await b.host('h1'))!.identityId, isNull);

      await b.writeHost('h1', label: 'renamed on b');
      await b.engine.syncOnce();
      await a.engine.syncOnce();

      final onA = await a.host('h1');
      expect(onA!.label, 'renamed on b');
      expect(onA.identityId, 'i1');
    });
  });
}

/// One device's database, journal and engine.
final class _Device {
  final AppDatabase db;
  final SyncJournal journal;
  final SyncEngine engine;

  /// This device's vault key.
  final SecretKey dek;

  const _Device({
    required this.db,
    required this.journal,
    required this.engine,
    required this.dek,
  });

  Future<Identity?> identity(String id) => (db.select(
    db.identities,
  )..where((i) => i.id.equals(id))).getSingleOrNull();

  /// Decrypts [ciphertext] with this device's vault key.
  Future<String> open(String ciphertext) =>
      EncryptionEngine().decrypt(encryptedBase64: ciphertext, secretKey: dek);

  Future<void> writeEnvVar(String id, {required String value}) async {
    final sealed = await EncryptionEngine().encrypt(
      plaintext: value,
      secretKey: dek,
    );
    await db.syncJournal!.upsert(
      entityType: 'vault_env_vars',
      entityId: id,
      write: () => db
          .into(db.vaultEnvVars)
          .insert(
            VaultEnvVarsCompanion.insert(
              id: id,
              workspaceId: 'default',
              name: 'TOKEN_$id',
              valueEncrypted: sealed,
              createdAt: DateTime.now(),
            ),
          ),
    );
  }

  Future<Host?> host(String id) =>
      (db.select(db.hosts)..where((h) => h.id.equals(id))).getSingleOrNull();

  Future<void> writeHost(
    String id, {
    String label = 'host',
    String? identityId,
  }) async {
    final existing = await host(id);

    if (existing == null) {
      await db.hostsDao.insertHost(
        HostsCompanion.insert(
          id: id,
          workspaceId: 'default',
          label: label,
          hostname: '$id.example.com',
          identityId: Value(identityId),
          createdAt: DateTime.now(),
        ),
      );
    } else {
      await db.hostsDao.updateHostById(
        id,
        HostsCompanion(
          label: Value(label),
          identityId: Value(identityId ?? existing.identityId),
        ),
      );
    }
  }

  Future<void> deleteHost(String id) => db.hostsDao.deleteHost(id);

  Future<void> writeIdentity(String id, {String? password}) async =>
      db.identitiesDao.insertIdentity(
        IdentitiesCompanion.insert(
          id: id,
          workspaceId: 'default',
          title: 'key',
          username: 'deploy',
          authType: 'key',
          passwordEncrypted: Value(
            password == null
                ? null
                : await EncryptionEngine().encrypt(
                    plaintext: password,
                    secretKey: dek,
                  ),
          ),
          createdAt: DateTime.now(),
        ),
      );
}
