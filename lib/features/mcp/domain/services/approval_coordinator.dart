import 'dart:async';

import 'package:uuid/uuid.dart';

import '../models/mcp_enums.dart';
import '../models/mcp_models.dart';

/// A command approval waiting on a human answer.
class PendingCommandApproval {
  final String id;
  final CommandApprovalRequest request;
  final DateTime requestedAt;
  final DateTime expiresAt;

  const PendingCommandApproval({
    required this.id,
    required this.request,
    required this.requestedAt,
    required this.expiresAt,
  });
}

/// A host-access request waiting on a human answer.
class PendingHostAccessApproval {
  final String id;
  final HostAccessRequest request;
  final DateTime requestedAt;
  final DateTime expiresAt;

  const PendingHostAccessApproval({
    required this.id,
    required this.request,
    required this.requestedAt,
    required this.expiresAt,
  });
}

/// A runbook-run approval waiting on a human answer.
class PendingRunbookApproval {
  final String id;
  final RunbookApprovalRequest request;
  final DateTime requestedAt;
  final DateTime expiresAt;

  const PendingRunbookApproval({
    required this.id,
    required this.request,
    required this.requestedAt,
    required this.expiresAt,
  });
}

/// What every waiting request shares: its answer, and a timeout that
/// [restart] counts again from now.
class _Pending<R> {
  final String id;
  final Duration timeout;
  final void Function() _onTimeout;
  final Completer<R> completer = Completer<R>();
  final DateTime requestedAt = DateTime.now().toUtc();
  late DateTime expiresAt = requestedAt.add(timeout);
  Timer timer;

  _Pending(this.id, this.timeout, this._onTimeout)
    : timer = Timer(timeout, _onTimeout);

  DateTime restart() {
    timer.cancel();
    timer = Timer(timeout, _onTimeout);
    return expiresAt = DateTime.now().toUtc().add(timeout);
  }
}

class _PendingRunbook extends _Pending<RunbookApprovalDecision> {
  final RunbookApprovalRequest request;

  _PendingRunbook(super.id, super.timeout, super.onTimeout, this.request);

  PendingRunbookApproval get pending => PendingRunbookApproval(
    id: id,
    request: request,
    requestedAt: requestedAt,
    expiresAt: expiresAt,
  );
}

/// A host-add approval waiting on a human answer.
class PendingHostAddApproval {
  final String id;
  final HostAddRequest request;
  final DateTime requestedAt;
  final DateTime expiresAt;

  const PendingHostAddApproval({
    required this.id,
    required this.request,
    required this.requestedAt,
    required this.expiresAt,
  });
}

class _PendingHostAdd extends _Pending<HostAddDecision> {
  final HostAddRequest request;

  _PendingHostAdd(super.id, super.timeout, super.onTimeout, this.request);

  PendingHostAddApproval get pending => PendingHostAddApproval(
    id: id,
    request: request,
    requestedAt: requestedAt,
    expiresAt: expiresAt,
  );
}

class _PendingCommand extends _Pending<ApprovalDecision> {
  final CommandApprovalRequest request;

  _PendingCommand(super.id, super.timeout, super.onTimeout, this.request);

  PendingCommandApproval get pending => PendingCommandApproval(
    id: id,
    request: request,
    requestedAt: requestedAt,
    expiresAt: expiresAt,
  );
}

class _PendingHostAccess extends _Pending<HostAccessResult> {
  final HostAccessRequest request;

  _PendingHostAccess(super.id, super.timeout, super.onTimeout, this.request);

  PendingHostAccessApproval get pending => PendingHostAccessApproval(
    id: id,
    request: request,
    requestedAt: requestedAt,
    expiresAt: expiresAt,
  );
}

