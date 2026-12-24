import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:shellvibe/app/widgets/window_chrome_frame.dart';
import 'package:shellvibe/app/window/window_chrome.dart';
import 'package:shellvibe/features/sftp/domain/models/sftp_file_item.dart';
import 'package:shellvibe/features/sftp/presentation/providers/sftp_providers.dart';
import 'package:shellvibe/features/sftp/presentation/screens/sftp_dual_pane_screen.dart';
import 'package:shellvibe/features/terminal/domain/models/terminal_tab_session.dart';
import 'package:shellvibe/features/terminal/presentation/notifiers/terminal_tabs_notifier.dart';
import 'package:window_manager/window_manager.dart';
import 'package:xterm3/xterm.dart';

import '../../../support/fake_sftp.dart';
import '../../../support/shad_material_app.dart';

/// Serves one local row and records what is deleted.
class _FakeLocalFiles extends LocalFilesNotifier {
  final deleted = <String>[];

  @override
  LocalFilesState build() => const LocalFilesState(
    path: '/tmp',
    files: [
      SftpFileItem(
        name: 'notes.txt',
        path: '/tmp/notes.txt',
        size: 1,
        permissions: '-rw-r--r--',
        isDirectory: false,
      ),
    ],
  );

  @override
  Future<void> deleteLocalItem(SftpFileItem item) async =>
      deleted.add(item.path);
}

const _notes = SftpFileItem(
  name: 'notes.txt',
  path: '/tmp/notes.txt',
  size: 1,
  permissions: '-rw-r--r--',
  isDirectory: false,
);

const _photos = SftpFileItem(
  name: 'photos',
  path: '/tmp/photos',
  size: 0,
  permissions: 'drwxr-xr-x',
  isDirectory: true,
);

/// Records uploads.
class _OpsNotifier extends SftpNotifier {
  bool remoteExists = false;
  final uploaded = <String>[];

  @override
  SftpState build(String? sessionId) => const SftpState();

  @override
  Future<bool> uploadWouldOverwrite(
    String localPath,
    String remoteDirectory,
  ) async => remoteExists;

  @override
  void uploadLocalItem(String localPath, String remoteDirectory) =>
      uploaded.add(localPath);
}

/// Local rows to act on, whose deletes fail.
class _LocalRows extends LocalFilesNotifier {
  @override
  LocalFilesState build() =>
      const LocalFilesState(path: '/tmp', files: [_photos, _notes]);

  @override
  Future<void> deleteLocalItem(SftpFileItem item) async =>
      throw Exception('Permission denied');
}

class _FakeTabs extends TerminalTabsNotifier {
  _FakeTabs(this.tabs);

  final List<TerminalTabSession> tabs;

  @override
  TerminalTabsState build() => TerminalTabsState(tabs: tabs);

  /// What a retitled tab or any other change to the strip does.
  void emit() => state = state.copyWith(tabs: [...state.tabs]);
}

TerminalTabSession _tab(String id, String title, SSHClient? client) =>
    TerminalTabSession(
      id: id,
      title: title,
      sessionType: TerminalSessionType.ssh,
      terminal: Terminal(),
      isConnected: client != null,
    )..sshSessionManager = FakeSession(client);

Widget _app(Widget home) => shadMaterialApp(home: home);

