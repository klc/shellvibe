import '../../../../core/mcp/mcp_protocol.dart';
import '../../../../core/mcp/mcp_tool_catalog.dart';
import '../../../../shared/database/daos/hosts_dao.dart';
import '../../../hosts/data/repositories/hosts_repository.dart';
import '../../../hosts/domain/models/host_model.dart';
import '../../domain/models/mcp_enums.dart';
import '../../domain/models/mcp_models.dart';
import '../../domain/services/approval_coordinator.dart';
import '../../domain/services/policy_engine.dart';
import '../mcp_session_pool.dart';
import '../repositories/mcp_approval_repository.dart';
import '../repositories/mcp_audit_repository.dart';
import '../repositories/mcp_grant_repository.dart';
import 'mcp_tool_handler.dart';

/// `open_session` — turns a host grant into a live, normalized shell.
///
/// Deliberately does NOT prompt for access itself: `docs/mcp_plan.md`'s
/// access model requires the agent to front-load every host it needs via
/// `request_host_access` in one batched, partially-approvable window. If
/// this tool opened its own approval window on a missing grant, that
/// contract would be bypassable one host at a time, defeating the point of
/// batching. A missing grant is therefore always `HOST_ACCESS_REQUIRED`,
/// never a fresh prompt.
class OpenSessionTool with McpArgReaders implements McpToolHandler {
  final McpSessionPool sessionPool;
  final HostsRepository hostsRepository;
  final HostsDao hostsDao;
  final McpGrantRepository grantRepository;
  final McpApprovalRepository approvalRepository;
  final McpAuditRepository auditRepository;
  final PolicyEngine policyEngine;
  final ApprovalCoordinator approvalCoordinator;

  const OpenSessionTool({
    required this.sessionPool,
    required this.hostsRepository,
    required this.hostsDao,
    required this.grantRepository,
    required this.approvalRepository,
    required this.auditRepository,
    required this.policyEngine,
    required this.approvalCoordinator,
  });

  /// A plain POSIX-style user name. It goes into the exec request unquoted
  /// (see [PersistentShellSession.remoteCommandAs]), so nothing else passes.
  static final _userName = RegExp(r'^[A-Za-z_][A-Za-z0-9_.-]{0,31}$');

  @override
  String get name => 'open_session';

  @override
  McpToolDefinition get definition => mcpToolDefinition(name);

