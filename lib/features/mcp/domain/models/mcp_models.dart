import 'dart:async';

import 'mcp_enums.dart';

export '../../../../core/mcp/mcp_errors.dart' show McpToolException;
export '../../../../core/mcp/shell/shell_result.dart';

/// Value types exchanged between the MCP components.
///
/// Every type here is plain data with no Flutter or database dependency, so
/// the domain services can be unit tested without a widget binding. The
/// types the shell layer itself produces or throws live in `core/mcp/` and
/// are re-exported above so importers of this file see one surface.

/// Text with its secrets masked, plus how many were masked.
class RedactionResult {
  final String text;
  final int count;

  const RedactionResult(this.text, this.count);
}

/// Tells one `tools/call` that nobody is waiting for it any more: the agent
/// cancelled it, its window closed, or the server stopped. Whatever the call
/// has not started by then must not start.
class McpCancellation {
  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }
}

/// One command's classification, including the self-correction hint that makes
/// an interactive rejection useful instead of merely blocking.
class CommandClassification {
  final RiskCategory category;

  /// For [RiskCategory.interactive], the batch-mode command to suggest
  /// instead — `top -b -n1` for `top`, `tail -n 200` for `tail -f`.
  final String? batchAlternative;

  /// Human-readable reason, used in approval dialogs and audit rows.
  final String? reason;

  const CommandClassification(
    this.category, {
    this.batchAlternative,
    this.reason,
  });
}

/// What the policy engine decided about one command, and why.
class PolicyDecision {
  final PolicyAction action;
  final RiskCategory category;

  /// Message handed to the agent on a refusal.
  final String? message;

  /// Batch-mode suggestion carried over from the classification.
  final String? hint;

  /// True when the decision came from an approval the user already gave for
  /// this exact command, host and cwd.
  final bool fromRememberedApproval;

  /// In auto mode, why the user is asked. Shown in the approval dialog.
  final String? riskNote;

  const PolicyDecision({
    required this.action,
    required this.category,
    this.message,
    this.hint,
    this.fromRememberedApproval = false,
    this.riskNote,
  });

  /// This decision under [mode], refused when only a remembered approval
  /// allows it and [mode] is read only. The user said yes before the host or
  /// the grant was limited, and read only runs nothing but plain reads.
  PolicyDecision heldTo(McpAccessMode mode) {
    if (!fromRememberedApproval ||
        mode != McpAccessMode.readonly ||
        category == RiskCategory.readonlySafe) {
      return this;
    }
    return PolicyDecision(
      action: PolicyAction.deny,
      category: category,
      message:
          'This command was refused in ${mode.name} mode (category: '
          '${category.wireName}). It was approved before access was limited '
          'to read only.',
    );
  }
}

/// The context a command is judged in.
///
/// The same command is not the same risk everywhere: `rm -rf *` in
/// `/tmp/build` and in `/` differ only by [cwd], which the persistent shell
/// always knows.
class CommandContext {
  final String command;
  final String cwd;
  final McpAccessMode mode;
  final String hostId;
  final String clientId;

  /// Every group (tag) the host belongs to; empty when it has none.
  ///
  /// Carried here so a `group`-scoped policy rule can be evaluated at all.
  /// Without it such a rule silently never matches, which is worse than not
  /// offering group scoping: the user writes a rule, sees it saved, and it
  /// does nothing. A host can carry several tags, so a group rule matches when
  /// any one of them is the rule's group.
  final Set<String> hostGroupIds;

  /// The MCP connection the command arrived on. A "this session" approval
  /// only answers for the connection that recorded it.
  final String? connectionScopeId;

  /// The user the session's shell runs as (`open_session`'s `runAs`), or
  /// null for the SSH login user.
  final String? runAs;

  const CommandContext({
    required this.command,
    required this.cwd,
    required this.mode,
    required this.hostId,
    required this.clientId,
    this.hostGroupIds = const {},
    this.connectionScopeId,
    this.runAs,
  });

  /// What a remembered approval is stored and looked up under, and what the
  /// approval window shows: the command as it effectively runs, so a "yes"
  /// given for the login user never answers for another one.
  String get approvalCommand =>
      runAs == null ? command : 'sudo -u $runAs -- $command';
}

/// One host in an agent's access request, as answered by the user.
class HostAccessGrant {
  final String hostId;
  final McpAccessMode mode;
  final DateTime? expiresAt;

  /// True for a "This session" grant: it ends with the MCP connection it was
  /// granted on, not on a clock, so [expiresAt] alone cannot express it.
  final bool sessionScoped;