/// The seam between the headless policy layer and the UI.
///
/// Nothing in this class knows about widgets: a request comes in as plain
/// data, goes out on a [Stream] the UI watches, and the UI's eventual answer
/// comes back in through [resolveCommand] / [resolveHostAccess] to complete
/// the [Future] the caller (a tool handler, deep in `domain/services`, with
/// no `BuildContext` anywhere near it) is awaiting. This is deliberate, per
/// `docs/mcp_plan.md` §"AGENTS.md ile uyum": no class under
/// `domain/services` may take a `BuildContext` or import Flutter.
///
/// **Every timeout is fail-closed.** An unanswered command approval resolves
/// to [ApprovalDecision.denied]; an unanswered host-access request resolves
/// to every candidate denied with reason `"timeout"`. An unanswered prompt
/// is a refusal, never a grant — the agent can always ask again, but a
/// command that ran unattended on a production host cannot be un-run. A
/// request whose call is cancelled (`McpCancellation`) is refused the same
/// way, at once: nobody is left to receive the answer.
class ApprovalCoordinator {
  final Uuid _uuid = const Uuid();

  final Map<String, _PendingCommand> _commands = {};
  final Map<String, _PendingHostAccess> _hostAccess = {};
  final Map<String, _PendingRunbook> _runbooks = {};
  final Map<String, _PendingHostAdd> _hostAdds = {};
  final StreamController<List<PendingHostAddApproval>> _hostAddsController =
      StreamController<List<PendingHostAddApproval>>.broadcast();

  Stream<List<PendingHostAddApproval>> get pendingHostAdds =>
      _hostAddsController.stream;
  List<PendingHostAddApproval> get currentHostAdds =>
      _hostAdds.values.map((h) => h.pending).toList(growable: false);

  final StreamController<List<PendingCommandApproval>> _commandsController =
      StreamController<List<PendingCommandApproval>>.broadcast();
  final StreamController<List<PendingHostAccessApproval>>
  _hostAccessController =
      StreamController<List<PendingHostAccessApproval>>.broadcast();

  final StreamController<List<PendingRunbookApproval>> _runbooksController =
      StreamController<List<PendingRunbookApproval>>.broadcast();

  Stream<List<PendingRunbookApproval>> get pendingRunbooks =>
      _runbooksController.stream;
  List<PendingRunbookApproval> get currentRunbooks =>
      _runbooks.values.map((r) => r.pending).toList(growable: false);

  Stream<List<PendingCommandApproval>> get pendingCommands =>
      _commandsController.stream;
  Stream<List<PendingHostAccessApproval>> get pendingHostAccess =>
      _hostAccessController.stream;

  List<PendingCommandApproval> get currentCommands =>
      _commands.values.map((c) => c.pending).toList(growable: false);
  List<PendingHostAccessApproval> get currentHostAccess =>
      _hostAccess.values.map((h) => h.pending).toList(growable: false);

  /// Whether [id] still waits on an answer. Unlike the streams, this is never
  /// an event behind.
  bool isPending(String id) =>
      _commands.containsKey(id) ||
      _hostAccess.containsKey(id) ||
      _runbooks.containsKey(id) ||
      _hostAdds.containsKey(id);

  /// Registers one command approval and returns a [Future] that completes
  /// when the user answers, or with [ApprovalDecision.denied] if [timeout]
  /// elapses first.
  Future<ApprovalDecision> requestCommandApproval(
    CommandApprovalRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) {
    final cancellation = request.cancellation;
    if (cancellation?.isCancelled ?? false) {
      return Future.value(ApprovalDecision.denied);
    }
    final id = _uuid.v4();
    final entry = _commands[id] = _PendingCommand(
      id,
      timeout,
      () => _completeCommand(id, ApprovalDecision.denied),
      request,
    );
    unawaited(
      cancellation?.whenCancelled.then(
        (_) => _completeCommand(id, ApprovalDecision.denied),
      ),
    );
    _emitCommands();
    return entry.completer.future;
  }

