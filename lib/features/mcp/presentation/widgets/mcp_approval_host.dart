import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../../../../app/router/app_router.dart';
import '../../data/mcp_providers.dart';
import '../../data/repositories/mcp_repository_providers.dart';
import '../../domain/models/mcp_enums.dart';
import '../../domain/models/mcp_models.dart';
import '../../domain/services/approval_coordinator.dart';
import '../../domain/services/mcp_service_providers.dart';
import '../dialogs/mcp_command_approval_dialog.dart';
import '../dialogs/mcp_host_access_dialog.dart';
import '../dialogs/mcp_host_add_dialog.dart';
import '../dialogs/mcp_runbook_approval_dialog.dart';

/// Brings the app window to the front on desktop, no-op everywhere else.
///
/// The user is usually talking to the agent in some other application when
/// an approval request lands — ShellVibe is in the background. Per
/// docs/mcp_plan.md "Uygulama arka plandayken", a prompt nobody sees is a
/// prompt that silently times out and fails closed, so every approval
/// request pulls the window forward before its dialog goes up. Mobile and
/// web have no such window to raise, so this is a deliberate no-op there.
Future<void> bringMcpApprovalWindowForward() async {
  if (kIsWeb) return;
  final isDesktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux;
  if (!isDesktop) return;
  try {
    if (await windowManager.isMinimized()) {
      await windowManager.restore();
    }
    await windowManager.show();
    await windowManager.focus();
  } catch (_) {
    // Same posture as syncWindowChromeToTheme in app/window/window_chrome.dart:
    // a headless test harness or a platform without a live window channel
    // must never take the approval flow down over a chrome call.
  }
}

/// Mounted once, high in the widget tree, this is what turns a pending
/// [ApprovalCoordinator] request into an actual dialog on screen. Without it
/// every `confirm` decision times out and fails closed — nothing shows the
/// prompt the coordinator is waiting on an answer to.
///
/// Only one dialog is ever on screen at a time; further requests queue and
/// are shown in the order they were made, oldest first, regardless of which
/// of the two request kinds they are.
///
/// **Fail-closed by construction.** Both dialogs already resolve every
/// non-approval exit (barrier, Escape, back gesture, their own countdown) to
/// a refusal internally — see their class docs. This widget adds one more
/// layer on top: if `showDialog` ever returns without a value at all (for
/// instance a route popped by something outside either dialog's own
/// control), the `?? denied` fallback below still means the only way any
/// request is granted is that specific dialog's own explicit "Approve"
/// button.
/// Request ids whose dialog is currently on screen, shared across every
/// [McpApprovalHost] instance.
///
/// The per-instance guard is not enough on its own. This widget is mounted
/// through `ShadApp.router`'s `builder`, so a rebuild of the app shell can
/// recreate its [State] while a request is still pending — the fresh
/// `initState` then sees an unclaimed slot and pushes a *second* dialog for
/// a request the previous state is already showing. Keying the latch to the
/// request itself, not to whoever happens to be displaying it, makes a
/// duplicate impossible regardless of how many hosts exist.
final Set<String> _dialogsOnScreen = <String>{};

class McpApprovalHost extends ConsumerStatefulWidget {
  final Widget child;

  const McpApprovalHost({super.key, required this.child});

  @override
  ConsumerState<McpApprovalHost> createState() => _McpApprovalHostState();
}

class _McpApprovalHostState extends ConsumerState<McpApprovalHost> {
  StreamSubscription<List<PendingCommandApproval>>? _commandSub;
  StreamSubscription<List<PendingHostAccessApproval>>? _hostAccessSub;
  StreamSubscription<List<PendingRunbookApproval>>? _runbookSub;
  StreamSubscription<List<PendingHostAddApproval>>? _hostAddSub;

  List<PendingCommandApproval> _commands = const [];
  List<PendingHostAccessApproval> _hostAccess = const [];
  List<PendingRunbookApproval> _runbooks = const [];
  List<PendingHostAddApproval> _hostAdds = const [];

  /// id of the request whose dialog is currently on screen, or null between
  /// dialogs. Guards against showing a second dialog while one is already up.
  String? _activeId;

  /// True only while [_activeId]'s dialog is pushed. Between claiming a
  /// request and showing it (the window is still being brought forward) the
  /// top route is the user's page, which is not ours to pop.
  bool _dialogOpen = false;

