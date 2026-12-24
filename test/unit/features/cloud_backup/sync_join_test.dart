import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/api/api_exception.dart';
import 'package:shellvibe/core/crypto/encryption_engine.dart';
import 'package:shellvibe/core/sync/e2ee_cloud_sync_service.dart';
import 'package:shellvibe/core/sync/sync_engine.dart';
import 'package:shellvibe/core/sync/sync_journal.dart';
import 'package:shellvibe/features/cloud_backup/data/cloud_backup_api.dart';
import 'package:shellvibe/features/cloud_backup/domain/cloud_backup_service.dart';
import 'package:shellvibe/features/cloud_backup/domain/sync_join_service.dart';
import 'package:shellvibe/features/cloud_backup/domain/sync_snapshot_service.dart';
import 'package:shellvibe/features/vault/data/vault_key_service.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

import '../../../support/fast_crypto.dart';
import '../../../support/in_memory_operation_log.dart';

/// Joining an account that is already syncing, from both directions.
///
/// The question the design turns on is whether the order two devices switch
/// sync on decides whose data survives. It must not: a phone with two hosts
/// and a desktop with sixty end at sixty-two either way round.
///
/// The vault and the log are in memory. What is real is everything that can
/// lose data: the merge, the seed, the clocks, the versions and the state that
/// lets an interrupted join finish.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Vault vault;
  late InMemoryOperationLog log;
  late Uint8List syncKey;

  const passphrase = 'a joining passphrase';

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    vault = _Vault();
    log = InMemoryOperationLog();
    syncKey = BackupEnvelope().generateSyncKey();
  });

  /// [vaultKey] replaces the engine's vault key lookup, to stand in for a
  /// locked vault.
  Future<_Device> device(
    String id, {
    Future<SecretKey> Function()? vaultKey,
    BackupScope scope = BackupScope.full,
  }) async {
    final db = AppDatabase(NativeDatabase.memory());
    final journal = SyncJournal(db: db, deviceId: id);
    db.syncJournal = journal;
    addTearDown(db.close);

    final vaultKeyService = VaultKeyService(
      encryptionEngine: fastEncryptionEngine(),
      secureStorageService: SecureStorageService(),
    );
    await vaultKeyService.getDek();

    final e2ee = E2EECloudSyncService(
      vaultKeyService: vaultKeyService,
      cryptoEngine: fastEncryptionEngine(),
    );
    String? pendingUpload;
    ({int revision, int clock})? mark;

    final ground = SyncSnapshotService(
      backups: CloudBackupService(
        api: vault,
        sync: e2ee,
        readPendingUploadId: () async => pendingUpload,
        writePendingUploadId: (value) async => pendingUpload = value,
        newUploadId: () => '$id-${DateTime.now().microsecondsSinceEpoch}',
      ),
      readMark: () async => mark,
      writeMark: ({required int revision, required int clock}) async =>
          mark = (revision: revision, clock: clock),
    );

    final engine = SyncEngine(
      db: db,
      journal: journal,
      api: log,
      syncKey: SecretKey(syncKey),
      vaultKey: vaultKey,
      scope: scope,
    );

    return _Device(
      id: id,
      db: db,
      journal: journal,
      engine: engine,
      join: SyncJoinService(
        db: db,
        journal: journal,
        ground: ground,
        engine: engine,
      ),
    );
  }

  group('the first device', () {
    test('writes the ground and queues nothing', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(60);

      final result = await desktop.joinSync(syncKey, passphrase);

      expect(result.succeeded, isTrue);
      expect(result.wroteFirstGround, isTrue);
      expect(vault.stored, hasLength(1));

      // Nothing to tell: the rows are in the ground every other device starts
      // from, so sending them would spend the write budget on nobody.
      expect(await desktop.journal.pending(), isEmpty);
    });

    test('stamps its rows so an old operation cannot overwrite them', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(2);

      await desktop.joinSync(syncKey, passphrase);

      final version = await desktop.journal.versionFor(
        entityType: 'hosts',
        entityId: 'host-1',
      );

      expect(version, isNotNull);
    });
  });

  group('host-key trust', () {
    // Pins are a decision made on one device. The envelope does not say which
    // vault it came from, so a full manual backup served as the sync ground
    // must not carry them into a background join.
    Future<String> fullBackupWithPins(_Device source) async {
      await source.pin('h.example', 'OLD-PIN');
      await source.pin('new.example', 'NEVER-APPROVED');

      return source.join.ground.backups.sync.exportEncryptedBackup(
        db: source.db,
        masterPassword: passphrase,
        syncKey: syncKey,
        syncClock: 1,
      );
    }

    test('a join never writes known hosts, even from a full backup', () async {
      final source = await device('backup-device');
      await vault.upload(
        baseRevision: 0,
        uploadId: 'served-backup',
        deviceId: 'backup-device',
        schemaVersion: 4,
        encryptionVersion: 2,
        ciphertext: await fullBackupWithPins(source),
        ciphertextSha256: '',
      );

      final phone = await device('phone');
      await phone.pin('h.example', 'PHONE-PIN');

      final result = await phone.joinSync(syncKey, passphrase);

      expect(result.succeeded, isTrue);
      expect(
        (await phone.db.knownHostsDao.findKnownHost(
          'h.example',
          22,
        ))!.fingerprintSha256,
        'PHONE-PIN',
      );
      expect(
        await phone.db.knownHostsDao.findKnownHost('new.example', 22),
        isNull,
      );
    });

    test('a restore the user asks for still brings them', () async {
      final source = await device('backup-device');
      final envelope = await fullBackupWithPins(source);

      final phone = await device('phone');
      await phone.join.ground.backups.sync.importEncryptedBackup(
        backupPackageJson: envelope,
        db: phone.db,
        masterPassword: passphrase,
      );

      expect(
        await phone.db.knownHostsDao.findKnownHost('new.example', 22),
        isNotNull,
      );
    });
  });

  group('joining an account that already has data', () {
    test('an empty device takes what is there', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(60);
      await desktop.joinSync(syncKey, passphrase);

      final phone = await device('phone');
      final result = await phone.joinSync(syncKey, passphrase);

      expect(result.succeeded, isTrue);
      expect(await phone.hostCount(), 60);
      expect(result.seeded, 0);
    });

    test('a device with its own data keeps it and contributes it', () async {
      // The scenario in the design note, in the order that used to be unsafe:
      // the small device joins first and writes the ground, then the large one
      // arrives.
      final phone = await device('phone');
      await phone.addHosts(2, prefix: 'phone');
      await phone.joinSync(syncKey, passphrase);

      final desktop = await device('desktop');
      await desktop.addHosts(60);
      final result = await desktop.joinSync(syncKey, passphrase);

      expect(result.succeeded, isTrue);
      expect(await desktop.hostCount(), 62);
      expect(result.seeded, 60);
      expect(result.pushed, greaterThan(0));

      // And the phone catches up from the log.
      await phone.engine.pull();
      expect(await phone.hostCount(), 62);
    });

    test('the order the two join in does not change the outcome', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(60);
      await desktop.joinSync(syncKey, passphrase);

      final phone = await device('phone');
      await phone.addHosts(2, prefix: 'phone');
      await phone.joinSync(syncKey, passphrase);

      expect(await phone.hostCount(), 62);

      await desktop.engine.pull();
      expect(await desktop.hostCount(), 62);
    });

    test('rows the ground brought are not sent back', () async {
      // They were just downloaded. Re-uploading them spends a thirty-per-
      // minute write budget saying what the account already holds.
      final desktop = await device('desktop');
      await desktop.addHosts(60);
      await desktop.joinSync(syncKey, passphrase);

      final phone = await device('phone');
      await phone.addHosts(1, prefix: 'phone');
      final result = await phone.joinSync(syncKey, passphrase);

      expect(result.seeded, 1);
    });

    test(
      'the first edit made on the second device wins on the first',
      () async {
        // The first device put its rows at clocks above the ones it had just
        // told the ground, and its fortieth host then outranked the edit.
        final desktop = await device('desktop');
        await desktop.addHosts(40);
        await desktop.joinSync(syncKey, passphrase);
        final phone = await device('phone');
        await phone.joinSync(syncKey, passphrase);

        await phone.db.hostsDao.updateHostById(
          'host-40',
          const HostsCompanion(label: Value('edited on the phone')),
        );
        await phone.engine.syncOnce();
        await desktop.engine.syncOnce();

        final row = (await desktop.db.select(desktop.db.hosts).get())
            .firstWhere((h) => h.id == 'host-40');
        expect(row.label, 'edited on the phone');
      },
    );

    test('a row deleted before a device joined stays deleted there', () async {
      // An edit made before the delete and sent after the ground was taken
      // brought the host back on the new device alone.
      final desktop = await device('desktop');
      await desktop.addHosts(2);
      await desktop.joinSync(syncKey, passphrase);
      final phone = await device('phone');
      await phone.joinSync(syncKey, passphrase);

      Future<void> edit(_Device d, String label) => d.db.hostsDao
          .updateHostById('host-1', HostsCompanion(label: Value(label)));
      await edit(phone, 'late');
      for (var i = 0; i < 5; i++) {
        await edit(desktop, 'v$i');
      }
      await desktop.db.hostsDao.deleteHost('host-1');
      await desktop.engine.syncOnce();
      await desktop.refreshGroundForced(syncKey, passphrase);

      final tablet = await device('tablet');
      await tablet.joinSync(syncKey, passphrase);
      for (final d in [phone, desktop, tablet]) {
        await d.engine.syncOnce();
      }

      for (final d in [phone, desktop, tablet]) {
        expect(await d.hostCount(), 1, reason: d.id);
      }
    });

    test('a row this device no longer knows the age of loses to the '
        'log', () async {
      // What a device removed under 1.16 looks like: its rows are there and
      // their versions are not. Given a clock before the log was read, the
      // old copy went out as the newest edit of the row.
      final desktop = await device('desktop');
      await desktop.addHosts(1);
      await desktop.joinSync(syncKey, passphrase);
      final phone = await device('phone');
      await phone.joinSync(syncKey, passphrase);
      Future<void> save(String label) => desktop.db.hostsDao.updateHostById(
        'host-1',
        HostsCompanion(label: Value(label)),
      );
      await desktop.db.hostsDao.insertHost(
        HostsCompanion.insert(
          id: 'after-the-ground',
          workspaceId: 'default',
          label: 'old',
          hostname: 'h.example.com',
          createdAt: DateTime.now(),
        ),
      );
      await save('old');
      await desktop.engine.syncOnce();
      await phone.engine.syncOnce();

      await phone.journal.forgetAccount();
      await desktop.db.hostsDao.updateHostById(
        'after-the-ground',
        const HostsCompanion(label: Value('newer')),
      );
      await desktop.engine.syncOnce();
      await phone.joinSync(syncKey, passphrase);
      await desktop.engine.syncOnce();

      for (final d in [phone, desktop]) {
        final rows = await d.db.select(d.db.hosts).get();
        expect(
          {for (final h in rows) h.id: h.label},
          {'host-1': 'old', 'after-the-ground': 'newer'},
          reason: d.id,
        );
      }
    });

    test('a device away past the log\'s retention keeps its newer edits and '
        'loses what was deleted', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(3);
      await desktop.joinSync(syncKey, passphrase);
      final phone = await device('phone');
      await phone.joinSync(syncKey, passphrase);

      await desktop.db.hostsDao.deleteHost('host-1');
      await desktop.engine.syncOnce();
      await desktop.refreshGroundForced(syncKey, passphrase);
      for (final label in ['one', 'two', 'three', 'offline edit']) {
        await phone.db.hostsDao.updateHostById(
          'host-2',
          HostsCompanion(label: Value(label)),
        );
      }

      // What an expired cursor does; see `SyncNotifier.syncNow`.
      await phone.journal.writeJoinState(SyncJoinState.none);
      await phone.joinSync(syncKey, passphrase);
      await desktop.engine.syncOnce();

      for (final d in [phone, desktop]) {
        final rows = await d.db.select(d.db.hosts).get();
        expect(
          {for (final h in rows) h.id: h.label},
          {'host-2': 'offline edit', 'host-3': 'host 3'},
          reason: d.id,
        );
      }
    });

    test('a seeding device refreshes the ground', () async {
      // Otherwise the ground stays the small one, and a third device that
      // joins after the log is pruned starts from two hosts and is not told
      // about the other sixty.
      final phone = await device('phone');
      await phone.addHosts(2, prefix: 'phone');
      await phone.joinSync(syncKey, passphrase);

      final desktop = await device('desktop');
      await desktop.addHosts(60);
      await desktop.joinSync(syncKey, passphrase);

      expect(vault.stored, hasLength(2));

      // A third device, with the log gone.
      log.expireCursors = true;
      final tablet = await device('tablet');
      await tablet.joinSync(syncKey, passphrase);

      expect(await tablet.hostCount(), 62);
    });
  });

  test('a device that syncs less never rewrites the ground', () async {
    // It skips the operations of the categories it left out, so its copy of
    // them goes stale. A ground written from it started every new device
    // with rows long deleted and without the ones added since.
    final phone = await device('phone');
    await phone.addHosts(2, prefix: 'phone');
    await phone.joinSync(syncKey, passphrase);

    final desktop = await device(
      'desktop',
      scope: BackupScope.of(const [BackupCategory.hosts]),
    );
    await desktop.addHosts(3);
    final result = await desktop.joinSync(syncKey, passphrase);

    expect(result.succeeded, isTrue);
    expect(result.seeded, greaterThan(0));
    expect(vault.stored, hasLength(1), reason: 'the ground was rewritten');
    expect(await desktop.journal.readJoinState(), SyncJoinState.done);
  });

  group('an interrupted join', () {
    test('finishes on the next start instead of calling itself done', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(60);
      await desktop.joinSync(syncKey, passphrase);

      final phone = await device('phone');
      await phone.addHosts(3, prefix: 'phone');

      // Stops after the merge and the queue, before anything is sent.
      vault.failUploads = true;
      log.failPushes = true;
      await expectLater(
        phone.joinSync(syncKey, passphrase),
        throwsA(isA<Object>()),
      );

      expect(await phone.journal.readJoinState(), SyncJoinState.applied);
      expect(await phone.journal.pending(), hasLength(3));

      vault.failUploads = false;
      log.failPushes = false;
      final result = await phone.joinSync(syncKey, passphrase);

      expect(result.succeeded, isTrue);
      expect(result.pushed, 3);
      expect(await phone.journal.readJoinState(), SyncJoinState.done);
    });

    test(
      'a locked vault stops it before sending, and unlocking finishes it',
      () async {
        final desktop = await device('desktop');
        await desktop.addHosts(60);
        await desktop.joinSync(syncKey, passphrase);

        var locked = true;
        final phone = await device(
          'phone',
          vaultKey: () async {
            if (locked) throw const VaultLockedException();
            return SecretKey(EncryptionEngine().generateKey());
          },
        );
        await phone.addHosts(2, prefix: 'phone');
        await phone.addIdentity('phone-identity');

        final refused = await phone.joinSync(syncKey, passphrase);

        expect(refused.problem, SyncJoinProblem.vaultLocked);
        expect(
          refused.applied,
          greaterThanOrEqualTo(60),
          reason: 'The ground is merged in, and the lists have to show it.',
        );
        expect(await phone.journal.readJoinState(), SyncJoinState.applied);
        expect(await phone.journal.pending(), hasLength(3));

        locked = false;
        final result = await phone.joinSync(syncKey, passphrase);

        expect(result.succeeded, isTrue);
        expect(result.pushed, 3);
        // The desktop's first ground, plus the one the seeding phone wrote.
        expect(vault.stored, hasLength(2));
        expect(await phone.journal.readJoinState(), SyncJoinState.done);
      },
    );

    test('a finished join does nothing on the next start', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.joinSync(syncKey, passphrase);

      final before = vault.stored.length;
      final again = await desktop.joinSync(syncKey, passphrase);

      expect(again.succeeded, isTrue);
      expect(again.seeded, 0);
      expect(vault.stored, hasLength(before));
    });
  });

  group('keeping the ground and the log overlapping', () {
    test('a fresh ground is left alone', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.joinSync(syncKey, passphrase);

      final before = vault.stored.length;
      final refreshed = await desktop.refreshGround(syncKey, passphrase);

      expect(refreshed, isFalse);
      expect(vault.stored, hasLength(before));
    });

    test('a ground the log has run past is rewritten', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.joinSync(syncKey, passphrase);

      // Far more operations than the ground accounts for. A device restoring
      // it would ask the log for everything since, and the server keeps only
      // ninety days of it.
      final clock = (await desktop.journal.readState()).lastSeenClock;
      await desktop.journal.acknowledgePull(clock + kSyncGroundStaleOps + 1);

      expect(await desktop.refreshGround(syncKey, passphrase), isTrue);
      expect(vault.stored, hasLength(2));
    });

    test('an old ground is rewritten even on a quiet account', () async {
      // Few operations, so the clock never looks stale -- and the ground sits
      // until it falls out of the retention window with nobody noticing.
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.joinSync(syncKey, passphrase);

      vault.updatedAt = DateTime.now().subtract(
        kSyncGroundMaxAge + const Duration(days: 1),
      );

      expect(await desktop.refreshGround(syncKey, passphrase), isTrue);
    });

    test('an empty account is the joining path, not this one', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(5);

      expect(await desktop.refreshGround(syncKey, passphrase), isFalse);
      expect(vault.stored, isEmpty);
    });

    test('a ground another device rewrote is left to it', () async {
      // Only one device has to do this. Measuring drift against a revision
      // this device did not write would compare its own clock with a baseline
      // it does not have.
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.joinSync(syncKey, passphrase);
      await desktop.journal.acknowledgePull(kSyncGroundStaleOps + 1);

      final phone = await device('phone');
      await phone.joinSync(syncKey, passphrase);
      await phone.refreshGroundForced(syncKey, passphrase);

      expect(await desktop.refreshGround(syncKey, passphrase), isFalse);
    });
  });

  group('refusing to start from the wrong thing', () {
    test('a partial ground is refused rather than half-applied', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.writePartialGround(passphrase);

      final phone = await device('phone');
      final result = await phone.joinSync(syncKey, passphrase);

      expect(result.succeeded, isFalse);
      expect(result.problem, SyncJoinProblem.noCompleteGround);
      expect(await phone.hostCount(), 0);
      expect(await phone.journal.readJoinState(), SyncJoinState.none);
    });

    test('a wrong passphrase says so and changes nothing', () async {
      final desktop = await device('desktop');
      await desktop.addHosts(5);
      await desktop.joinSync(syncKey, passphrase);

      final phone = await device('phone');
      final result = await phone.joinSync(syncKey, 'not the passphrase');

      expect(result.problem, SyncJoinProblem.cannotOpen);
      expect(await phone.hostCount(), 0);
    });
  });
}