  @override
  Future<Object?> execute(McpToolContext ctx, Map<String, Object?> args) async {
    final hostId = requireString(args, 'hostId');
    final runAs = optionalString(args, 'runAs');
    if (runAs != null && !_userName.hasMatch(runAs)) {
      throw McpToolException(
        McpErrorCode.internal,
        'Argument "runAs" must be a plain user name (letters, digits, '
        '"_", "." or "-", not starting with a digit, "." or "-").',
      );
    }

    final mode = await grantRepository.effectiveMode(
      ctx.clientId,
      hostId,
      connectionScopeId: ctx.connectionScopeId,
    );
    if (mode == null) {
      await _audit(ctx, hostId, null, AuditDecision.autoDenied);
      throw McpToolException(
        McpErrorCode.hostAccessRequired,
        'No access grant for host "$hostId". Call request_host_access for '
        'this host before opening a session.',
      );
    }

    final host = await hostsRepository.getHostById(hostId);
    // Hiding a host from agents must also stop new sessions on it, not just
    // drop it from listings: an existing grant is not a way around it.
    final row = await hostsDao.getHostById(hostId);
    if (host == null ||
        host.workspaceId != ctx.workspaceId ||
        row == null ||
        !row.mcpVisible) {
      await _audit(ctx, hostId, null, AuditDecision.autoDenied);
      throw McpToolException(
        McpErrorCode.hostNotVisible,
        'No host with id "$hostId" is visible to this client.',
      );
    }

    final effectiveMode = mode.atMost(
      McpAccessMode.fromName(row.mcpDefaultMode),
    );
    var decision = AuditDecision.allowed;
    if (runAs != null) {
      decision = await _approveRunAs(ctx, host, effectiveMode, runAs);
    }

    // Whatever was awaited above, the server may have stopped meanwhile: a
    // session opened now would be one nothing closes.
    ctx.throwIfCancelled();

    final McpSession session;
    final String uname;
    final String shell;
    final String user;
    try {
      session = await sessionPool.open(
        clientId: ctx.clientId,
        connectionScopeId: ctx.connectionScopeId,
        clientName: ctx.clientName,
        mode: effectiveMode.name,
        host: host,
        runAs: runAs,
      );
      try {
        // `uname -a` / `echo $0` / `id -un` are run unquoted-literal on
        // purpose (not passed through the agent's own command path): they
        // are fixed diagnostic probes, not agent input, so there is nothing
        // here for the policy engine to evaluate — every open session gets
        // exactly these reads regardless of host mode.
        uname = (await session.shell.run('uname -a')).stdout.trim();
        shell = (await session.shell.run(r'echo $0')).stdout.trim();
        user = (await session.shell.run('id -un')).stdout.trim();
        // Closed or given up on while the probes ran.
        sessionPool.requireOwned(
          ctx.clientId,
          ctx.connectionScopeId,
          session.sessionId,
        );
        ctx.throwIfCancelled();
      } catch (_) {
        // The agent never learns this session's id, so it could not close it.
        await sessionPool.close(session.sessionId);
        rethrow;
      }
    } catch (_) {
      await _audit(ctx, hostId, host.label, AuditDecision.error, runAs: runAs);
      rethrow;
    }
    session.lastActivityAt = DateTime.now();

    // The policy treats every command here as running as [runAs]; a shell
    // that came up as anyone else must not be handed out.
    if (runAs != null && user != runAs) {
      await sessionPool.close(session.sessionId, reason: 'wrong user');
      await _audit(ctx, hostId, host.label, AuditDecision.error, runAs: runAs);
      throw McpToolException(
        McpErrorCode.shellUnsupported,
        'The shell came up as "$user" instead of "$runAs", so the session '
        'was closed.',
      );
    }
    await _audit(
      ctx,
      hostId,
      host.label,
      decision,
      sessionId: session.sessionId,
      runAs: runAs,
    );

    return {
      'sessionId': session.sessionId,
      'cwd': session.shell.cwd,
      'shell': shell,
      'uname': uname,
      'user': user,
      'mode': effectiveMode.name,
      'tabId': session.tabId,
    };
  }

  /// Puts the switch to [runAs] through the policy as the `sudo` command it
  /// amounts to, and asks the user when the policy says so. Returns how it
  /// was decided; throws when it was refused.
  Future<AuditDecision> _approveRunAs(
    McpToolContext ctx,
    HostModel host,
    McpAccessMode mode,
    String runAs,
  ) async {
    final command = 'sudo -u $runAs -s';
    final policy = (await policyEngine.evaluate(
      CommandContext(
        command: command,
        cwd: '',
        mode: mode,
        hostId: host.id,
        clientId: ctx.clientId,
        hostGroupIds: (await hostsDao.getMembershipsForHost(
          host.id,
        )).map((m) => m.groupId).toSet(),
        connectionScopeId: ctx.connectionScopeId,
      ),
      workspaceId: ctx.workspaceId,
    )).heldTo(mode);

    Future<Never> refuse(String message) async {
      await _audit(
        ctx,
        host.id,
        host.label,
        AuditDecision.denied,
        runAs: runAs,
      );
      throw McpToolException(
        McpErrorCode.policyDenied,
        message,
        details: {'category': policy.category.wireName},
      );
    }

    switch (policy.action) {
      case PolicyAction.allow:
        return AuditDecision.allowed;
      case PolicyAction.deny:
      case PolicyAction.rejectInteractive:
        return refuse(
          'Opening a session as "$runAs" was refused in ${mode.name} mode.',
        );
      case PolicyAction.confirm:
        final approval = await approvalCoordinator.requestCommandApproval(
          CommandApprovalRequest(
            clientId: ctx.clientId,
            clientName: ctx.clientName,
            hostId: host.id,
            hostLabel: host.label,
            command: command,
            cwd: '',
            category: policy.category,
            canRemember: policyEngine.canRemember(policy.category),
            description: 'Open a session where every command runs as "$runAs".',
            cancellation: ctx.cancellation,
          ),
        );
        if (!approval.approved) {
          return refuse('The user declined to open a session as "$runAs".');
        }
        if (approval.scope != ApprovalScope.once) {
          await approvalRepository.remember(
            clientId: ctx.clientId,
            hostId: host.id,
            cwd: '',
            command: command,
            scope: approval.scope,
            connectionScopeId: ctx.connectionScopeId,
          );
        }
        return AuditDecision.confirmed;
    }
  }

