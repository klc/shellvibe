import 'package:dartssh2/dartssh2.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import '../../../../core/network/ssh_session_manager.dart';
import '../../../../core/network/tunnel_engine.dart';
import '../../../../shared/providers/database_providers.dart';
import '../../../workspaces/presentation/providers/workspace_provider.dart';
import '../../../hosts/domain/models/host_model.dart';
import '../../../hosts/domain/services/ssh_connect_planner.dart';
import '../../../hosts/presentation/notifiers/hosts_notifier.dart';
import '../../../terminal/domain/models/terminal_tab_session.dart';
import '../../../terminal/presentation/notifiers/terminal_tabs_notifier.dart';
import '../../../vault/domain/models/identity_model.dart';
import '../../../vault/presentation/notifiers/identities_notifier.dart';
import '../../data/repositories/tunnel_repository.dart';
import '../../domain/models/tunnel_rule_model.dart';
import '../../domain/services/tunnel_ssh_pool.dart';

part 'tunnels_providers.g.dart';

/// Provider for [TunnelRepository]
@riverpod
TunnelRepository tunnelRepository(Ref ref) {
  final dao = ref.watch(tunnelsDaoProvider);
  return TunnelRepository(dao);
}

/// Provider for [TunnelEngine]
@Riverpod(keepAlive: true)
TunnelEngine tunnelEngine(Ref ref) {
  final engine = TunnelEngine();
  ref.onDispose(() {
    engine.dispose();
  });
  return engine;
}

/// Provider for [TunnelSshPool].
///
/// `keepAlive` for the same reason [tunnelEngineProvider] is: the connections
/// it holds outlive whatever screen started them, and an auto-disposing pool
/// would drop a live forward's transport the moment the Tunnels screen was
/// popped.
@Riverpod(keepAlive: true)
TunnelSshPool tunnelSshPool(Ref ref) {
  final pool = TunnelSshPool(
    planner: SshConnectPlanner(ref.read(hostsRepositoryProvider)),
    createSessionManager: () =>
        SSHSessionManager(knownHostsDao: ref.read(knownHostsDaoProvider)),
    readIdentity: (identityId) =>
        ref.read(vaultRepositoryProvider).getIdentityById(identityId),
  );
  ref.onDispose(pool.dispose);
  return pool;
}

/// Stream provider for active tunnels from [TunnelEngine]
@riverpod
Stream<List<ActiveTunnel>> activeTunnelsStream(Ref ref) {
  final engine = ref.watch(tunnelEngineProvider);
  return engine.watchActiveTunnels();
}

/// State for TunnelsScreen
class TunnelsState {
  final List<TunnelRuleModel> rules;
  final bool isLoading;

  const TunnelsState({this.rules = const [], this.isLoading = false});

  TunnelsState copyWith({List<TunnelRuleModel>? rules, bool? isLoading}) {
    return TunnelsState(
      rules: rules ?? this.rules,
      isLoading: isLoading ?? this.isLoading,
    );
  }
}

@riverpod
class TunnelsNotifier extends _$TunnelsNotifier {
  @override
  TunnelsState build() {
    ref.watch(activeWorkspaceIdProvider);
    // Initial fetch of rules. The notifier instance survives rebuilds (the
    // active workspace resolves from 'default' to the saved id at startup),
    // so this must run again on every build — a one-way "disposed" flag set
    // from onDispose fired on that rebuild too and left the screen loading.
    Future.microtask(() => loadRules());
    return const TunnelsState(isLoading: true);
  }

  Future<void> loadRules([String? hostId]) async {
    // Captured so a load started by an earlier build cannot overwrite the
    // state of a newer one: the captured ref unmounts on rebuild, while the
    // `ref` getter always returns the current build's.
    final ref = this.ref;
    if (!ref.mounted) return;
    state = state.copyWith(isLoading: true);
    try {
      final repository = ref.read(tunnelRepositoryProvider);
      final rules = hostId != null
          ? await repository.getRulesForHost(hostId)
          : await repository.getRulesByWorkspace(
              ref.read(activeWorkspaceIdProvider),
            );
      if (!ref.mounted) return;
      state = state.copyWith(rules: rules, isLoading: false);
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(isLoading: false);
    }
  }

  /// Throws on failure so the calling screen can toast it instead of
  /// silently closing as if the rule was saved.
  Future<void> addRule(TunnelRuleModel rule) async {
    if (!ref.mounted) return;
    final repository = ref.read(tunnelRepositoryProvider);
    await repository.addRule(rule);
    await loadRules();
  }

  Future<void> updateRule(TunnelRuleModel rule) async {
    if (!ref.mounted) return;
    final repository = ref.read(tunnelRepositoryProvider);
    final engine = ref.read(tunnelEngineProvider);
    final pool = ref.read(tunnelSshPoolProvider);
    final old = state.rules.where((r) => r.id == rule.id).firstOrNull;
    await repository.updateRule(rule);
    // A forward keeps running the way it was started. Left up, its card would
    // show the new port while the old one is the one open.
    if (old == null || !old.forwardsLike(rule)) {
      await engine.stopTunnel(rule.id);
      await pool.release(rule.id);
    }
    await loadRules();
  }

  Future<void> deleteRule(String id) async {
    if (!ref.mounted) return;
    try {
      // Read up front: leaving the screen meanwhile disposes this notifier.
      final repository = ref.read(tunnelRepositoryProvider);
      final pool = ref.read(tunnelSshPoolProvider);
      await ref.read(tunnelEngineProvider).stopTunnel(id);
      await pool.release(id);
      await repository.deleteRule(id);
      await loadRules();
    } catch (_) {
      // Swallowed on purpose: the screen re-reads the rules on its next load.
    }
  }

