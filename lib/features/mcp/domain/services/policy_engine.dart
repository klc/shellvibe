import '../../../../shared/database/app_database.dart';
import '../../../../shared/database/daos/mcp_dao.dart';
import '../../data/repositories/mcp_approval_repository.dart';
import '../models/mcp_enums.dart';
import '../models/mcp_models.dart';
import 'command_classifier.dart';

/// Rates the harm a command could do from 0 (none) to 4 (irreversible), or
/// null when there is no rating to go by.
typedef CommandRiskScorer =
    Future<double?> Function({required String command, required String cwd});

/// Turns one command, in the context it is about to run in, into a
/// [PolicyDecision] — the single place every other MCP tool asks "may this
/// happen?" before it happens.
///
/// See `docs/mcp_plan.md`, "Faz 4 — Politika motoru", for the design this
/// class implements verbatim: the evaluation order, the risk-category
/// decision matrix, and the production override.
class PolicyEngine {
  final McpApprovalRepository approvals;
  final McpDao dao;
  final CommandClassifier classifier;

  /// Only [McpAccessMode.auto] uses it. Without one, auto asks.
  final CommandRiskScorer? riskScorer;

  const PolicyEngine({
    required this.approvals,
    required this.dao,
    this.classifier = const CommandClassifier(),
    this.riskScorer,
  });

  /// Auto mode runs a command rated below this without asking. Measured on
  /// about 225 labelled commands with the model and question pinned in
  /// `JevRiskScorer`: 9 in 10 safe ones pass, about 1 in 100 risky ones do.
  static const autoRiskLimit = 1.5;

  /// Evaluates [ctx] against the full policy stack, in exactly this order
  /// (mirrors the plan's "Değerlendirme sırası" list — do not reorder):
  ///
  /// 1. The grant. Checked by the caller (`run_command` throws
  ///    `HOST_ACCESS_REQUIRED` and hands the live mode in as [CommandContext.mode])
  ///    so the grant is read once per call, not once here and once there.
  /// 2. Is the command [RiskCategory.interactive]? If so, refuse with
  ///    [PolicyAction.rejectInteractive] and hand back the classifier's
  ///    batch-mode hint. This is checked *before* user policy rules on
  ///    purpose: an interactive command cannot run over a PTY-less channel no
  ///    matter what a rule says — there is nothing a rule could allow here.
  /// 3. User-defined policy rules for the workspace (`McpPolicyRules`),
  ///    ascending `priority`; the first enabled rule whose scope and pattern
  ///    match wins outright.
  /// 4. Is there a remembered approval for this exact `(client, host, cwd,
  ///    normalized command)` tuple? If so, allow, flagged
  ///    [PolicyDecision.fromRememberedApproval]. Skipped for the categories
  ///    that are asked about every time ([canRemember]), so a stored row
  ///    cannot outrank that rule.
  /// 5. Classify the command into a [RiskCategory]. (Implementation note:
  ///    the classification is actually computed once, up front, and reused
  ///    for both step 2 and this step — the command only ever goes through
  ///    the regex classifier a single time per call.)
  /// 6. Look up (category × mode) in the decision matrix — see
  ///    [_matrixAction] — to get [PolicyAction.allow], `.confirm` or `.deny`.
  /// 7. In [McpAccessMode.auto], a change that step 6 allows still needs a low
  ///    risk score — see [_autoDecision].
  Future<PolicyDecision> evaluate(
    CommandContext ctx, {
    required String workspaceId,
    DateTime? now,
  }) async {
    // 1. Grant — see the docstring; [ctx.mode] is the live grant.
    final mode = ctx.mode;

    // Classified once, reused by both the interactive check (step 2) and the
    // matrix lookup (steps 5-6).
    final classification = switch (mode) {
      McpAccessMode.auto || McpAccessMode.autonomous =>
        classifier.classifyFullAccess(ctx.command, cwd: ctx.cwd),
      McpAccessMode.readonly ||
      McpAccessMode.guarded => classifier.classify(ctx.command, cwd: ctx.cwd),
    };

    // 2. Interactive commands are refused unconditionally, before any rule
    // gets a say.
    if (classification.category == RiskCategory.interactive) {
      return PolicyDecision(
        action: PolicyAction.rejectInteractive,
        category: RiskCategory.interactive,
        message: _interactiveMessage(ctx.command, classification),
        hint: classification.batchAlternative,
      );
    }

    // A session running as another user is held to read only by refusing
    // everything: read only never runs anything as another user, and no
    // rule may say otherwise.
    if (ctx.runAs != null && mode == McpAccessMode.readonly) {
      return PolicyDecision(
        action: PolicyAction.deny,
        category: RiskCategory.privilege,
        message:
            'This session runs as "${ctx.runAs}", which readonly mode does '
            'not allow. Open a session without runAs.',
      );
    }

    // 3. User-defined policy rules, ascending priority, first match wins.
    final rules = await dao.getPolicyRulesForWorkspace(workspaceId);
    final ruleAction = _matchUserRule(rules, ctx);
    if (ruleAction != null) {
      return _finish(
        PolicyDecision(action: ruleAction, category: classification.category),
        ctx,
      );
    }

    // 4. Remembered approval for this exact (client, host, cwd, command).
    // A category that is asked about every time is never answered by a
    // stored approval, including one recorded before that rule existed.
    final remembered =
        !_alwaysAsks(classification.category) &&
        await approvals.hasApproval(
          clientId: ctx.clientId,
          hostId: ctx.hostId,
          cwd: ctx.cwd,
          command: ctx.approvalCommand,
          connectionScopeId: ctx.connectionScopeId,
          now: now,
        );
    if (remembered) {
      return _finish(
        PolicyDecision(
          action: PolicyAction.allow,
          category: classification.category,
          fromRememberedApproval: true,
        ),
        ctx,
      );
    }

    // 5 & 6. (category × mode) matrix.
    final category = classification.category;
    final action = _runAsFloor(_matrixAction(category, mode), category, ctx);
    return _finish(
      // 7. Auto mode's risk score.
      mode == McpAccessMode.auto &&
              action == PolicyAction.allow &&
              category != RiskCategory.readonlySafe
          ? await _autoDecision(ctx, category)
          : PolicyDecision(action: action, category: category),
      ctx,
    );
  }