  /// Set only when [mode] is below what the agent asked for, so a lower grant
  /// is never silent.
  final McpAccessMode? requestedMode;

  /// Why [mode] is below [requestedMode]: `max_mode` (the host's max access),
  /// `user_lowered` (picked lower in the window), or, for an upgrade of a
  /// grant already held, the denial reason (`user_denied` · `timeout` ·
  /// `cancelled`) with the held grant kept.
  final String? reason;

  const HostAccessGrant({
    required this.hostId,
    required this.mode,
    this.expiresAt,
    this.sessionScoped = false,
    this.requestedMode,
    this.reason,
  });

  Map<String, Object?> toJson() => {
    'hostId': hostId,
    'mode': mode.name,
    if (expiresAt != null) 'expiresAt': expiresAt!.toIso8601String(),
    if (requestedMode != null) 'requestedMode': requestedMode!.name,
    if (reason != null) 'reason': reason,
  };
}

/// A host the user did not grant, and why — the agent needs this to plan
/// around what it cannot reach instead of retrying blindly.
class HostAccessDenial {
  final String hostId;

  /// `user_denied` · `cooldown` · `not_visible` · `timeout`
  final String reason;

  const HostAccessDenial({required this.hostId, required this.reason});

  Map<String, Object?> toJson() => {'hostId': hostId, 'reason': reason};
}

/// The answer to one `request_host_access` call. Partial approval is the
/// normal case, not an edge case.
class HostAccessResult {
  final List<HostAccessGrant> granted;
  final List<HostAccessDenial> denied;

  const HostAccessResult({required this.granted, required this.denied});

  Map<String, Object?> toJson() => {
    'granted': granted.map((g) => g.toJson()).toList(),
    'denied': denied.map((d) => d.toJson()).toList(),
  };
}

/// The user's answer to a single command approval prompt.
class ApprovalDecision {
  final bool approved;

  /// How long to remember an approval. Ignored when [approved] is false, and
  /// forced to [ApprovalScope.once] when the command may not be remembered.
  final ApprovalScope scope;

  const ApprovalDecision({
    required this.approved,
    this.scope = ApprovalScope.once,
  });

  static const denied = ApprovalDecision(approved: false);
}

/// A pending command approval handed to the UI.
class CommandApprovalRequest {
  final String clientId;
  final String clientName;
  final String hostId;
  final String hostLabel;
  final String command;
  final String cwd;
  final RiskCategory category;

  /// False when this command may not be remembered: anything the classifier
  /// cannot read, or a credential read. The dialog
  /// greys out the remember options rather than hiding them, so the user can
  /// see the rule exists.
  final bool canRemember;

  /// Set when this asks about `upload_file` / `download_file` rather than a
  /// shell command. The dialog then shows these facts instead of a command
  /// that will run, and [command] is only a one-line summary for lists.
  final FileTransferApproval? transfer;

  /// What the agent says this does, already sanitized
  /// (`McpArgReaders.agentDescription`). Shown labelled as the agent's claim;
  /// nothing decides on it.
  final String? description;

  /// [PolicyDecision.riskNote].
  final String? riskNote;

  /// The call that asks. Cancelled, the request is refused and its window
  /// closes.
  final McpCancellation? cancellation;

  const CommandApprovalRequest({
    required this.clientId,
    required this.clientName,
    required this.hostId,
    required this.hostLabel,
    required this.command,
    required this.cwd,
    required this.category,
    required this.canRemember,
    this.transfer,
    this.description,
    this.riskNote,
    this.cancellation,
  });
}

/// What the user needs to judge one file transfer: which way, both paths
/// exactly as they will be used, how big, and whether a file is replaced.
class FileTransferApproval {
  final bool upload;
  final String localPath;

  /// Absolute and resolved through the server's realpath.
  final String remotePath;

  /// Null when the server does not report a size.
  final int? bytes;

  /// Whether the destination (remote for an upload, local for a download)
  /// exists and will be replaced.
  final bool replacesExisting;

  const FileTransferApproval({
    required this.upload,
    required this.localPath,
    required this.remotePath,
    required this.bytes,
    required this.replacesExisting,
  });
}

/// One step of a runbook as the approval dialog lists it.
class RunbookApprovalStep {
  final int order;

  /// `command`, `snippet` or `approval`.
  final String kind;

  /// The command, the snippet's current code, or the approval message.
  final String text;

