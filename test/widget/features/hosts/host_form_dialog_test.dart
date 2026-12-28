import 'dart:io';

import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:shellvibe/features/hosts/data/repositories/hosts_repository.dart';
import 'package:shellvibe/features/hosts/presentation/dialogs/host_form_dialog.dart';
import 'package:shellvibe/features/hosts/presentation/dialogs/host_group_form_dialog.dart';
import 'package:shellvibe/features/mcp/data/jev_risk_scorer.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/providers/database_providers.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> pumpDialog(
    WidgetTester tester, {
    HostFormDialog dialog = const HostFormDialog(workspaceId: 'default'),
    bool jevKey = false,
  }) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appDatabaseProvider.overrideWithValue(db),
          jevKeySavedProvider.overrideWith((ref) async => jevKey),
        ],
        child: ShadTheme(
          data: ShadThemeData(
            colorScheme: const ShadSlateColorScheme.light(),
            brightness: Brightness.light,
          ),
          child: MaterialApp(home: Material(child: dialog)),
        ),
      ),
    );
    await tester.pump();
  }

  // ShadInput lays out an EditableText of its own, no TextField.
  EditableText fieldOf(WidgetTester tester, String key) => tester.widget(
    find.descendant(
      of: find.byKey(Key(key)),
      matching: find.byType(EditableText),
    ),
  );

  testWidgets('the route summary follows the address as it is typed', (
    tester,
  ) async {
    await pumpDialog(tester);
    expect(find.text('no hostname yet'), findsOneWidget);

    // Typing alone, no focus change and no other setState: the summary used
    // to stay on "no hostname yet" until something else rebuilt the form.
    await tester.enterText(
      find.byKey(const Key('host_hostname_input')),
      '10.0.0.5',
    );
    await tester.pump();
    expect(find.text('10.0.0.5:22'), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('host_username_input')),
      'root',
    );
    await tester.pump();
    expect(find.text('root@10.0.0.5:22'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('host_port_input')), '2222');
    await tester.pump();
    expect(find.text('root@10.0.0.5:2222'), findsOneWidget);
  });

  testWidgets('Try connection reports a failed connect in the dialog', (
    tester,
  ) async {
    // A port nothing listens on, so the connect is refused at once.
    final port = (await tester.runAsync(() async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      return port;
    }))!;

    await pumpDialog(tester);
    await tester.enterText(find.byKey(const Key('host_label_input')), 'box');
    await tester.enterText(
      find.byKey(const Key('host_hostname_input')),
      '127.0.0.1',
    );
    await tester.enterText(find.byKey(const Key('host_port_input')), '$port');
    await tester.tap(find.byKey(const Key('host_try_connection_button')));
    await tester.pumpAndSettle();

    // No identity picked: the form asks for credentials, as a connect would.
    await tester.enterText(
      find.byKey(const Key('connect_username_input')),
      'root',
    );
    await tester.enterText(
      find.byKey(const Key('connect_password_input')),
      'secret',
    );
    await tester.tap(
      find.byKey(const Key('connect_credentials_submit_button')),
    );
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 500)),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('host_try_connection_result')), findsOneWidget);
    expect(find.textContaining('Connected as'), findsNothing);
    // Nothing was saved.
    expect(await db.hostsDao.getHostsByWorkspace('default'), isEmpty);
  });

  testWidgets('address and user name fields are not autocorrected', (
    tester,
  ) async {
    await pumpDialog(tester);
    for (final key in ['host_hostname_input', 'host_username_input']) {
      final field = fieldOf(tester, key);
      expect(field.autocorrect, isFalse, reason: key);
      expect(field.enableSuggestions, isFalse, reason: key);
    }
  });

  testWidgets('duplicating saves a new host and leaves the original alone', (
    tester,
  ) async {
    final original = await HostsRepository(hostsDao: db.hostsDao).saveHost(
      workspaceId: 'default',
      label: 'web',
      hostname: '10.0.0.5',
      username: 'deploy',
      port: 2222,
      mcpVisible: false,
      mcpMaxMode: 'readonly',
    );
    await pumpDialog(
      tester,
      dialog: HostFormDialog(
        workspaceId: 'default',
        initialHost: original,
        duplicate: true,
      ),
    );
    expect(find.text('Duplicate host'), findsOneWidget);
    expect(fieldOf(tester, 'host_label_input').controller.text, 'web (copy)');

    await tester.enterText(
      find.byKey(const Key('host_hostname_input')),
      '10.0.0.6',
    );
    await tester.tap(find.byKey(const Key('host_save_button')));
    await tester.pumpAndSettle();

    final rows = await db.select(db.hosts).get();
    expect(rows, hasLength(2));
    final kept = rows.singleWhere((h) => h.id == original.id);
    expect(kept.hostname, '10.0.0.5');
    expect(kept.label, 'web');
    final copy = rows.singleWhere((h) => h.id != original.id);
    expect(copy.hostname, '10.0.0.6');
    expect(copy.label, 'web (copy)');
    expect(copy.username, 'deploy');
    expect(copy.port, 2222);
    expect(copy.mcpVisible, isFalse);
    expect(copy.mcpDefaultMode, 'readonly');
  });

  for (final jevKey in [false, true]) {
    testWidgets('Auto access is offered only with a Jev key ($jevKey)', (
      tester,
    ) async {
      await pumpDialog(tester, jevKey: jevKey);
      final select = find.byKey(const Key('host_mcp_max_mode_dropdown'));
      await tester.ensureVisible(select);
      await tester.pumpAndSettle();
      await tester.tap(select);
      await tester.pumpAndSettle();
      expect(find.text('Full access'), findsOneWidget);
      expect(find.text('Auto'), jevKey ? findsOneWidget : findsNothing);
    });
  }

  group('leaving with unsaved changes', () {
    final discard = find.byKey(const Key('discard_changes_button'));

    Future<void> show(WidgetTester tester, Widget dialog) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appDatabaseProvider.overrideWithValue(db)],
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: MaterialApp(
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => dialog,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
    }

    for (final (name, dialog, field) in [
      (
        'host',
        const HostFormDialog(workspaceId: 'default'),
        'host_label_input',
      ),
      (
        'tag',
        const HostGroupFormDialog(workspaceId: 'default'),
        'group_name_input',
      ),
    ]) {
      testWidgets('the $name form asks on a click outside', (tester) async {
        await show(tester, dialog);
        await tester.enterText(find.byKey(Key(field)), 'prod');
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        expect(discard, findsOneWidget);
        await tester.tap(find.text('Keep editing'));
        await tester.pumpAndSettle();
        expect(find.text('prod'), findsOneWidget);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await tester.tap(discard);
        await tester.pumpAndSettle();
        expect(find.byKey(Key(field)), findsNothing);
      });

      testWidgets('an untouched $name form just closes', (tester) async {
        await show(tester, dialog);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        expect(discard, findsNothing);
        expect(find.byKey(Key(field)), findsNothing);
      });
    }

    testWidgets('Cancel closes without asking', (tester) async {
      await show(tester, const HostFormDialog(workspaceId: 'default'));
      await tester.enterText(find.byKey(const Key('host_label_input')), 'prod');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(discard, findsNothing);
      expect(find.byKey(const Key('host_label_input')), findsNothing);
    });
  });
}