  /// Allows [ctx] only on a score below [autoRiskLimit]. Everything else asks,
  /// a missing score included.
  Future<PolicyDecision> _autoDecision(
    CommandContext ctx,
    RiskCategory category,
  ) async {
    final String note;
    if (classifier.hasVariableCommandName(ctx.command)) {
      note = 'Not rated by Jev: the command name comes from a variable.';
    } else {
      final score = await riskScorer?.call(command: ctx.command, cwd: ctx.cwd);
      if (score != null && score < autoRiskLimit) {
        return PolicyDecision(action: PolicyAction.allow, category: category);
      }
      note = score == null
          ? 'Not rated by Jev: no working API key, no answer in time, or the '
                'command seems to contain a secret.'
          : 'Jev rates the risk ${score.toStringAsFixed(1)} out of 4.';
    }
    return PolicyDecision(
      action: PolicyAction.confirm,
      category: category,
      riskNote: note,
    );
  }

  /// In a session running as another user, anything but a plain read gets
  /// at least the answer the same command behind `sudo` would: the user
  /// approved the switch once, not everything the agent then does as that
  /// user, and `sudo` stays a human's call even in autonomous mode. Letting
  /// [RiskCategory.readonlySafe] through is only sound because
  /// `classifyReadonly` fails closed and refuses credential files.
  PolicyAction _runAsFloor(
    PolicyAction action,
    RiskCategory category,
    CommandContext ctx,
  ) {
    if (ctx.runAs == null || category == RiskCategory.readonlySafe) {
      return action;
    }
    final floor = _matrixAction(RiskCategory.privilege, ctx.mode);
    return _strictness(floor) > _strictness(action) ? floor : action;
  }

  static int _strictness(PolicyAction action) => switch (action) {
    PolicyAction.allow => 0,
    PolicyAction.confirm => 1,
    PolicyAction.deny => 2,
    PolicyAction.rejectInteractive => 3,
  };

  /// Whether an approval for this category may be remembered at all —
  /// independent of which [ApprovalScope] the user picks in the dialog.
  ///
  /// These exceptions are non-negotiable:
  ///
  /// - [RiskCategory.opaqueExec] must be looked at every single time,
  ///   everywhere, because the classifier could not read what it actually
  ///   runs — remembering it would mean trusting a blank check forever.
  /// - [RiskCategory.secretRead] must be looked at every single time it is
  ///   asked about. A remembered approval would turn one "yes" into an agent
  ///   that reads the same credentials unasked from then on; only Full access
  ///   on the host grants that.
  bool canRemember(RiskCategory category) => !_alwaysAsks(category);

