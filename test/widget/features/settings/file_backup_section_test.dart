import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shellvibe/core/sync/account_key.dart';
import 'package:shellvibe/core/sync/e2ee_cloud_sync_service.dart';
import 'package:shellvibe/features/hosts/presentation/notifiers/hosts_notifier.dart';
import 'package:shellvibe/features/settings/domain/models/app_settings_model.dart';
import 'package:shellvibe/features/settings/domain/services/backup_file_service.dart';
import 'package:shellvibe/features/settings/presentation/notifiers/settings_notifier.dart';
import 'package:shellvibe/features/settings/presentation/widgets/file_backup_section.dart';
import 'package:shellvibe/features/vault/presentation/notifiers/identities_notifier.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/providers/database_providers.dart';

import '../../../support/fast_crypto.dart';
import '../../../support/shad_material_app.dart';

/// Hands back [saved], or [picked] for an import, with no native dialog.
class _FakeFiles extends BackupFileService {
  String? saved;
  String picked = '';

  @override
  Future<String?> saveBackup(String backupJson) async {
    saved = backupJson;
    return '/tmp/backup.json';
  }

  @override
  Future<PickedBackup?> pickBackup() async =>
      PickedBackup(name: 'backup.json', contents: picked);
}

/// The real service, held before an import until [gate] opens.
class _HeldImport extends E2EECloudSyncService {
  _HeldImport({required super.vaultKeyService})
    : super(cryptoEngine: fastEncryptionEngine());

  final started = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<BackupImportResult> importEncryptedBackup({
    required String backupPackageJson,
    required AppDatabase db,
    String? masterPassword,
    BackupUnlockMethod unlockWith = BackupUnlockMethod.passphrase,
    AccountKey? accountKey,
    String snapshotDeviceId = '',
    BackupScope allowed = BackupScope.full,
    bool recordAsChange = false,
    bool asGround = false,
  }) async {
    started.complete();
    await gate.future;
    return super.importEncryptedBackup(
      backupPackageJson: backupPackageJson,
      db: db,
      masterPassword: masterPassword,
      recordAsChange: recordAsChange,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late _FakeFiles files;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    db = AppDatabase(NativeDatabase.memory());
    files = _FakeFiles();
  });
  tearDown(() => db.close());

  Future<ProviderContainer> pump(
    WidgetTester tester, {
    E2EECloudSyncService Function(Ref ref)? sync,
  }) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        encryptionEngineProvider.overrideWithValue(fastEncryptionEngine()),
        backupFileServiceProvider.overrideWithValue(files),
        if (sync != null) e2eeCloudSyncServiceProvider.overrideWith(sync),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: shadMaterialApp(
          home: const Scaffold(
            body: SingleChildScrollView(child: FileBackupSection()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return container;
  }

  Future<void> type(WidgetTester tester, String password, String again) async {
    await tester.enterText(
      find.byKey(const Key('sync_master_password_field')),
      password,
    );
    await tester.enterText(
      find.byKey(const Key('backup_confirm_password_field')),
      again,
    );
  }

  /// Real crypto and file work, which the fake clock does not run.
  Future<void> settle(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  for (final (name, password, again, message) in [
    ('a short password', 'short', 'short', 'at least 12 characters'),
    ('a typo', 'long enough secret', 'long enough secert', 'do not match'),
  ]) {
    testWidgets('$name exports nothing', (tester) async {
      await pump(tester);
      await type(tester, password, again);

      await tester.tap(find.byKey(const Key('export_backup_button')));
      await tester.pump();

      expect(find.textContaining(message), findsOneWidget);
      expect(files.saved, isNull);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });
  }

  testWidgets('a password typed the same twice exports', (tester) async {
    await pump(tester);
    await type(tester, 'long enough secret', 'long enough secret');

    await tester.tap(find.byKey(const Key('export_backup_button')));
    await settle(tester, () => files.saved != null);

    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  testWidgets('an import finishes after its screen is left, with a password '
      'too short to export', (tester) async {
    // An older backup, from a device with a host and its own settings.
    final source = AppDatabase(NativeDatabase.memory());
    addTearDown(source.close);
    await tester.runAsync(() async {
      await source.hostsDao.insertHost(
        HostsCompanion.insert(
          id: 'restored',
          workspaceId: 'default',
          label: 'restored',
          hostname: 'restored.example.com',
          createdAt: DateTime(2026),
        ),
      );
      final other = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWithValue(source),
          encryptionEngineProvider.overrideWithValue(fastEncryptionEngine()),
        ],
      );
      files.picked = await other
          .read(e2eeCloudSyncServiceProvider)
          .exportEncryptedBackup(
            db: source,
            masterPassword: 'short',
            settings: const AppSettingsModel(fontSize: 21).toJson(),
          );
      other.dispose();
    });

    late _HeldImport held;
    final container = await pump(
      tester,
      sync: (ref) => held = _HeldImport(
        vaultKeyService: ref.watch(vaultKeyServiceProvider),
      ),
    );
    // As the app root and the hosts screen hold them.
    container.listen(settingsProvider, (_, _) {});
    container.listen(hostsProvider, (_, _) {});
    await tester.runAsync(() => container.read(hostsProvider.future));
    expect(container.read(hostsProvider).value, isEmpty);

    await tester.enterText(
      find.byKey(const Key('sync_master_password_field')),
      'short',
    );
    await tester.tap(find.byKey(const Key('import_backup_button')));
    await settle(tester, () => held.started.isCompleted);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: shadMaterialApp(home: const Scaffold(body: Text('elsewhere'))),
      ),
    );
    expect(find.byType(FileBackupSection), findsNothing);
    held.gate.complete();

    await settle(
      tester,
      () => find.textContaining('Imported & Restored').evaluate().isNotEmpty,
    );
    await tester.runAsync(() => container.read(hostsProvider.future));
    expect(container.read(hostsProvider).value!.single.id, 'restored');
    expect(container.read(settingsProvider).value!.fontSize, 21);
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });
}
