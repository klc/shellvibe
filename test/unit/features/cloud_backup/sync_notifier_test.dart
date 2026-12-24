import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/sync/backup_scope_store.dart';
import 'package:shellvibe/core/sync/e2ee_cloud_sync_service.dart';
import 'package:shellvibe/core/sync/sync_journal.dart';
import 'package:shellvibe/core/sync/sync_row_codec.dart';
import 'package:shellvibe/features/cloud_backup/data/cloud_backup_store.dart';
import 'package:shellvibe/features/cloud_backup/presentation/notifiers/cloud_backup_notifier.dart';
import 'package:shellvibe/features/cloud_backup/presentation/notifiers/sync_notifier.dart';
import 'package:shellvibe/features/settings/presentation/notifiers/backup_scope_notifier.dart';
import 'package:shellvibe/features/vault/data/vault_key_service.dart';
import 'package:shellvibe/features/vault/presentation/notifiers/identities_notifier.dart';
import 'package:shellvibe/features/vault/presentation/notifiers/vault_notifier.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

import '../../../support/cloud_backup_store.dart';
import '../../../support/fast_crypto.dart';
import '../../../support/fake_sync_server.dart';
import '../../../support/signed_in_container.dart';

/// What automatic sync does once it is switched on: that it actually runs,
/// stops when told to, says so when joining fails, and ends up holding the
/// same key as the rest of the account.
///
/// Driven end to end: a signed-in device, the real journal, engine, join and
/// stores, and an in-memory server holding the sync ground and the log.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late FakeSyncServer server;
  late ProviderContainer container;

  const passphrase = 'a long enough passphrase';

  CloudBackupStore store() => testCloudBackupStore();

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    server = FakeSyncServer();
    container = signedInContainer(db: db, server: server);

    await store().writePassphrase(passphrase);
    await BackupScopeStore(
      storage: SecureStorageService(),
    ).writeAutoSyncEnabled(true);
  });

  tearDown(() async {
    container.dispose();
    await db.close();
  });

  SyncState current() => container.read(syncProvider).requireValue;

  Future<SyncNotifier> started() async {
    await container.read(syncProvider.future);

    return container.read(syncProvider.notifier);
  }

  /// Waits for the join the build started, and the first pass after it.
  Future<void> joined(SyncNotifier notifier) async {
    await eventually(
      () => current().lastJoin != null || current().error != null,
      reason: 'the join never reported back',
    );
    expect(current().error, isNull, reason: 'the join failed');
    // Queued behind the pass the join started, so this returns once that
    // one has finished too.
    await notifier.syncNow();
  }

  Future<void> addHost(String id) => db.hostsDao.insertHost(
    HostsCompanion.insert(
      id: id,
      workspaceId: 'default',
      label: id,
      hostname: '$id.example.com',
      createdAt: DateTime.now(),
    ),
  );

  List<Object?> pushes() => server.sent('POST', '/sync/operations');

  /// A sync ground as another device would have written it: one host, sealed
  /// with the passphrase, carrying [syncKey].
  Future<void> seedGround(Uint8List syncKey, {String kind = 'sync'}) async {
    final other = AppDatabase(NativeDatabase.memory());
    addTearDown(other.close);
    await other.hostsDao.insertHost(
      HostsCompanion.insert(
        id: 'remote-host',
        workspaceId: 'default',
        label: 'remote-host',
        hostname: 'remote.example.com',
        createdAt: DateTime.now(),
      ),
    );

    final vaultKeys = VaultKeyService(
      encryptionEngine: fastEncryptionEngine(),
      secureStorageService: SecureStorageService(),
    );
    await vaultKeys.getDek();

    await server.seedRevision(
      kind,
      await E2EECloudSyncService(
        vaultKeyService: vaultKeys,
        cryptoEngine: fastEncryptionEngine(),
      ).exportEncryptedBackup(
        db: other,
        masterPassword: passphrase,
        scope: BackupScope.syncGround,
        syncClock: 0,
        syncKey: syncKey,
      ),
      deviceId: 'other-device',
    );
  }

  Uint8List key(int fill) => Uint8List.fromList(List<int>.filled(32, fill));

  group('running', () {
    test('a started device sends what changes on it', () async {
      // Starting used to tear down the engine it had just built, and every
      // pass after that returned at a null check: the timers ran, nothing
      // was ever sent, and nothing reported a problem.
      final notifier = await started();
      await joined(notifier);
      expect(server.vaults['sync'], hasLength(1), reason: 'the first ground');

      await addHost('h1');
      await notifier.syncNow();

      expect(server.operations, isNotEmpty);
      expect(current().lastPushed, greaterThan(0));
    });

    test('a rebuild while a pass is running queues behind it', () async {
      // A rebuild is a new instance. Its join and first pass used to start
      // at once, beside the pass the old instance was still running, and
      // the two pushed the same outbox twice.
      final notifier = await started();
      await joined(notifier);
      await addHost('h1');

      final pass = notifier.syncNow();
      container.invalidate(syncProvider);
      await container.read(syncProvider.future);
      await pass;
      await eventually(() => current().lastSyncAt != null);
      await container.read(syncProvider.notifier).syncNow();

      expect(server.operations, hasLength(1));
      expect(current().blocker, isNull);
    });

    test(
      'a pass queued before a rebuild does not run on the old engine',
      () async {
        // A rebuild keeps the notifier and hands it a new `ref`, so the
        // `ref.mounted` check let a queued pass through on the engine of the
        // build before -- here one that had been switched off; on an account
        // change, the old account's outbox.
        final notifier = await started();
        await joined(notifier);
        final before = pushes().length;

        final gate = Completer<void>();
        server.hold = (r) =>
            r.method == 'GET' && r.url.path.endsWith('/sync/operations')
            ? gate.future
            : null;
        final running = notifier.syncNow();
        await eventually(
          () => server.requests.any(
            (r) => r.method == 'GET' && r.url.path.endsWith('/sync/operations'),
          ),
        );

        await addHost('h1');
        final queued = notifier.syncNow();

        await container.read(autoSyncEnabledProvider.notifier).set(false);
        await container.read(syncProvider.future);
        expect(current().blocker, SyncBlocker.disabled);

        server.hold = null;
        gate.complete();
        await running;
        await queued;

        expect(pushes(), hasLength(before), reason: 'the old engine pushed');
      },
    );

    test('switching it off stops sending', () async {
      final notifier = await started();
      await joined(notifier);
      final before = pushes().length;

      await container.read(autoSyncEnabledProvider.notifier).set(false);
      await container.read(syncProvider.future);
      await addHost('h1');
      await notifier.syncNow();

      expect(current().blocker, SyncBlocker.disabled);
      expect(pushes(), hasLength(before));
    });
  });

  group('a locked vault', () {
    test('holds sync until it is unlocked, then starts it', () async {
      // The passphrase and the sync key are sealed under the vault key, so
      // behind a master password there is nothing to sync with until then.
      final keys = container.read(vaultKeyServiceProvider);
      await keys.configureMasterPassword('dummy-master-password');
      await container.read(vaultProvider.notifier).lock();

      await container.read(syncProvider.future);
      expect(current().blocker, SyncBlocker.vaultLocked);
      expect(
        server.vaults['sync'] ?? const [],
        isEmpty,
        reason: 'nothing was sent',
      );

      await container
          .read(vaultProvider.notifier)
          .unlock('dummy-master-password');
      final notifier = await started();
      await joined(notifier);

      expect(current().blocker, isNull);
      expect(server.vaults['sync'], hasLength(1));
    });
  });

  group('joining', () {
    test('a join that cannot write the ground says so', () async {
      // Reported from inside `build`, the failure landed on a state that did
      // not exist yet, and the screen kept saying sync was watching for
      // changes while nothing had happened at all.
      server.intercept = (request) =>
          request.method == 'PUT' &&
              (jsonDecode(request.body!) as Map)['kind'] == 'sync'
          ? FakeSyncServer.error(500, 'internal_error', 'The server failed.')
          : null;

      await started();
      await eventually(() => current().error != null);

      expect(current().lastJoin, isNull);
      expect(server.vaults['sync'], isEmpty);
      expect(
        await SyncJournal(db: db, deviceId: 'device-a').readJoinState(),
        isNot(SyncJoinState.done),
      );
    });

    test('a join that failed is tried again by the next pass', () async {
      server.intercept = (request) =>
          request.method == 'PUT' &&
              (jsonDecode(request.body!) as Map)['kind'] == 'sync'
          ? FakeSyncServer.error(500, 'internal_error', 'The server failed.')
          : null;

      final notifier = await started();
      await eventually(() => current().error != null);
      expect(current().lastJoin, isNull);

      server.intercept = null;
      await notifier.syncNow();

      await eventually(() => current().lastJoin != null);
      expect(current().error, isNull);
    });

    test('the pass after a join reports what it could not read', () async {
      // Sealed with a key this device does not hold. A join is where a
      // mismatched key shows itself first, and a pass that dropped the count
      // reported that device as a clean sync that happened to pull nothing.
      server.operations.add({
        'id': 'op-foreign',
        'device_id': 'other-device',
        'logical_clock': 1,
        'entity_type': 'a' * 32,
        'entity_id': 'b' * 32,
        'operation': 'upsert',
        'encrypted_payload': base64.encode(List<int>.filled(64, 7)),
      });

      await started();

      await eventually(
        () => current().error?.contains('could not be read') ?? false,
        reason: 'the first pass after the join reported a clean sync',
      );
    });
  });

  group('falling behind', () {
    test('an expired cursor joins again from the ground', () async {
      // The log no longer reaches this device's cursor. Telling the user to
      // restore a backup left the cursor where it was -- a done join returns
      // at once -- so nothing on the screen led back to a working sync.
      final notifier = await started();
      await joined(notifier);

      var expiries = 1;
      server.intercept = (r) =>
          r.method == 'GET' &&
              r.url.path.endsWith('/sync/operations') &&
              expiries-- > 0
          ? FakeSyncServer.error(409, 'sync_cursor_expired', 'Pruned.')
          : null;
      int groundReads() => server.requests
          .where(
            (r) =>
                r.method == 'GET' &&
                r.url.path.contains('/sync/vault/revisions') &&
                r.url.queryParameters['kind'] == 'sync',
          )
          .length;
      final readsBefore = groundReads();

      await notifier.syncNow();
      await eventually(
        () => groundReads() > readsBefore,
        reason: 'the ground was not read again',
      );
      await eventually(() => current().lastSyncAt != null);
      await notifier.syncNow();

      expect(current().needsSnapshotRestore, isFalse);
      expect(current().error, isNull);
      expect(
        await SyncJournal(db: db, deviceId: 'device-a').readJoinState(),
        SyncJoinState.done,
      );
    });

    test(
      'a ground that expires the cursor again is not joined forever',
      () async {
        final notifier = await started();
        await joined(notifier);

        server.intercept = (r) =>
            r.method == 'GET' && r.url.path.endsWith('/sync/operations')
            ? FakeSyncServer.error(409, 'sync_cursor_expired', 'Pruned.')
            : null;

        await notifier.syncNow();
        await eventually(
          () => current().needsSnapshotRestore,
          reason: 'the second expiry was not reported',
        );
      },
    );
  });

  group('a build that syncs a new table', () {
    /// The first pull a rebuild sends, after this device stood at position
    /// 500 under a build that synced [before].
    Future<Map<String, String>> firstPullAfterUpgrade(
      Set<String> before,
    ) async {
      await joined(await started());
      await SyncJournal(
        db: db,
        deviceId: 'device-a',
      ).acknowledgePullSeq(500, maxClock: 3);
      await store().writeSyncedTypes(before);
      final seen = server.requests.length;

      container.invalidate(syncProvider);
      await joined(await started());

      return server.requests
          .skip(seen)
          .firstWhere(
            (r) => r.method == 'GET' && r.url.path.endsWith('/sync/operations'),
          )
          .url
          .queryParameters;
    }

    test('pulls the log again from the start', () async {
      // The build before stepped over the table's operations and moved its
      // cursor past them. Left there, they never arrive.
      final query = await firstPullAfterUpgrade(
        SyncRowCodec.syncableTypes.where((t) => t != 'bookmarks').toSet(),
      );

      expect(query['since_seq'], isNull);
      expect(query['since_clock'], '0');
      expect(
        await store().readSyncedTypes(),
        SyncRowCodec.syncableTypes.toSet(),
      );
    });

    test('a build with the same tables keeps its place', () async {
      final query = await firstPullAfterUpgrade(
        SyncRowCodec.syncableTypes.toSet(),
      );

      expect(query['since_seq'], '500');
    });
  });

  group('a device that syncs less', () {
    test('does not rewrite the ground, even after adopting a key', () async {
      // Its copy of the categories it leaves out is stale: it skipped their
      // operations. The ground it wrote started every new device that way.
      await BackupScopeStore(storage: SecureStorageService()).write(
        BackupTarget.autoSync,
        BackupScope.of(const [BackupCategory.hosts]),
      );
      await store().writeSyncKey(base64.encode(key(1)));
      await seedGround(key(2));

      final notifier = await started();
      await joined(notifier);
      await notifier.syncNow();
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(server.vaults['sync'], hasLength(1));
      expect(server.vaults['sync']!.last['device_id'], 'other-device');
    });
  });

  group('another account', () {
    test('a device with no record takes the account signed in now', () async {
      // Builds before the record existed. Asking every one of them which
      // account they synced with would be a question with one answer.
      final notifier = await started();
      await joined(notifier);

      expect(current().blocker, isNull);
      expect(await store().readSyncAccount(), 'user-1');
    });

    test('a device that synced under another one waits to be asked', () async {
      await store().writeSyncAccount('user-0');

      await started();

      expect(current().blocker, SyncBlocker.accountChanged);
      expect(server.requests, isEmpty, reason: 'nothing went to the server');
      expect(await store().readSyncAccount(), 'user-0');
    });

    test('adding this device starts sync over under the new account', () async {
      // What the previous account left: a finished join, its key and a
      // position in its log. Kept, they would skip the join, seal for the
      // wrong account and page past the new account's log.
      final journal = SyncJournal(db: db, deviceId: 'device-a');
      await journal.writeJoinState(SyncJoinState.done);
      await journal.acknowledgePullSeq(500, maxClock: 3);
      await store().writeSyncKey(base64.encode(key(1)));
      await store().writeSyncAccount('user-0');
      await seedGround(key(2));

      final notifier = await started();
      expect(current().blocker, SyncBlocker.accountChanged);

      await notifier.joinSignedInAccount();
      await joined(await started());

      expect(await store().readSyncAccount(), 'user-1');
      expect(await store().readSyncKey(), base64.encode(key(2)));
      expect(
        (await db.select(db.hosts).get()).map((h) => h.id),
        contains('remote-host'),
      );
      expect((await journal.readState()).pulledThroughSeq, isNot(500));
    });
  });

  group('a passphrase that arrives after sync was switched on', () {
    test('unlocking the backup starts sync without a restart', () async {
      // A phone: signed in, sync switched on, and only then given the
      // passphrase, on another settings page. Sync used to stay where it was
      // until the app was started again.
      await store().clear();
      await seedGround(key(7));
      await seedGround(key(7), kind: 'backup');

      await started();
      expect(current().blocker, SyncBlocker.notConfigured);

      await container.read(cloudBackupProvider.future);
      final unlocked = await container
          .read(cloudBackupProvider.notifier)
          .unlockExisting(secret: passphrase);
      expect(unlocked, isTrue);

      final state = await container.read(syncProvider.future);
      expect(state.blocker, isNull);
      await joined(container.read(syncProvider.notifier));
      expect(
        (await db.select(db.hosts).get()).map((h) => h.id),
        contains('remote-host'),
      );
    });
  });

  group('a passphrase set after sync was switched on', () {
    test('first-time setup starts sync and writes the ground', () async {
      // The account's first device, and a phone as easily as a desktop.
      await store().clear();

      await started();
      expect(current().blocker, SyncBlocker.notConfigured);

      await container.read(cloudBackupProvider.future);
      await container
          .read(cloudBackupProvider.notifier)
          .configure(passphrase: passphrase, recoveryCode: 'RECOVERY-CODE');

      final state = await container.read(syncProvider.future);
      expect(state.blocker, isNull);
      await eventually(
        () => server.vaults['sync']!.isNotEmpty,
        reason: 'sync never wrote the first ground',
      );
    });
  });

  group('the sync key', () {
    test('a device holding a key of its own adopts the account\'s', () async {
      // Two devices that switched sync on before either had written a ground
      // each minted a key. If holding one ended the search, each would push a
      // log the other silently discards, forever.
      await store().writeSyncKey(base64.encode(key(1)));
      await seedGround(key(2));

      final notifier = await started();
      await joined(notifier);

      expect(await store().readSyncKey(), base64.encode(key(2)));
      expect(
        (await db.select(db.hosts).get()).map((h) => h.id),
        contains('remote-host'),
      );

      // What this device sent before was sealed with a key nobody else
      // holds, so it rewrites the ground under the account's key.
      await eventually(
        () => server.vaults['sync']!.last['device_id'] == 'device-a',
        reason: 'the ground was not rewritten after adopting the key',
      );
    });

    /// Whether the newest ground opens under [syncKey].
    Future<bool> groundCarries(Uint8List syncKey) async {
      final opened = await BackupEnvelope(crypto: fastEncryptionEngine()).open(
        envelopeJson: server.head('sync')!['ciphertext']! as String,
        secret: passphrase,
      );

      return listEquals(await opened.syncKey!.extractBytes(), syncKey);
    }

    test('a device whose first ground failed takes the one written '
        'since', () async {
      // It kept the key it had minted and merged a ground sealed with
      // another. From then on neither device read a word of the other's.
      server.intercept = (r) =>
          r.method == 'PUT' && r.url.path.endsWith('/sync/vault')
          ? FakeSyncServer.error(500, 'internal_error', 'x')
          : null;
      final notifier = await started();
      await eventually(() => current().error != null);
      await addHost('mine');

      server.intercept = null;
      await seedGround(key(9));
      await notifier.syncNow();
      await eventually(
        () => container.read(syncProvider).value?.lastJoin != null,
      );
      await notifier.syncNow();

      expect(await store().readSyncKey(), base64.encode(key(9)));
      await eventually(
        () => server.vaults['sync']!.last['device_id'] == 'device-a',
      );
      expect(await groundCarries(key(9)), isTrue);
      expect(
        (await db.select(db.hosts).get()).map((h) => h.id),
        containsAll(['mine', 'remote-host']),
      );
    });

    test('a first ground is never written over another one', () async {
      // The other device's lands between this one's look and its upload.
      var done = false;
      server.hold = (r) {
        if (done ||
            r.method != 'GET' ||
            !r.url.path.endsWith('/sync/vault') ||
            r.url.queryParameters['kind'] != 'sync') {
          return null;
        }
        done = true;

        return seedGround(key(9));
      };

      await started();
      await eventually(
        () => container.read(syncProvider).value?.lastJoin != null,
      );

      expect(await store().readSyncKey(), base64.encode(key(9)));
      expect(await groundCarries(key(9)), isTrue);
      expect(
        (await db.select(db.hosts).get()).map((h) => h.id),
        contains('remote-host'),
      );
    });

    test('a device that finished joining under another key moves over once '
        'the log shows it', () async {
      final notifier = await started();
      await joined(notifier);
      await addHost('mine');
      await notifier.syncNow();
      final sentUnderTheOldKey = server.operations.length;
      expect(sentUnderTheOldKey, greaterThan(0));

      // The account's ground carries another key, and so does its log.
      await seedGround(key(9));
      server.operations.add({
        'id': 'op-foreign',
        'device_id': 'other-device',
        'logical_clock': 1,
        'entity_type': 'a' * 32,
        'entity_id': 'b' * 32,
        'operation': 'upsert',
        'encrypted_payload': base64.encode(List<int>.filled(64, 7)),
      });
      await notifier.syncNow();
      // Nobody could read what it sent before, so it goes out again.
      await eventually(() {
        container.read(syncProvider);

        return server.operations.length > sentUnderTheOldKey + 1;
      }, reason: 'its rows were not sent again under the account\'s key');

      expect(await store().readSyncKey(), base64.encode(key(9)));
      expect(
        (await db.select(db.hosts).get()).map((h) => h.id),
        containsAll(['mine', 'remote-host']),
      );
    });

    test(
      'a device that has finished joining does not re-read the ground',
      () async {
        // The log reports a mismatched key from then on. Downloading a snapshot
        // on every start to re-confirm a key that cannot change is a request
        // nobody needs.
        await store().writeSyncKey(base64.encode(key(1)));
        await SyncJournal(
          db: db,
          deviceId: 'device-a',
        ).writeJoinState(SyncJoinState.done);
        await seedGround(key(2));

        final notifier = await started();
        await joined(notifier);

        expect(await store().readSyncKey(), base64.encode(key(1)));
        expect(
          server.requests.where(
            (r) =>
                r.method == 'GET' &&
                r.url.path.contains('/sync/vault/revisions') &&
                r.url.queryParameters['kind'] == 'sync',
          ),
          isEmpty,
        );
      },
    );
  });
}