  /// Decides one `upload_file` / `download_file` call from the facts the
  /// tool established, not from a made-up shell string: the classifier is
  /// never run on a transfer.
  ///
  /// A credential path on either end is [RiskCategory.secretRead]; a
  /// transfer over an existing file, remote or local, is
  /// [RiskCategory.destructiveFs]; anything else is
  /// [RiskCategory.fileTransfer]. Each goes through [_matrixAction], with two
  /// exceptions, both because unlike `cat` through `run_command` the bytes
  /// never pass through `OutputRedactor`: a download without a credential
  /// path asks in readonly instead of being denied, and a credential path
  /// still asks in autonomous, where it may also be a key on this device.
  ///
  /// User policy rules (`McpPolicyRules`) are command-text patterns, so they
  /// are not applied here, and no remembered approval answers a transfer:
  /// the tool asks with `canRemember: false` every time.
  PolicyDecision evaluateTransfer({
    required bool upload,
    required bool replacesExisting,
    required bool touchesCredentialPath,
    required McpAccessMode mode,
  }) {
    final category = touchesCredentialPath
        ? RiskCategory.secretRead
        : replacesExisting
        ? RiskCategory.destructiveFs
        : RiskCategory.fileTransfer;
    final action =
        !upload &&
            category != RiskCategory.secretRead &&
            mode == McpAccessMode.readonly
        ? PolicyAction.confirm
        : touchesCredentialPath && mode == McpAccessMode.autonomous
        ? PolicyAction.confirm
        : _matrixAction(category, mode);
    return PolicyDecision(
      action: action,
      category: category,
      message: switch (action) {
        PolicyAction.deny =>
          'This file transfer was refused in ${mode.name} mode (category: '
              '${category.wireName}).',
        PolicyAction.confirm =>
          'This file transfer needs user confirmation in ${mode.name} mode '
              '(category: ${category.wireName}).',
        PolicyAction.allow || PolicyAction.rejectInteractive => null,
      },
    );
  }

  /// Categories whose approval is never remembered.
  static bool _alwaysAsks(RiskCategory category) =>
      category == RiskCategory.opaqueExec ||
      category == RiskCategory.secretRead;

  // -------------------------------------------------------------------
  // Step 3 — user policy rules.
  // -------------------------------------------------------------------

  PolicyAction? _matchUserRule(List<McpPolicyRule> rules, CommandContext ctx) {
    for (final rule in rules) {
      if (!rule.enabled) continue;
      if (!_scopeMatches(rule.scopeType, rule.scopeId, ctx)) continue;
      if (!_patternMatches(rule.matchType, rule.pattern, ctx.command)) continue;
      return _actionFromName(rule.action);
    }
    return null;
  }

  bool _scopeMatches(String scopeType, String? scopeId, CommandContext ctx) {
    switch (scopeType) {
      case 'global':
        return true;
      case 'host':
        return scopeId == ctx.hostId;
      case 'group':
        // A host outside every group cannot match a group-scoped rule, and a
        // rule with no group id is malformed — both fall through to the
        // matrix rather than matching on a guess. A host with several tags
        // matches when any one of them is the rule's group.
        return scopeId != null && ctx.hostGroupIds.contains(scopeId);
      default:
        return false;
    }
  }

  bool _patternMatches(String matchType, String pattern, String command) {
    switch (matchType) {
      case 'exact':
        return command.trim() == pattern;
      case 'prefix':
        return command.trimLeft().startsWith(pattern);
      case 'regex':
        try {
          return RegExp(pattern).hasMatch(command);
        } catch (_) {
          // A malformed regex must never crash policy evaluation, and must
          // never be treated as "matches everything" either — "no match"
          // falls through to the matrix, the strictest of the remaining
          // options.
          return false;
        }
      default:
        return false;
    }
  }

  PolicyAction _actionFromName(String action) => switch (action) {
    'allow' => PolicyAction.allow,
    'confirm' => PolicyAction.confirm,
    'deny' => PolicyAction.deny,
    // An unknown persisted value must never widen access.
    _ => PolicyAction.deny,
  };

  // -------------------------------------------------------------------
  // Steps 5 & 6 — category x mode matrix.
  // -------------------------------------------------------------------