final class _Device {
  final String id;
  final AppDatabase db;
  final SyncJournal journal;
  final SyncEngine engine;
  final SyncJoinService join;

  const _Device({
    required this.id,
    required this.db,
    required this.journal,
    required this.engine,
    required this.join,
  });

  Future<SyncJoinResult> joinSync(Uint8List key, String secret) => join.join(
    secret: secret,
    deviceId: id,
    maxSizeBytes: 5 * 1024 * 1024,
    syncKey: key,
  );

  Future<bool> refreshGround(Uint8List key, String secret) =>
      join.ground.refreshIfStale(
        db: db,
        passphrase: secret,
        deviceId: id,
        maxSizeBytes: 5 * 1024 * 1024,
        syncKey: key,
      );

  /// Writes a new ground regardless, so a test can stand in for the device
  /// that got there first.
  Future<void> refreshGroundForced(Uint8List key, String secret) =>
      join.ground.write(
        db: db,
        passphrase: secret,
        deviceId: id,
        maxSizeBytes: 5 * 1024 * 1024,
        syncKey: key,
      );

  Future<int> hostCount() async => (await db.select(db.hosts).get()).length;

  Future<void> pin(String hostname, String fingerprint) => db
      .into(db.knownHosts)
      .insert(
        KnownHostsCompanion.insert(
          id: '$hostname-$fingerprint',
          hostname: hostname,
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprintSha256: fingerprint,
          firstSeenAt: DateTime.now(),
        ),
      );