  Future<T?> _open<T>(Future<T?> dialog) async {
    _dialogOpen = true;
    try {
      return await dialog;
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  void initState() {
    super.initState();
    final coordinator = ref.read(approvalCoordinatorProvider);
    _commands = coordinator.currentCommands;
    _hostAccess = coordinator.currentHostAccess;
    _runbooks = coordinator.currentRunbooks;
    _hostAdds = coordinator.currentHostAdds;
    _hostAddSub = coordinator.pendingHostAdds.listen(_onHostAddsChanged);
    _runbookSub = coordinator.pendingRunbooks.listen(_onRunbooksChanged);
    _commandSub = coordinator.pendingCommands.listen(_onCommandsChanged);
    _hostAccessSub = coordinator.pendingHostAccess.listen(_onHostAccessChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeShowNext());
  }

  @override
  void dispose() {
    _commandSub?.cancel();
    _hostAccessSub?.cancel();
    _runbookSub?.cancel();
    _hostAddSub?.cancel();
    super.dispose();
  }

  void _onCommandsChanged(List<PendingCommandApproval> list) {
    if (!mounted) return;
    setState(() => _commands = list);
    _closeActiveIfAbandoned();
    _maybeShowNext();
  }

  void _onRunbooksChanged(List<PendingRunbookApproval> list) {
    if (!mounted) return;
    setState(() => _runbooks = list);
    _closeActiveIfAbandoned();
    _maybeShowNext();
  }

  void _onHostAddsChanged(List<PendingHostAddApproval> list) {
    if (!mounted) return;
    setState(() => _hostAdds = list);
    _closeActiveIfAbandoned();
    _maybeShowNext();
  }

  void _onHostAccessChanged(List<PendingHostAccessApproval> list) {
    if (!mounted) return;
    setState(() => _hostAccess = list);
    _closeActiveIfAbandoned();
    _maybeShowNext();
  }

  /// If the request currently on screen has left both pending lists, the
  /// coordinator's own fail-closed timer already resolved it — nobody
  /// answered in time. Close the now-stale dialog rather than leave the user
  /// looking at a prompt for a request that is already gone; the resolve()
  /// call that follows the dialog's Future becomes a harmless no-op, since
  /// [ApprovalCoordinator.resolveCommand] / [resolveHostAccess] only act on
  /// requests that are still pending.
  void _closeActiveIfAbandoned() {
    final activeId = _activeId;
    if (activeId == null || !_dialogOpen) return;
    final stillPending =
        _commands.any((c) => c.id == activeId) ||
        _hostAccess.any((h) => h.id == activeId) ||
        _runbooks.any((r) => r.id == activeId) ||
        _hostAdds.any((h) => h.id == activeId);
    if (stillPending) return;
    // Same reason as in [_maybeShowNext]: this widget sits above the
    // Navigator, so it can only reach it through the router's key.
    final navigator = rootNavigatorKey.currentState;
    if (navigator != null && navigator.canPop()) navigator.pop();
  }

  Future<void> _maybeShowNext() async {
    if (_activeId != null) return;
    if (_commands.isEmpty &&
        _hostAccess.isEmpty &&
        _runbooks.isEmpty &&
        _hostAdds.isEmpty) {
      return;
    }

    var nextCommand = _oldest(_commands, (c) => c.requestedAt);
    var nextHostAccess = _oldest(_hostAccess, (h) => h.requestedAt);
    var nextRunbook = _oldest(_runbooks, (r) => r.requestedAt);
    var nextHostAdd = _oldest(_hostAdds, (h) => h.requestedAt);

    // The oldest of the four kinds goes first; the others wait their turn.
    final times = <DateTime>[
      ?nextCommand?.requestedAt,
      ?nextHostAccess?.requestedAt,
      ?nextRunbook?.requestedAt,
      ?nextHostAdd?.requestedAt,
    ]..sort();
    final oldest = times.first;
    if (nextCommand != null && nextCommand.requestedAt != oldest) {
      nextCommand = null;
    }
    if (nextHostAccess != null && nextHostAccess.requestedAt != oldest) {
      nextHostAccess = null;
    }
    if (nextRunbook != null && nextRunbook.requestedAt != oldest) {
      nextRunbook = null;
    }
    if (nextHostAdd != null && nextHostAdd.requestedAt != oldest) {
      nextHostAdd = null;
    }
    // A tie goes to the first of command, host access, runbook, host add.
    if (nextCommand != null) {
      nextHostAccess = null;
      nextRunbook = null;
      nextHostAdd = null;
    } else if (nextHostAccess != null) {
      nextRunbook = null;
      nextHostAdd = null;
    } else if (nextRunbook != null) {
      nextHostAdd = null;
    }

    // Claim the slot synchronously, before any `await`, so a stream event
    // that fires while `bringMcpApprovalWindowForward` is in flight sees
    // `_activeId` already set and does not race a second dialog open.
    final String claimedId;
    if (nextCommand != null) {
      claimedId = nextCommand.id;
    } else if (nextHostAccess != null) {
      claimedId = nextHostAccess.id;
    } else if (nextRunbook != null) {
      claimedId = nextRunbook.id;
    } else if (nextHostAdd != null) {
      claimedId = nextHostAdd.id;
    } else {
      return;
    }
    if (!_dialogsOnScreen.add(claimedId)) return;
    _activeId = claimedId;

    // Every exit below — including an early return or a throw — must
    // release the latch, or no approval dialog is ever shown again.
    void release() {
      // Drop the request we just resolved from the local snapshots *before*
      // releasing the latch. The coordinator's pending lists are broadcast
      // streams, so the updated list that no longer contains this request
      // only arrives in a later microtask — until then `_commands` and
      // `_hostAccess` still hold it. Re-entering `_maybeShowNext` against
      // that stale snapshot re-claims the same id (the latch having just been
      // released) and puts a second, identical dialog on screen for a request
      // that is already answered: the user approves, the agent gets its
      // answer, and the prompt stays up until it is dismissed a second time.
      _commands = _commands.where((c) => c.id != claimedId).toList();
      _hostAccess = _hostAccess.where((h) => h.id != claimedId).toList();
      _runbooks = _runbooks.where((r) => r.id != claimedId).toList();
      _hostAdds = _hostAdds.where((h) => h.id != claimedId).toList();
      _dialogsOnScreen.remove(claimedId);
      // May run twice; a later dialog's latch is not ours to clear.
      if (_activeId == claimedId) _activeId = null;
    }

    try {
      await bringMcpApprovalWindowForward();
      if (!mounted) return;

      final coordinator = ref.read(approvalCoordinatorProvider);
      // The snapshot that picked it can be a stream event behind: answered,
      // cancelled or timed out by now, it must not get a dialog.
      if (!coordinator.isPending(claimedId)) return;

      // NOT `context`: this widget is mounted through `ShadApp.router`'s
      // `builder`, which wraps the Navigator rather than living under it, so
      // `Navigator.of(context)` from here throws "context does not include a
      // Navigator" and no dialog ever appears — the request then times out
      // and fails closed with nothing on screen to explain it.
      final navigatorContext = rootNavigatorKey.currentContext;
      if (navigatorContext == null || !navigatorContext.mounted) return;

      // Counted from now, not from when the agent asked: a request that
      // waited in line behind other prompts gets its full time on screen.
      final expiresAt = coordinator.restartClock(claimedId);
      if (expiresAt == null) return;

      if (nextCommand != null) {
        final decision = await _open(
          McpCommandApprovalDialog.show(
            navigatorContext,
            request: nextCommand.request,
            expiresAt: expiresAt,
          ),
        );
        coordinator.resolveCommand(
          nextCommand.id,
          decision ?? ApprovalDecision.denied,
        );
      } else if (nextRunbook != null) {
        final decision = await _open(
          McpRunbookApprovalDialog.show(
            navigatorContext,
            request: nextRunbook.request,
            expiresAt: expiresAt,
          ),
        );
        coordinator.resolveRunbook(
          nextRunbook.id,
          decision ?? RunbookApprovalDecision.denied,
        );
      } else if (nextHostAdd != null) {
        final decision = await _open(
          McpHostAddDialog.show(
            navigatorContext,
            request: nextHostAdd.request,
            expiresAt: expiresAt,
          ),
        );
        coordinator.resolveHostAdd(
          nextHostAdd.id,
          decision ?? HostAddDecision.denied,
        );
      } else if (nextHostAccess != null) {
        final outcome = await _open(
          McpHostAccessDialog.show(
            navigatorContext,
            request: nextHostAccess.request,
            expiresAt: expiresAt,
          ),
        );
        final result = outcome?.result ?? _allDenied(nextHostAccess.request);
        coordinator.resolveHostAccess(nextHostAccess.id, result);
        final suspend = outcome?.suspendClient ?? false;
        final request = nextHostAccess.request;
        final clientId = request.clientId;
        // Its other prompts go too, before the latch below frees the slot to
        // show the next one of them.
        if (suspend) coordinator.cancelForClient(clientId);
        // Release the latch before the revoke below: the coordinator's update
        // arrives while it is awaited, and with the id still active
        // [_closeActiveIfAbandoned] would pop a route that is not ours.
        release();
        if (suspend) {
          // Same steps as `McpSettingsNotifier.revokeClient`.
          await ref.read(mcpClientRepositoryProvider).revokeClient(clientId);
          await ref.read(mcpSessionPoolProvider).closeForClient(clientId);
          await ref
              .read(mcpGrantRepositoryProvider)
              .revokeAllForClient(clientId);
          await ref
              .read(mcpAuditRepositoryProvider)
              .record(
                clientId: clientId,
                clientName: request.clientName,
                workspaceId: request.workspaceId,
                tool: 'suspend_client',
                args: const {},
                decision: AuditDecision.denied,
              );
        }
      }
    } finally {
      release();
      if (mounted) unawaited(_maybeShowNext());
    }
  }

  T? _oldest<T>(List<T> items, DateTime Function(T) requestedAt) {
    if (items.isEmpty) return null;
    return items.reduce(
      (a, b) => requestedAt(a).isBefore(requestedAt(b)) ? a : b,
    );
  }

  /// Same fallback the dialog itself resolves to if it is ever dismissed
  /// with no outcome at all (see [McpApprovalHost]'s class doc).
  HostAccessResult _allDenied(HostAccessRequest request) => HostAccessResult(
    granted: const [],
    denied: request.candidates
        .map((c) => HostAccessDenial(hostId: c.hostId, reason: 'user_denied'))
        .toList(),
  );

  @override
  Widget build(BuildContext context) => widget.child;
}