  /// Starts [rule], opening the SSH connection it rides on if nothing else
  /// has one already.
  ///
  /// A forward needs an authenticated client and nothing more, so this no
  /// longer demands that the user first open (and keep open) a terminal
  /// session. In order of preference it uses:
  ///
  /// 1. a connected terminal tab **for this rule's host** — reusing a session
  ///    the user already has costs nothing, and matching on the host is a fix
  ///    in itself: the screen used to hand over whatever tab happened to be
  ///    active, so a rule for host A could quietly tunnel through host B;
  /// 2. a background connection this pool already holds for that host;
  /// 3. a new background connection, dialed here.
  ///
  /// [resolveIdentity] is how a caller with a `BuildContext` offers to ask for
  /// credentials a host has none stored for (`None — Prompt on Connect`).
  /// Without it, such a host simply fails rather than connecting anonymously.
  /// Throws on failure so the caller can report it; [state] carries the same
  /// message for anything watching.
  Future<void> startRule(
    TunnelRuleModel rule, {
    Future<({bool ok, IdentityModel? identity})> Function(HostModel host)?
    resolveIdentity,
    HostKeyPromptCallback? onHostKeyPrompt,
  }) async {
    if (!ref.mounted) return;
    // A port made up here would forward somewhere the user never chose.
    final remotePort = rule.remotePort;
    if (rule.type != 'dynamic' && remotePort == null) {
      throw StateError('This forward has no remote port set.');
    }
    final engine = ref.read(tunnelEngineProvider);
    final pool = ref.read(tunnelSshPoolProvider);
    final stops = engine.stopCount(rule.id);

    final SSHClient sshClient;
    final reusable = _liveTerminalClientFor(rule.hostId);
    if (reusable != null) {
      sshClient = reusable;
    } else {
      final host = await ref
          .read(hostsRepositoryProvider)
          .getHostById(rule.hostId);
      if (host == null) {
        throw StateError('The host this forward belongs to no longer exists.');
      }

      IdentityModel? identity;
      if (host.identityId != null) {
        identity = await ref
            .read(vaultRepositoryProvider)
            .getIdentityById(host.identityId!);
      } else if (resolveIdentity != null) {
        final resolved = await resolveIdentity(host);
        // Cancelled: the user called the connection off, which is not a
        // failure to report.
        if (!resolved.ok) return;
        identity = resolved.identity;
      }

      sshClient = await pool.acquire(
        ruleId: rule.id,
        host: host,
        identity: identity,
        onHostKeyPrompt: onHostKeyPrompt,
      );
    }

    // Stopped, edited or deleted while connecting: opening the port now would
    // leave one no rule on screen accounts for.
    if (engine.stopCount(rule.id) != stops) {
      await pool.release(rule.id);
      return;
    }

    try {
      if (rule.type == 'local') {
        await engine.startLocalForward(
          ruleId: rule.id,
          hostId: rule.hostId,
          sshClient: sshClient,
          localPort: rule.localPort,
          remoteHost: rule.remoteHost ?? '127.0.0.1',
          remotePort: remotePort!,
        );
      } else if (rule.type == 'remote') {
        await engine.startRemoteForward(
          ruleId: rule.id,
          hostId: rule.hostId,
          sshClient: sshClient,
          remotePort: remotePort!,
          // The rule's "remote host" column is the bind address on this side
          // for a remote forward.
          localHost: rule.remoteHost ?? '127.0.0.1',
          localPort: rule.localPort,
        );
      } else if (rule.type == 'dynamic') {
        await engine.startDynamicForward(
          ruleId: rule.id,
          hostId: rule.hostId,
          sshClient: sshClient,
          localPort: rule.localPort,
        );
      }
    } catch (_) {
      // The forward never came up, so nothing is riding on the connection any
      // more — hand the claim back so a pool-owned session does not stay open
      // for a rule that failed.
      await pool.release(rule.id);
      rethrow;
    }
  }

  /// Starts [hostId]'s forwards marked "Auto-start with SSH Connection" that
  /// are not already up. Called when a terminal session to that host comes
  /// up, so each one rides on that session's client.
  ///
  /// Best effort: a rule that cannot start (its port already taken) must not
  /// keep the others from starting, and the engine reports it as failed.
  Future<void> autoStartRulesForHost(String hostId) async {
    final repository = ref.read(tunnelRepositoryProvider);
    final rules = await repository.getAutoStartRules();
    for (final rule in rules.where((rule) => rule.hostId == hostId)) {
      // Read again: the ones before it took time to start, and the rule can
      // have been edited or deleted since.
      if (!(await repository.getAutoStartRules()).contains(rule)) continue;
      if (!ref.mounted) return;
      if (ref.read(tunnelEngineProvider).isTunnelActive(rule.id)) continue;
      try {
        await startRule(rule);
      } catch (_) {}
    }
  }

  Future<void> stopRule(String id) async {
    final engine = ref.read(tunnelEngineProvider);
    await engine.stopTunnel(id);
    await ref.read(tunnelSshPoolProvider).release(id);
  }

  /// A connected terminal tab's client for [hostId], or null when no tab is
  /// currently on that host.
  SSHClient? _liveTerminalClientFor(String hostId) {
    for (final tab in ref.read(terminalTabsProvider).tabs) {
      if (tab.sessionType != TerminalSessionType.ssh) continue;
      if (tab.host?.id != hostId) continue;
      // `isClosed` stays false after a failed keep-alive ping; the manager's
      // `isConnected` is what flips on a dropped link.
      final manager = tab.sshSessionManager;
      final client = manager?.client;
      if (manager?.isConnected == true && client != null && !client.isClosed) {
        return client;
      }
    }
    return null;
  }
}