  /// An identity carrying a secret, which is what needs the vault key to go
  /// out.
  Future<void> addIdentity(String id) => db
      .into(db.identities)
      .insert(
        IdentitiesCompanion.insert(
          id: id,
          workspaceId: 'default',
          title: id,
          username: 'deploy',
          authType: 'password',
          passwordEncrypted: const Value('sealed under this device\'s key'),
          createdAt: DateTime.now(),
        ),
      );

  Future<void> addHosts(int count, {String prefix = 'host'}) async {
    for (var i = 1; i <= count; i++) {
      await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              id: '$prefix-$i',
              workspaceId: 'default',
              label: '$prefix $i',
              hostname: '$prefix-$i.example.com',
              createdAt: DateTime.now(),
            ),
          );
    }
  }

  /// Writes a snapshot that carries less than automatic sync carries, the way
  /// a narrowed manual backup would if it were ever pointed at this vault.
  Future<void> writePartialGround(String secret) async {
    final envelope = await join.ground.backups.sync.exportEncryptedBackup(
      db: db,
      masterPassword: secret,
      scope: BackupScope.of([BackupCategory.hosts]),
      syncClock: 1,
    );

    await join.ground.backups.api.upload(
      baseRevision: 0,
      uploadId: 'partial',
      deviceId: id,
      schemaVersion: 4,
      encryptionVersion: 2,
      ciphertext: envelope,
      ciphertextSha256: '',
    );
  }
}

/// The sync vault, in memory.
final class _Vault implements VaultTransport {
  final List<BackupRevision> stored = [];

  bool failUploads = false;

  @override
  VaultKind get kind => VaultKind.sync;

  /// What the server reports as the last write, which the age rule reads.
  DateTime? updatedAt;

  @override
  Future<VaultHead> head() async => VaultHead(
    id: 'vault',
    currentRevision: stored.length,
    currentHash: stored.isEmpty ? null : stored.last.ciphertextSha256,
    updatedAt: stored.isEmpty ? null : (updatedAt ?? DateTime.now()),
  );

  /// Newest first, the way the server orders them.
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
    if (failUploads) {
      throw const ApiTransportException('vault unreachable');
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