  /// The (category × mode) part of the decision matrix.
  ///
  /// `unclassified` and the remaining risky categories (`serviceControl`,
  /// `package`, `identityPerm`, `networkFw`, `database`, `vcs`, `container`)
  /// share one deny/confirm/allow shape across readonly/guarded/autonomous —
  /// the plan's table collapses all of these into a single "yıkıcı
  /// kategoriler" (destructive categories) row. `readonlySafe` always allows.
  /// `opaqueExec` never reaches `allow` from this matrix (deny/deny/confirm).
  /// `secretRead` is deny/confirm/allow: output masking only catches the
  /// secret shapes it knows, so Full access does hand credentials to the
  /// agent. `destructiveFs` and `privilege` are deny/confirm/confirm:
  /// deleting files and running as root stay a human's call even in
  /// autonomous mode, but can be remembered ([canRemember]).
  /// `CommandClassifier.classifyFullAccess` makes sure neither hides behind a
  /// category that mode allows. `interactive` is handled in step 2 and
  /// never reaches this switch; the case exists only to keep it exhaustive.
  /// `fileTransfer` never comes out of the classifier either; it reaches this
  /// matrix only through [evaluateTransfer], on the destructive row.
  ///
  /// `auto` answers like `autonomous`, except that `secretRead` and
  /// `fileTransfer` ask: a score says nothing about either. What it allows
  /// here still has to pass [_autoDecision].
  PolicyAction _matrixAction(RiskCategory category, McpAccessMode mode) {
    switch (category) {
      case RiskCategory.readonlySafe:
        return PolicyAction.allow;
      case RiskCategory.opaqueExec:
        return switch (mode) {
          McpAccessMode.readonly => PolicyAction.deny,
          McpAccessMode.guarded => PolicyAction.deny,
          McpAccessMode.auto => PolicyAction.confirm,
          McpAccessMode.autonomous => PolicyAction.confirm,
        };
      case RiskCategory.destructiveFs:
      case RiskCategory.privilege:
        return switch (mode) {
          McpAccessMode.readonly => PolicyAction.deny,
          McpAccessMode.guarded => PolicyAction.confirm,
          McpAccessMode.auto => PolicyAction.confirm,
          McpAccessMode.autonomous => PolicyAction.confirm,
        };
      case RiskCategory.interactive:
        return PolicyAction.rejectInteractive;
      case RiskCategory.secretRead:
      case RiskCategory.fileTransfer:
        return switch (mode) {
          McpAccessMode.readonly => PolicyAction.deny,
          McpAccessMode.guarded => PolicyAction.confirm,
          McpAccessMode.auto => PolicyAction.confirm,
          McpAccessMode.autonomous => PolicyAction.allow,
        };
      case RiskCategory.unclassified:
      case RiskCategory.serviceControl:
      case RiskCategory.package:
      case RiskCategory.identityPerm:
      case RiskCategory.networkFw:
      case RiskCategory.database:
      case RiskCategory.vcs:
      case RiskCategory.container:
        return switch (mode) {
          McpAccessMode.readonly => PolicyAction.deny,
          McpAccessMode.guarded => PolicyAction.confirm,
          McpAccessMode.auto => PolicyAction.allow,
          McpAccessMode.autonomous => PolicyAction.allow,
        };
    }
  }

  // -------------------------------------------------------------------
  // Messages — populated on every refusal so the agent has something it
  // can read and act on, not just a bare rejection.
  // -------------------------------------------------------------------

  PolicyDecision _finish(PolicyDecision decision, CommandContext ctx) {
    if (decision.message != null) return decision;
    return PolicyDecision(
      action: decision.action,
      category: decision.category,
      message: _messageFor(decision, ctx),
      hint: decision.hint,
      fromRememberedApproval: decision.fromRememberedApproval,
      riskNote: decision.riskNote,
    );
  }

  String? _messageFor(PolicyDecision decision, CommandContext ctx) {
    final categoryLabel = decision.category.wireName;
    switch (decision.action) {
      case PolicyAction.allow:
        return null;
      case PolicyAction.rejectInteractive:
        // Populated directly where rejectInteractive is constructed, since
        // that message needs the classifier's batch-mode hint, not just the
        // category name.
        return null;
      case PolicyAction.deny:
        return 'This command was refused in ${ctx.mode.name} mode '
            '(category: $categoryLabel).';
      case PolicyAction.confirm:
        return 'This command needs user confirmation in ${ctx.mode.name} '
            'mode (category: $categoryLabel).';
    }
  }

  String _interactiveMessage(
    String command,
    CommandClassification classification,
  ) {
    final alt = classification.batchAlternative;
    final reason = classification.reason ?? 'needs an interactive terminal';
    if (alt != null) {
      return '`$command` $reason. Use a batch-mode alternative instead: '
          '`$alt`.';
    }
    return '`$command` $reason and cannot run over this channel.';
  }
}