  /// Registers one runbook-run approval and returns a [Future] that completes
  /// when the user answers, or with [RunbookApprovalDecision.denied] if
  /// [timeout] elapses first. Fail-closed like every other request here: an
  /// unanswered run is a refused run.
  Future<RunbookApprovalDecision> requestRunbookApproval(
    RunbookApprovalRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) {
    final cancellation = request.cancellation;
    if (cancellation?.isCancelled ?? false) {
      return Future.value(RunbookApprovalDecision.denied);
    }
    final id = _uuid.v4();
    final entry = _runbooks[id] = _PendingRunbook(
      id,
      timeout,
      () => _completeRunbook(id, RunbookApprovalDecision.denied),
      request,
    );
    unawaited(
      cancellation?.whenCancelled.then(
        (_) => _completeRunbook(id, RunbookApprovalDecision.denied),
      ),
    );
    _emitRunbooks();
    return entry.completer.future;
  }

  /// Answers a pending runbook approval.
  void resolveRunbook(String id, RunbookApprovalDecision decision) {
    _completeRunbook(id, decision);
  }

  void _completeRunbook(String id, RunbookApprovalDecision decision) {
    final entry = _runbooks.remove(id);
    if (entry == null) return;
    entry.timer.cancel();
    if (!entry.completer.isCompleted) entry.completer.complete(decision);
    _emitRunbooks();
  }

  void _emitRunbooks() {
    if (_runbooksController.isClosed) return;
    _runbooksController.add(currentRunbooks);
  }

  /// Registers one host-add approval; an unanswered one is refused when
  /// [timeout] elapses.
  Future<HostAddDecision> requestHostAdd(
    HostAddRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) {
    final cancellation = request.cancellation;
    if (cancellation?.isCancelled ?? false) {
      return Future.value(HostAddDecision.denied);
    }
    final id = _uuid.v4();
    final entry = _hostAdds[id] = _PendingHostAdd(
      id,
      timeout,
      () => _completeHostAdd(id, HostAddDecision.denied),
      request,
    );
    unawaited(
      cancellation?.whenCancelled.then(
        (_) => _completeHostAdd(id, HostAddDecision.denied),
      ),
    );
    _emitHostAdds();
    return entry.completer.future;
  }

  void resolveHostAdd(String id, HostAddDecision decision) =>
      _completeHostAdd(id, decision);

  void _completeHostAdd(String id, HostAddDecision decision) {
    final entry = _hostAdds.remove(id);
    if (entry == null) return;
    entry.timer.cancel();
    if (!entry.completer.isCompleted) entry.completer.complete(decision);
    _emitHostAdds();
  }

  void _emitHostAdds() {
    if (_hostAddsController.isClosed) return;
    _hostAddsController.add(currentHostAdds);
  }

  /// Registers one host-access request and returns a [Future] that completes
  /// when the user answers, or with every candidate denied (reason
  /// `"timeout"`) if [timeout] elapses first.
  Future<HostAccessResult> requestHostAccess(
    HostAccessRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) {
    final cancellation = request.cancellation;
    if (cancellation?.isCancelled ?? false) {
      return Future.value(_allDenied(request, 'cancelled'));
    }
    final id = _uuid.v4();
    final entry = _hostAccess[id] = _PendingHostAccess(
      id,
      timeout,
      () => _completeHostAccess(id, _allDenied(request, 'timeout')),
      request,
    );
    unawaited(
      cancellation?.whenCancelled.then(
        (_) => _completeHostAccess(id, _allDenied(request, 'cancelled')),
      ),
    );
    _emitHostAccess();
    return entry.completer.future;
  }

  /// Restarts [id]'s timeout from now and returns its new deadline, or null
  /// when it is no longer pending. Called as its window goes on screen: a
  /// request of any kind that waited in line behind other prompts must not
  /// run out before the user has even seen it.
  DateTime? restartClock(String id) {
    _Pending<Object?>? entry = _commands[id];
    entry ??= _hostAccess[id];
    entry ??= _runbooks[id];
    entry ??= _hostAdds[id];
    return entry?.restart();
  }

  HostAccessResult _allDenied(HostAccessRequest request, String reason) {
    return HostAccessResult(
      granted: const [],
      denied: request.candidates
          .map((c) => HostAccessDenial(hostId: c.hostId, reason: reason))
          .toList(),
    );
  }