  const RunbookApprovalStep({
    required this.order,
    required this.kind,
    required this.text,
  });
}

/// A target host of a runbook approval.
class RunbookApprovalHost {
  final String id;
  final String label;

  const RunbookApprovalHost({required this.id, required this.label});
}

/// A secret variable the user has to type into the approval dialog, because an
/// agent may not pass one.
class RunbookSecretField {
  final String name;
  final String label;
  final bool required;
  final String? description;

  const RunbookSecretField({
    required this.name,
    required this.label,
    this.required = true,
    this.description,
  });
}

/// A pending runbook-run approval handed to the UI.
///
/// A runbook is several commands on several hosts, so this is asked every
/// time, whatever the policy mode and whatever was approved before: nothing
/// about a single command's approval says anything about a whole run.
class RunbookApprovalRequest {
  final String clientId;
  final String clientName;
  final String runbookTitle;
  final List<RunbookApprovalStep> steps;
  final List<RunbookApprovalHost> hosts;
  final String strategyLabel;

  /// The non-secret values the agent supplied, shown as they will be used.
  final Map<String, String> variables;
  final List<RunbookSecretField> secretFields;

  /// A `run_snippet` request: the dialog names it a snippet.
  final bool isSnippet;

  /// What the agent says the run is for, sanitized as for
  /// [CommandApprovalRequest.description]. Shown as the agent's claim only.
  final String? description;

  /// The call that asks. Cancelled, the request is refused and its window
  /// closes.
  final McpCancellation? cancellation;

  const RunbookApprovalRequest({
    required this.clientId,
    required this.clientName,
    required this.runbookTitle,
    required this.steps,
    required this.hosts,
    required this.strategyLabel,
    this.variables = const {},
    this.secretFields = const [],
    this.description,
    this.isSnippet = false,
    this.cancellation,
  });
}

/// The user's answer to a [RunbookApprovalRequest].
class RunbookApprovalDecision {
  final bool approved;

  /// What the user typed for each [RunbookSecretField]. Only ever in memory:
  /// they go to the run and nowhere else.
  final Map<String, String> secretValues;

  const RunbookApprovalDecision({
    required this.approved,
    this.secretValues = const {},
  });

  static const denied = RunbookApprovalDecision(approved: false);
}

/// A pending host-access approval handed to the UI.
class HostAccessRequest {
  final String clientId;
  final String clientName;

  /// The client's own workspace, so a "Deny and suspend" can be audited
  /// where the request came from.
  final String workspaceId;
  final String reason;
  final List<HostAccessCandidate> candidates;

  /// The call that asks. Cancelled, the request is refused and its window
  /// closes.
  final McpCancellation? cancellation;

  const HostAccessRequest({
    required this.clientId,
    required this.clientName,
    required this.workspaceId,
    required this.reason,
    required this.candidates,
    this.cancellation,
  });
}

/// One row in the host-access approval window, pre-filled with the mode the
/// agent asked for, never above the host's own max access.
class HostAccessCandidate {
  final String hostId;
  final String label;
  final McpAccessMode suggestedMode;

  /// The host's max access: the window offers no mode above it.
  final McpAccessMode maxMode;

  const HostAccessCandidate({
    required this.hostId,
    required this.label,
    required this.suggestedMode,
    required this.maxMode,
  });
}

/// An agent's `add_host`: the address it proposed, for the user to save or
/// refuse. Credentials never come from the agent: the user picks one of
/// [identities] in the window, or none.
class HostAddRequest {
  final String clientId;
  final String clientName;
  final String label;
  final String hostname;
  final int port;
  final String? username;

  /// The workspace's identities, for the window's picker. Never sent to the
  /// agent.
  final List<HostAddIdentity> identities;

  /// The call that asks. Cancelled, the request is refused and its window
  /// closes.
  final McpCancellation? cancellation;

  const HostAddRequest({
    required this.clientId,
    required this.clientName,
    required this.label,
    required this.hostname,
    required this.port,
    this.username,
    this.identities = const [],
    this.cancellation,
  });
}

/// One identity the user may attach to the new host.
class HostAddIdentity {
  final String id;
  final String title;
  final String username;

  const HostAddIdentity({
    required this.id,
    required this.title,
    required this.username,
  });
}

/// The user's answer to a [HostAddRequest].
class HostAddDecision {
  final bool approved;

  /// The identity the user attached, or null for none.
  final String? identityId;

  const HostAddDecision({required this.approved, this.identityId});

  static const denied = HostAddDecision(approved: false);
}