void main() {
  group('SftpDualPaneScreen file operations', () {
    Future<_OpsNotifier> pumpOps(WidgetTester tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());
      final fake = _OpsNotifier();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sftpProvider(null).overrideWith(() => fake),
            localFilesProvider.overrideWith(_LocalRows.new),
          ],
          child: _app(const SftpDualPaneScreen(hostLabel: 'Test Server')),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      return fake;
    }

    Future<void> openMenu(WidgetTester tester, int row) async {
      await tester.tap(find.byTooltip('File actions').at(row));
      await tester.pumpAndSettle();
    }

    testWidgets('uploading over an existing remote file asks first', (
      tester,
    ) async {
      final fake = await pumpOps(tester);
      fake.remoteExists = true;

      await tester.tap(find.byTooltip('Upload to Remote'));
      await tester.pumpAndSettle();
      expect(find.text('Replace notes.txt?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(fake.uploaded, isEmpty);

      await tester.tap(find.byTooltip('Upload to Remote'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sftp_overwrite_confirm')));
      await tester.pumpAndSettle();
      expect(fake.uploaded, ['/tmp/notes.txt']);
    });

    testWidgets('a new remote file uploads without asking', (tester) async {
      final fake = await pumpOps(tester);

      await tester.tap(find.byTooltip('Upload to Remote'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Replace'), findsNothing);
      expect(fake.uploaded, ['/tmp/notes.txt']);
    });

    testWidgets('a file shows its upload on the row; a folder has none', (
      tester,
    ) async {
      await pumpOps(tester);

      // One local file, one folder: a single upload button, on the file.
      expect(find.byTooltip('Upload to Remote'), findsOneWidget);
      expect(
        find.descendant(
          of: find.ancestor(
            of: find.text('photos'),
            matching: find.byType(InkWell),
          ),
          matching: find.byTooltip('Upload to Remote'),
        ),
        findsNothing,
      );
    });

    testWidgets('the "..." menu leaves the upload to its button', (
      tester,
    ) async {
      await pumpOps(tester);

      await openMenu(tester, 1);
      expect(find.text('Upload to Remote'), findsNothing);
      expect(find.text('Delete'), findsOneWidget);
    });

    testWidgets('right-clicking a file lists every action, upload included', (
      tester,
    ) async {
      final fake = await pumpOps(tester);

      await tester.tap(find.text('notes.txt'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      expect(find.text('Upload to Remote'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);

      await tester.tap(find.text('Upload to Remote'));
      await tester.pumpAndSettle();
      expect(fake.uploaded, ['/tmp/notes.txt']);
    });

    testWidgets('a long press opens the same menu', (tester) async {
      await pumpOps(tester);

      await tester.longPress(find.text('notes.txt'));
      await tester.pumpAndSettle();
      expect(find.text('Upload to Remote'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
    });

    testWidgets('a failed delete is a toast; the listing stays', (
      tester,
    ) async {
      await pumpOps(tester);

      await openMenu(tester, 1);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('sftp_delete_confirm')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('Failed to delete'), findsOneWidget);
      expect(find.text('notes.txt'), findsOneWidget);
      expect(find.text('photos'), findsOneWidget);
      // Let the toast time out so no timer outlives the test.
      await tester.pump(const Duration(seconds: 10));
    });

    testWidgets('only the remote pane takes dropped files', (tester) async {
      await pumpOps(tester);
      expect(find.byType(DropTarget), findsOneWidget);
    });
  });

  testWidgets('coming back to the screen keeps the open SFTP channel', (
    tester,
  ) async {
    // The "already attached" check lived in the screen's State, so a new
    // visit opened a second channel and closed the first under its transfers.
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());
    final ssh = FakeSsh();
    final tab = _tab('tab-1', 'prod', ssh);
    final container = ProviderContainer(
      overrides: [
        terminalTabsProvider.overrideWith(() => _FakeTabs([tab])),
      ],
    );
    addTearDown(container.dispose);

    Future<void> show(Widget home) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(container: container, child: _app(home)),
      );
      await tester.pump(const Duration(milliseconds: 200));
    }

    await show(const SftpDualPaneScreen(sessionTabId: 'tab-1'));
    expect(ssh.channels, hasLength(1));
    expect(
      container.read(sftpProvider('tab-1')).remoteClient,
      same(ssh.channels[0]),
    );

    await show(const SizedBox());
    await show(const SftpDualPaneScreen(sessionTabId: 'tab-1'));

    expect(ssh.channels, hasLength(1));
    expect(ssh.channels[0].closed, isFalse);
    expect(container.read(sftpProvider('tab-1')).remoteHostLabel, 'prod');
  });

  group('over real sessions', () {
    late List<TerminalTabSession> tabs;
    late _FakeTabs strip;
    late ProviderContainer container;

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> show(WidgetTester tester, String tabId) async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: _app(SftpDualPaneScreen(sessionTabId: tabId)),
        ),
      );
      await settle(tester);
    }

    void start(WidgetTester tester, List<TerminalTabSession> open) {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      tabs = open;
      strip = _FakeTabs(tabs);
      container = ProviderContainer(
        overrides: [
          terminalTabsProvider.overrideWith(() => strip),
          localFilesProvider.overrideWith(_LocalRows.new),
        ],
      );
      addTearDown(container.dispose);
    }

    Future<void> fileAction(
      WidgetTester tester,
      String file,
      String action,
    ) async {
      final row = find.ancestor(
        of: find.text(file),
        matching: find.byType(InkWell),
      );
      await tester.tap(
        find.descendant(
          of: row.first,
          matching: find.byTooltip('File actions'),
        ),
      );
      await settle(tester);
      await tester.tap(find.text(action));
      await settle(tester);
    }

    testWidgets('a session still connecting never shows another one\'s files', (
      tester,
    ) async {
      final prod = FakeSftp({
        '/': ['prod.conf'],
      });
      start(tester, [
        _tab('a', 'prod-A', FakeSsh(() => prod)),
        _tab('b', 'staging-B', null),
      ]);
      await show(tester, 'a');
      expect(find.text('prod.conf'), findsOneWidget);

      // The same screen, now for the other tab.
      await show(tester, 'b');
      expect(find.text('Files · staging-B'), findsOneWidget);
      expect(find.text('prod.conf'), findsNothing);
      expect(find.text('remote disconnected'), findsOneWidget);

      // And A is as it was left.
      await show(tester, 'a');
      expect(find.text('prod.conf'), findsOneWidget);
      expect(prod.closed, isFalse);
    });

    testWidgets('a dialog answered after the tab changed acts on its own tab', (
      tester,
    ) async {
      final a = FakeSftp({
        '/': ['shared.conf'],
      });
      final b = FakeSftp({
        '/': ['shared.conf'],
      });
      start(tester, [
        _tab('a', 'prod-A', FakeSsh(() => a)),
        _tab('b', 'staging-B', FakeSsh(() => b)),
      ]);
      await show(tester, 'a');
      await fileAction(tester, 'shared.conf', 'Delete');
      await show(tester, 'b');
      await tester.tap(find.byKey(const Key('sftp_delete_confirm')));
      await settle(tester);

      expect(a.ops, ['remove /shared.conf']);
      expect(b.ops, isEmpty);
    });

    testWidgets('dropped files all go to the folder they were dropped on', (
      tester,
    ) async {
      final client = FakeSftp({'/': [], '/other': []});
      start(tester, [_tab('a', 'prod-A', FakeSsh(() => client))]);
      await show(tester, 'a');

      final gate = client.statGate = Completer<void>();
      tester.widget<DropTarget>(find.byType(DropTarget)).onDragDone!(
        DropDoneDetails(
          files: [
            for (final name in ['1.txt', '2.txt', '3.txt'])
              DropItemFile('/missing/$name'),
          ],
          localPosition: Offset.zero,
          globalPosition: Offset.zero,
        ),
      );
      await tester.pump();
      await container
          .read(sftpProvider('a').notifier)
          .loadRemoteDirectory('/other');
      gate.complete();
      await settle(tester);

      expect(client.ops, ['stat /1.txt', 'stat /2.txt', 'stat /3.txt']);
      expect(
        container
            .read(sftpTransferQueueWorkerProvider)
            .queueList
            .map((item) => item.destinationPath),
        ['/1.txt', '/2.txt', '/3.txt'],
      );
    });

    testWidgets('renaming onto an existing file asks first', (tester) async {
      final client = FakeSftp({
        '/': ['a.txt', 'b.txt'],
      });
      start(tester, [_tab('a', 'prod-A', FakeSsh(() => client))]);
      await show(tester, 'a');

      Future<void> rename() async {
        await fileAction(tester, 'a.txt', 'Rename');
        await tester.enterText(find.byType(ShadInput).last, 'b.txt');
        await tester.tap(find.text('Rename').last);
        await settle(tester);
        expect(find.text('Replace b.txt?'), findsOneWidget);
      }

      await rename();
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      expect(client.ops, ['lstat /b.txt']);

      await rename();
      await tester.tap(find.byKey(const Key('sftp_overwrite_confirm')));
      await settle(tester);
      expect(client.ops.last, 'rename /a.txt /b.txt');
    });

    testWidgets('typing a filter keeps the listing error on screen', (
      tester,
    ) async {
      final client = FakeSftp({
        '/': ['x.txt'],
      });
      start(tester, [_tab('a', 'prod-A', FakeSsh(() => client))]);
      await show(tester, 'a');
      await container
          .read(sftpProvider('a').notifier)
          .loadRemoteDirectory('/gone');
      await settle(tester);
      expect(find.textContaining('Failed to list'), findsOneWidget);

      await tester.enterText(find.byType(EditableText).first, 'x');
      await settle(tester);

      expect(find.textContaining('Failed to list'), findsOneWidget);
      expect(find.text('x.txt'), findsNothing);
    });

    testWidgets('a server without SFTP is reported, and Refresh tries again', (
      tester,
    ) async {
      var answers = false;
      final ssh = FakeSsh(() => FakeSftp()..answers = answers);
      start(tester, [_tab('a', 'router', ssh)]);
      await show(tester, 'a');
      // Other tabs changing must neither restart the wait nor open more.
      for (var i = 0; i < 6; i++) {
        strip.emit();
        await tester.pump(const Duration(seconds: 2));
      }
      await settle(tester);

      expect(find.textContaining('SFTP may be turned off'), findsOneWidget);
      expect(ssh.channels, hasLength(1));
      expect(ssh.channels.single.closed, isTrue);

      answers = true;
      await tester.tap(find.byTooltip('Refresh All'));
      await settle(tester);
      expect(find.text('remote connected'), findsOneWidget);
    });
  });

  group('SftpDualPaneScreen Widget Tests', () {
    testWidgets('the remote pane names its server even while disconnected', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: SftpDualPaneScreen(hostLabel: 'Test Server'),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Files · Test Server'), findsOneWidget);
      expect(find.text('Local Workstation'), findsOneWidget);
      // The remote pane names the connection so the target server is never
      // ambiguous, even while it is disconnected.
      expect(find.text('Test Server (Disconnected)'), findsOneWidget);
    });

    testWidgets('renders segmented tab control on narrow screens (< 600px)', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(500, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        ProviderScope(
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: SftpDualPaneScreen(hostLabel: 'Test Server'),
            ),
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(SegmentedButton<int>), findsOneWidget);
    });

    testWidgets('window chrome frame keeps the toolbar clear of the traffic '
        'lights on macOS', (WidgetTester tester) async {
      // The screen is pushed over the navigation shell, so it does not inherit
      // the shell's strip: without its own frame the toolbar's back button and
      // title start at y=0, right underneath the window controls.
      debugWindowChromeOverride = TargetPlatform.macOS;
      addTearDown(() => debugWindowChromeOverride = null);
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        ProviderScope(
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: WindowChromeFrame(
                child: SftpDualPaneScreen(hostLabel: 'Test Server'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final strip = find.byType(DragToMoveArea);
      expect(strip, findsOneWidget);
      expect(tester.getSize(strip).height, kTrafficLightStripHeight);
      expect(tester.getTopLeft(strip).dy, 0);
      expect(
        tester.getTopLeft(find.text('Files · Test Server')).dy,
        greaterThanOrEqualTo(kTrafficLightStripHeight),
      );
    });

    testWidgets('window chrome frame carries the caption buttons on Windows', (
      WidgetTester tester,
    ) async {
      // The route is pushed over the shell, so without the frame's own strip
      // a window with its native caption hidden would have no close button.
      debugWindowChromeOverride = TargetPlatform.windows;
      addTearDown(() => debugWindowChromeOverride = null);
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        ProviderScope(
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: WindowChromeFrame(
                child: SftpDualPaneScreen(hostLabel: 'Test Server'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      final strip = find.byType(DragToMoveArea);
      expect(strip, findsOneWidget);
      expect(tester.getSize(strip).height, kCaptionStripHeight);
      expect(find.byKey(const Key('window_caption_close')), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Files · Test Server')).dy,
        greaterThanOrEqualTo(kCaptionStripHeight),
      );
    });

    testWidgets('window chrome frame leaves the phone layout alone', (
      WidgetTester tester,
    ) async {
      // A phone has no window controls to keep clear of, and the frame's panel
      // gap would inset a layout that is meant to reach the screen edge.
      debugWindowChromeOverride = TargetPlatform.macOS;
      addTearDown(() => debugWindowChromeOverride = null);
      tester.view.physicalSize = const Size(500, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        ProviderScope(
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: WindowChromeFrame(
                child: SftpDualPaneScreen(hostLabel: 'Test Server'),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(DragToMoveArea), findsNothing);
      expect(find.byType(SegmentedButton<int>), findsOneWidget);
    });

    testWidgets('transfer queue sheet header fits a phone width', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(411, 915);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());

      await tester.pumpWidget(
        ProviderScope(
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: SftpDualPaneScreen(hostLabel: 'Test Server'),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull, reason: 'screen layout');

      await tester.tap(find.byTooltip('Transfer Queue'));
      // Not pumpAndSettle: the queue's loading indicator animates forever
      // while no worker stream is attached.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.text('SFTP Transfer Queue'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'queue sheet header');
    });

    testWidgets('Delete asks first and only deletes once confirmed', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() => tester.view.resetPhysicalSize());
      final fake = _FakeLocalFiles();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [localFilesProvider.overrideWith(() => fake)],
          child: ShadTheme(
            data: ShadThemeData(
              colorScheme: const ShadSlateColorScheme.light(),
              brightness: Brightness.light,
            ),
            child: const MaterialApp(
              home: SftpDualPaneScreen(hostLabel: 'Test Server'),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      Future<void> openConfirm() async {
        await tester.tap(find.byTooltip('File actions').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        expect(find.text('Delete notes.txt?'), findsOneWidget);
      }

      await openConfirm();
      expect(fake.deleted, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(fake.deleted, isEmpty);

      await openConfirm();
      await tester.tap(find.byKey(const Key('sftp_delete_confirm')));
      await tester.pumpAndSettle();
      expect(fake.deleted, ['/tmp/notes.txt']);
    });
  });
}