  Future<void> _audit(
    McpToolContext ctx,
    String hostId,
    String? hostLabel,
    AuditDecision decision, {
    String? sessionId,
    String? runAs,
  }) => auditRepository.record(
    clientId: ctx.clientId,
    clientName: ctx.clientName,
    workspaceId: ctx.workspaceId,
    hostId: hostId,
    hostLabel: hostLabel,
    tool: name,
    args: {'sessionId': ?sessionId, 'runAs': ?runAs},
    decision: decision,
    category: runAs == null ? null : RiskCategory.privilege,
  );
}

/// `list_sessions` — every session this client currently holds, across every
/// host.
class ListSessionsTool implements McpToolHandler {
  final McpSessionPool sessionPool;

  const ListSessionsTool({required this.sessionPool});

  @override
  String get name => 'list_sessions';

  @override
  McpToolDefinition get definition => mcpToolDefinition(name);

  @override
  Future<Object?> execute(McpToolContext ctx, Map<String, Object?> args) async {
    final sessions = sessionPool.sessionsForClient(
      ctx.clientId,
      connectionScopeId: ctx.connectionScopeId,
    );
    return sessions
        .map(
          (session) => {
            'sessionId': session.sessionId,
            'hostId': session.hostId,
            'hostLabel': session.hostLabel,
            'runAs': ?session.runAs,
            'cwd': session.shell.cwd,
            'openedAt': session.openedAt.toUtc().toIso8601String(),
            'busy': session.busy,
          },
        )
        .toList();
  }
}

/// `close_session` — ends one session immediately, freeing its slot against
/// the per-client session cap.
class CloseSessionTool with McpArgReaders implements McpToolHandler {
  final McpSessionPool sessionPool;
  final McpAuditRepository auditRepository;

  const CloseSessionTool({
    required this.sessionPool,
    required this.auditRepository,
  });

  @override
  String get name => 'close_session';

  @override
  McpToolDefinition get definition => mcpToolDefinition(name);

  @override
  Future<Object?> execute(McpToolContext ctx, Map<String, Object?> args) async {
    final sessionId = requireString(args, 'sessionId');
    final session = sessionPool.requireOwned(
      ctx.clientId,
      ctx.connectionScopeId,
      sessionId,
    );
    await sessionPool.close(sessionId);
    await _auditSessionCall(auditRepository, ctx, name, session);
    return {'ok': true};
  }
}

/// `interrupt` — sends Ctrl-C to a session without waiting for a stuck
/// `run_command` call to time out on its own.
class InterruptTool with McpArgReaders implements McpToolHandler {
  final McpSessionPool sessionPool;
  final McpAuditRepository auditRepository;

  const InterruptTool({
    required this.sessionPool,
    required this.auditRepository,
  });

  @override
  String get name => 'interrupt';

  @override
  McpToolDefinition get definition => mcpToolDefinition(name);

  @override
  Future<Object?> execute(McpToolContext ctx, Map<String, Object?> args) async {
    final sessionId = requireString(args, 'sessionId');
    final session = sessionPool.requireOwned(
      ctx.clientId,
      ctx.connectionScopeId,
      sessionId,
    );
    await session.shell.interrupt();
    session.lastActivityAt = DateTime.now();
    await _auditSessionCall(auditRepository, ctx, name, session);
    final surfaceId = session.tabId;
    if (surfaceId != null) {
      sessionPool.mirror.writeNotice(
        surfaceId,
        'agent interrupted the session — shell rebuilt',
      );
    }
    // `sessionReset` is reported for the same reason `run_command` reports
    // it: interrupting here is implemented by rebuilding the shell, so the
    // agent must know the environment it built up no longer exists.
    return {'ok': true, 'sessionReset': true, 'cwd': session.shell.cwd};
  }
}

/// One `allowed` row for a call that acts on a session the agent already
/// owns (`close_session`, `interrupt`): nothing is asked, but the log must
/// still show that it happened and where.
Future<void> _auditSessionCall(
  McpAuditRepository auditRepository,
  McpToolContext ctx,
  String tool,
  McpSession session,
) => auditRepository.record(
  clientId: ctx.clientId,
  clientName: ctx.clientName,
  workspaceId: ctx.workspaceId,
  hostId: session.hostId,
  hostLabel: session.hostLabel,
  tool: tool,
  args: {'sessionId': session.sessionId},
  decision: AuditDecision.allowed,
);
