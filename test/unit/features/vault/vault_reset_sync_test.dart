import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/sync/backup_scope_store.dart';
import 'package:shellvibe/core/sync/sync_journal.dart';
import 'package:shellvibe/features/cloud_backup/data/cloud_backup_store.dart';
import 'package:shellvibe/features/cloud_backup/presentation/notifiers/cloud_backup_notifier.dart';
import 'package:shellvibe/features/cloud_backup/presentation/notifiers/sync_notifier.dart';
import 'package:shellvibe/features/vault/presentation/notifiers/identities_notifier.dart';
import 'package:shellvibe/features/vault/presentation/notifiers/vault_notifier.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

import '../../../support/fake_sync_server.dart';
import '../../../support/signed_in_container.dart';

/// A vault reset on one of two syncing devices.
///
/// Cloud backup and sync keep their keys sealed under the vault key the reset
/// forgets, and the reset empties identities the other device still needs.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const passphrase = 'a long enough passphrase';

  late FakeSyncServer server;
  late _Device desktop;
  late _Device phone;

  setUp(() {
    server = FakeSyncServer();
    desktop = _Device('desktop', server);
    phone = _Device('phone', server);
  });

  tearDown(() async {
    for (final device in [desktop, phone]) {
      device.container?.dispose();
      await device.db.close();
    }
  });

  CloudBackupStore storeOf(ProviderContainer container) => CloudBackupStore(
    storage: SecureStorageService(),
    vaultKey: container.read(vaultKeyServiceProvider).getDek,
  );

  Future<void> joined(ProviderContainer container) async {
    await container.read(syncProvider.future);
    await eventually(
      () =>
          container.read(syncProvider).value?.lastJoin != null ||
          container.read(syncProvider).value?.error != null,
      reason: 'the join never reported back',
    );
    expect(container.read(syncProvider).requireValue.error, isNull);
    await container.read(syncProvider.notifier).syncNow();
    expect(container.read(syncProvider).requireValue.error, isNull);
  }

  Future<void> startSync(ProviderContainer container) async {
    await storeOf(container).writePassphrase(passphrase);
    await BackupScopeStore(
      storage: SecureStorageService(),
    ).writeAutoSyncEnabled(true);
    await joined(container);
  }

  Future<void> addIdentity(ProviderContainer container, String title) =>
      container
          .read(identitiesProvider.notifier)
          .addIdentity(
            workspaceId: 'default',
            title: title,
            username: 'root',
            authType: 'password',
            password: 'pw-$title',
          );

  Future<Map<String, String?>> passwords(ProviderContainer container) async {
    final identities = await container
        .read(vaultRepositoryProvider)
        .getAllIdentities(decryptSecrets: true);
    return {for (final i in identities) i.title: i.password};
  }

  test('is told apart from a working setup, joins again, and empties no other '
      'device', () async {
    final a = await desktop.wake();
    await addIdentity(a, 'in-ground');
    await startSync(a);
    // Newer than the ground: only the log carries it.
    await addIdentity(a, 'in-log');
    await a.read(syncProvider.notifier).syncNow();
    // Never sent.
    server.offline = true;
    await addIdentity(a, 'queued');
    await a.read(vaultProvider.future);
    await a.read(cloudBackupProvider.future);
    await a.read(vaultProvider.notifier).setup('forgotten-password');
    await a.read(vaultProvider.notifier).lock();
    await desktop.sleep();
    server.offline = false;

    final b = await phone.wake();
    await startSync(b);
    expect(await passwords(b), {
      'in-ground': 'pw-in-ground',
      'in-log': 'pw-in-log',
    });
    await phone.sleep();

    // The desktop's user forgot the master password.
    final reset = await desktop.wake();
    await reset.read(vaultProvider.future);
    await reset.read(syncProvider.future);
    await reset.read(cloudBackupProvider.future);
    await reset.read(vaultProvider.notifier).resetVault();
    // As the unlock screen does.
    reset.invalidate(syncProvider);
    reset.invalidate(cloudBackupProvider);

    expect(await storeOf(reset).isConfigured(), isFalse);
    expect(
      (await reset.read(syncProvider.future)).blocker,
      SyncBlocker.notConfigured,
    );
    expect(
      (await reset.read(cloudBackupProvider.future)).blocker,
      isNotNull,
      reason: 'the backup screen has to ask for the passphrase again',
    );
    expect(
      (await SyncJournal(
        db: desktop.db,
      ).pending()).where((o) => o.entityType == 'identities'),
      isEmpty,
      reason: 'sealed under the forgotten key, it would fail every push',
    );

    // Set up again with the same passphrase.
    await storeOf(reset).writePassphrase(passphrase);
    reset.invalidate(syncProvider);
    await joined(reset);

    expect(await passwords(reset), {
      'in-ground': 'pw-in-ground',
      'in-log': 'pw-in-log',
      'queued': null,
    });
    await desktop.sleep();

    final after = await phone.wake();
    await joined(after);
    expect(await passwords(after), {
      'in-ground': 'pw-in-ground',
      'in-log': 'pw-in-log',
    });
  });

  test('a deleted identity stays deleted', () async {
    final a = await desktop.wake();
    await addIdentity(a, 'gone');
    await startSync(a);
    final id = (await a.read(identitiesProvider.future)).single.id;
    await a.read(identitiesProvider.notifier).deleteIdentity(id);
    await a.read(syncProvider.notifier).syncNow();
    final journal = desktop.db.syncJournal!;
    final before = await journal.versionFor(
      entityType: 'identities',
      entityId: id,
    );
    await a.read(vaultProvider.future);

    await a.read(vaultProvider.notifier).resetVault();

    final version = await journal.versionFor(
      entityType: 'identities',
      entityId: id,
    );
    expect(version!.logicalClock, before!.logicalClock);
    expect(version.logicalClock, greaterThan(0));
    // Its body holds the password under the forgotten key.
    expect(await journal.trash(), isEmpty);
    await desktop.sleep();
  });

  // Kept aside by the journal until its workspace arrives, and sealed under
  // the forgotten key: at its old clock it would be sent, or win.
  test('an identity waiting for its workspace loses to the account', () async {
    final a = await desktop.wake();
    await a.read(vaultProvider.future);
    final journal = SyncJournal(db: desktop.db);
    await journal.setVersion(
      entityType: 'identities',
      entityId: 'waiting',
      logicalClock: 5,
      deviceId: 'phone',
    );
    await journal.settle('identities', 'waiting', {
      'id': 'waiting',
      'workspaceId': 'elsewhere',
      'encryptedPassword': 'sealed',
    });

    await a.read(vaultProvider.notifier).resetVault();

    final version = await journal.versionFor(
      entityType: 'identities',
      entityId: 'waiting',
    );
    expect(version!.logicalClock, 0);
    await desktop.sleep();
  });

  test('a device that never set up backup is left as it was', () async {
    final a = await desktop.wake();
    await a.read(vaultProvider.future);
    final keychain = SecureStorageService();
    await keychain.write(key: 'shellvibe_backup_frequency', value: 'daily');

    await a.read(vaultProvider.notifier).resetVault();

    expect(await keychain.read(key: 'shellvibe_backup_frequency'), 'daily');
  });
}

final class _Device {
  _Device(this.id, this.server) : db = AppDatabase(NativeDatabase.memory());

  final String id;
  final FakeSyncServer server;
  final AppDatabase db;

  Map<String, String> _keychain = {};
  ProviderContainer? container;

  Future<ProviderContainer> wake() async {
    FlutterSecureStorage.setMockInitialValues(_keychain);

    return container = signedInContainer(db: db, server: server, deviceId: id);
  }

  Future<void> sleep() async {
    // Let whatever the notifiers started in the background finish writing
    // before the keychain is put away.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    container?.dispose();
    container = null;
    _keychain = await const FlutterSecureStorage().readAll();
  }
}