  /// Answers a pending command approval, e.g. from the approval dialog.
  ///
  /// When [PendingCommandApproval.request]'s `canRemember` is false, the
  /// incoming [decision]'s scope is forced down to [ApprovalScope.once]
  /// here, unconditionally. The dialog greys the remember options out for
  /// exactly this case, but this coordinator does not trust the UI layer to
  /// have actually enforced that — the production-safety rule in
  /// `PolicyEngine.canRemember` only holds if nothing downstream of it can
  /// be talked out of it.
  void resolveCommand(String id, ApprovalDecision decision) {
    final entry = _commands[id];
    if (entry == null) return; // already resolved or timed out.
    final safeDecision = entry.pending.request.canRemember
        ? decision
        : ApprovalDecision(
            approved: decision.approved,
            scope: ApprovalScope.once,
          );
    _completeCommand(id, safeDecision);
  }

  void _completeCommand(String id, ApprovalDecision decision) {
    final entry = _commands.remove(id);
    if (entry == null) return;
    entry.timer.cancel();
    if (!entry.completer.isCompleted) entry.completer.complete(decision);
    _emitCommands();
  }

  /// Answers a pending host-access request.
  ///
  /// Partial approval is the normal path, not an edge case: [result] may
  /// grant some candidates and deny others, each granted candidate with its
  /// own [McpAccessMode].
  void resolveHostAccess(String id, HostAccessResult result) {
    _completeHostAccess(id, result);
  }

  void _completeHostAccess(String id, HostAccessResult result) {
    final entry = _hostAccess.remove(id);
    if (entry == null) return;
    entry.timer.cancel();
    if (!entry.completer.isCompleted) entry.completer.complete(result);
    _emitHostAccess();
  }

  /// Resolves every outstanding prompt to a refusal immediately, instead of
  /// waiting out its own timer. Used for a vault lock and the panic button —
  /// both need every open prompt gone right now. Same fail-closed rule as a
  /// timeout: nothing produced here is ever a grant.
  void cancelAll() {
    for (final id in _commands.keys.toList()) {
      _completeCommand(id, ApprovalDecision.denied);
    }
    for (final id in _runbooks.keys.toList()) {
      _completeRunbook(id, RunbookApprovalDecision.denied);
    }
    for (final id in _hostAdds.keys.toList()) {
      _completeHostAdd(id, HostAddDecision.denied);
    }
    for (final id in _hostAccess.keys.toList()) {
      final entry = _hostAccess[id];
      if (entry == null) continue;
      _completeHostAccess(id, _allDenied(entry.pending.request, 'cancelled'));
    }
  }

  /// [cancelAll] for one client: a revoked client's open prompts are refused
  /// now, so none of them can still be approved after the revoke.
  void cancelForClient(String clientId) {
    for (final e in _commands.entries.toList()) {
      if (e.value.pending.request.clientId != clientId) continue;
      _completeCommand(e.key, ApprovalDecision.denied);
    }
    for (final e in _runbooks.entries.toList()) {
      if (e.value.pending.request.clientId != clientId) continue;
      _completeRunbook(e.key, RunbookApprovalDecision.denied);
    }
    for (final e in _hostAdds.entries.toList()) {
      if (e.value.pending.request.clientId != clientId) continue;
      _completeHostAdd(e.key, HostAddDecision.denied);
    }
    for (final e in _hostAccess.entries.toList()) {
      final request = e.value.pending.request;
      if (request.clientId != clientId) continue;
      _completeHostAccess(e.key, _allDenied(request, 'cancelled'));
    }
  }

  void _emitCommands() {
    if (_commandsController.isClosed) return;
    _commandsController.add(currentCommands);
  }

  void _emitHostAccess() {
    if (_hostAccessController.isClosed) return;
    _hostAccessController.add(currentHostAccess);
  }

  void dispose() {
    cancelAll();
    _commandsController.close();
    _hostAccessController.close();
    _runbooksController.close();
    _hostAddsController.close();
  }
}
