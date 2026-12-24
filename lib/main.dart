import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'package:shellvibe/app/app.dart';
import 'package:shellvibe/app/window/desktop_tray.dart';
import 'package:shellvibe/app/window/launch_at_login.dart';
import 'package:shellvibe/app/window/single_instance.dart';
import 'package:shellvibe/app/window/start_hidden.dart';
import 'package:shellvibe/app/window/window_chrome.dart';
import 'package:shellvibe/core/diagnostics/crash_log.dart';
import 'package:shellvibe/core/perf/perf_overlay.dart';
import 'package:shellvibe/core/utils/fnv1a.dart';
import 'package:shellvibe/features/settings/data/repositories/settings_repository.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

/// Where crashes go. `debugPrint` alone is a no-op in release builds (stdout
/// isn't attached), so without this a release crash leaves zero trace. Opened
/// lazily: the handlers are installed before anything else, and resolving the
/// support directory there would delay the first frame for every launch
/// rather than for the rare one that crashes.
Future<CrashLog>? _crashLog;

void _logCrash(String tag, Object error, StackTrace? stack) {
  unawaited(
    (_crashLog ??= CrashLog.open()).then(
      (log) => log.append(tag, error, stack),
      onError: (_) {},
    ),
  );
}

/// Held for the life of the process; see [SingleInstance].
SingleInstance? _singleInstance;

/// Whether this process may run: true for the first copy of this install,
/// false when another copy already runs and has been asked to show itself.
///
/// Any failure to set the claim up lets the app start: a missing guard is a
/// smaller problem than an app that will not open.
Future<bool> _claimSingleInstance() async {
  try {
    final support = await getApplicationSupportDirectory();
    // An AppImage runs from a new temporary mount every launch; the file it
    // names is the install.
    final install =
        Platform.environment['APPIMAGE'] ?? Platform.resolvedExecutable;
    _singleInstance = await SingleInstance.claim(
      directory: Directory(p.join(support.path, 'instance')),
      // One claim per install: a debug build beside the installed app, or two
      // installs, run side by side as they always have.
      name: 'shellvibe-${fnv1a32(install).toRadixString(16)}',
      onActivate: () => unawaited(showHostWindow()),
    );
    return _singleInstance != null;
  } catch (e) {
    debugPrint('[SingleInstance Warning] $e');
    return true;
  }
}

/// Whether this launch is a login item that should leave the window hidden.
///
/// Reads the tray setting itself: the app's providers are not up yet.
Future<bool> _resolveStartHidden(List<String> args) async {
  if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    return false;
  }
  return resolveStartHidden(
    args: args,
    isMacOS: Platform.isMacOS,
    macOsLaunchedAtLogin: MacOsLaunchAtLogin.wasLaunchedAtLogin,
    readTrayEnabled: () async {
      final settings = await SettingsRepository(
        SecureStorageService(),
      ).loadSettings();
      return settings.keepRunningInTray;
    },
    trayHostAvailable: trayHostAvailable,
  );
}

void main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  // Setup global Flutter framework error handling
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    debugPrint('[FlutterError] ${details.exception}\n${details.stack}');
    _logCrash('FlutterError', details.exception, details.stack);
  };

  // Setup global uncaught platform/async error handling
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('[PlatformDispatcher Error] $error\n$stack');
    _logCrash('PlatformDispatcher', error, stack);
    return true; // prevent unhandled crash propagation
  };

  // With the window able to hide in the tray, a second launch has to find the
  // first copy rather than start beside it. Before any window work, so the
  // second copy never shows one.
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
    if (!await _claimSingleInstance()) exit(0);
  }

  // A launch at login starts with only the tray icon, if there is a tray.
  final startHidden = !kIsWeb && await _resolveStartHidden(args);

  // Desktop window manager initialization
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    try {
      await windowManager.ensureInitialized();
      // Opens filling the display rather than at the runner's default 1280x720.
      // A terminal grid is only worth as much as the columns it can show, and
      // the desktop shell puts a rail, a work area and a session tree side by
      // side — none of which fit that default without an immediate resize.
      // Awaited here rather than passed as its callback, which
      // window_manager calls without awaiting: a failure in it escaped this
      // try and a hidden launch was not done hiding before runApp.
      await windowManager.waitUntilReadyToShow();
      // Before show: hiding the title bar on a visible window flashes it away.
      await applyWindowChrome();
      // The shell adapts down to a phone layout, but the modules underneath
      // it still need room to be worth opening: below this the SFTP panes
      // have no height left for a file list and the terminal loses its tab
      // strip. A floor is kinder than a layout that technically renders.
      await windowManager.setMinimumSize(kMinimumWindowSize);
      if (startHidden) {
        await hideHostWindowAtLaunch();
      } else {
        await windowManager.maximize();
        await windowManager.show();
      }
    } catch (e) {
      debugPrint('[WindowManager Init Warning] $e');
    }
  }

  // Compiles to a bare `runApp(ProviderScope(...))` unless the build passed
  // --dart-define=SHELLVIBE_PERF=true; see [kPerfInstrumentationEnabled].
  runApp(PerfOverlayHost.maybeWrap(const ProviderScope(child: ShellVibeApp())));

  if (startHidden) {
    // The Linux runner shows the window when the first frame is in; see
    // [keepHostWindowHiddenAtLaunch]. The delayed attempt covers a runner
    // that shows it a beat after the frame callback.
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => unawaited(keepHostWindowHiddenAtLaunch()),
    );
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 400),
        keepHostWindowHiddenAtLaunch,
      ),
    );
  }
}
