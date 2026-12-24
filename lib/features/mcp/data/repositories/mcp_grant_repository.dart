import 'package:drift/drift.dart' show Value;
import 'package:uuid/uuid.dart';

import '../../../../shared/database/app_database.dart';
import '../../../../shared/database/daos/mcp_dao.dart';
import '../../domain/models/mcp_enums.dart';

/// Database boundary for (client x host) access grants.
///
/// A grant is the stored answer to `request_host_access`: which
/// [McpAccessMode] a client may use on a host, until when, and whether it is
/// scoped to one MCP connection ("this session"). Expiry and cooldown are
/// always evaluated against a caller-supplied `now` rather than an internal
/// `DateTime.now()` call, so the time-dependent branches here can be
/// exercised deterministically in tests.
///
/// "This session" grants are kept in memory, not in the table. The table
/// holds one row per (client, host) while every agent window shares one
/// client, so there one window's answer, a refusal included, would replace
/// another window's grant. No connection outlives the process anyway.
class McpGrantRepository {
  final McpDao dao;

  final List<McpHostGrant> _sessionGrants = [];

  McpGrantRepository(this.dao);

  /// `mode` value of a cooldown-only placeholder row written by
  /// [denyWithCooldown] for a pair that was never granted. Not an
  /// [McpAccessMode]: such a row must never read as a grant.
  static const deniedMode = 'denied';

  /// The mode a client currently holds on a host, or null if it holds none
  /// usable right now.
  ///
  /// Null deliberately covers three distinct database states: no grant row
  /// at all, a grant whose [McpHostGrant.expiresAt] has passed, and a grant
  /// still inside its [McpHostGrant.cooldownUntil] window after a prior
  /// denial. Every caller only needs "may this client proceed on this host",
  /// so collapsing those three into one null keeps the policy engine from
  /// having to know about cooldowns and expiry as separate concepts.
  ///
  /// With [connectionScopeId], a "this session" grant made under another
  /// connection does not count: every agent window shares one client, and
  /// one window's session grant is not another's. The connection's own one
  /// wins over a lasting grant on the same host: it is the later answer.
  Future<McpAccessMode?> effectiveMode(
    String clientId,
    String hostId, {
    String? connectionScopeId,
    DateTime? now,
  }) async {
    final grants = await activeGrantsForClient(
      clientId,
      connectionScopeId: connectionScopeId,
      now: now,
    );
    for (final grant in grants) {
      if (grant.hostId == hostId) return McpAccessMode.fromName(grant.mode);
    }
    return null;
  }

  /// The grant a client currently holds on each host, filtered exactly as
  /// [effectiveMode] filters a single pair. Without [connectionScopeId], the
  /// furthest-reaching one any of its connections holds.
  Future<List<McpHostGrant>> activeGrantsForClient(
    String clientId, {
    String? connectionScopeId,
    DateTime? now,
  }) async {
    final at = now ?? DateTime.now().toUtc();
    final grants = await dao.getGrantsForClient(clientId);
    final byHost = {
      for (final g in grants)
        if (_isLive(g, at) && _inScope(g, connectionScopeId)) g.hostId: g,
    };
    for (final g in _sessionGrants) {
      if (g.clientId != clientId ||
          !_isLive(g, at) ||
          !_inScope(g, connectionScopeId)) {
        continue;
      }
      final held = byHost[g.hostId];
      if (connectionScopeId != null ||
          held == null ||
          McpAccessMode.fromName(g.mode).index >
              McpAccessMode.fromName(held.mode).index) {
        byHost[g.hostId] = g;
      }
    }
    return byHost.values.toList();
  }

  static bool _inScope(McpHostGrant grant, String? connectionScopeId) =>
      connectionScopeId == null ||
      grant.connectionScopeId == null ||
      grant.connectionScopeId == connectionScopeId;

  /// True while a prior denial for this pair is still cooling down.
  Future<bool> isInCooldown(
    String clientId,
    String hostId, {
    DateTime? now,
  }) async {
    final until = (await dao.findGrant(clientId, hostId))?.cooldownUntil;
    return until != null && until.isAfter(now ?? DateTime.now().toUtc());
  }

  static bool _isLive(McpHostGrant grant, DateTime at) =>
      grant.mode != deniedMode &&
      (grant.expiresAt == null || grant.expiresAt!.isAfter(at)) &&
      (grant.cooldownUntil == null || !grant.cooldownUntil!.isAfter(at));

  /// Grants or updates (client, host) access, for one connection only when
  /// [connectionScopeId] is given.
  ///
  /// Looks up any existing row for this pair first so a re-approval reuses
  /// its id instead of piling up duplicate grant rows for the same pair —
  /// the same intent as [McpDao.upsertGrant]'s own lookup, resolved here so
  /// the id is stable regardless of that method's write() field-presence
  /// semantics. A fresh grant also clears any prior [McpHostGrant.cooldownUntil]:
  /// granting access is a deliberate reversal of an earlier denial, and a
  /// stale cooldown should not silently keep shadowing it.
  Future<void> grant({
    required String clientId,
    required String hostId,
    required McpAccessMode mode,
    DateTime? expiresAt,
    String? connectionScopeId,
  }) async {
    if (connectionScopeId != null) {
      endSessionGrant(
        clientId: clientId,
        hostId: hostId,
        connectionScopeId: connectionScopeId,
      );
      _sessionGrants.add(
        McpHostGrant(
          id: const Uuid().v4(),
          clientId: clientId,
          hostId: hostId,
          mode: mode.name,
          grantedAt: DateTime.now().toUtc(),
          expiresAt: expiresAt,
          connectionScopeId: connectionScopeId,
        ),
      );
      return;
    }
    final existing = await dao.findGrant(clientId, hostId);
    await dao.upsertGrant(
      McpHostGrantsCompanion.insert(
        id: existing?.id ?? const Uuid().v4(),
        clientId: clientId,
        hostId: hostId,
        mode: mode.name,
        grantedAt: DateTime.now().toUtc(),
        expiresAt: Value(expiresAt),
        connectionScopeId: const Value(null),
        cooldownUntil: const Value(null),
      ),
    );
  }

  /// Drops the "this session" grant one connection holds on [hostId].
  void endSessionGrant({
    required String clientId,
    required String hostId,
    required String connectionScopeId,
  }) => _sessionGrants.removeWhere(
    (g) =>
        g.clientId == clientId &&
        g.hostId == hostId &&
        g.connectionScopeId == connectionScopeId,
  );

  /// Marks (client, host) as refused until [cooldown] has passed.
  ///
  /// This cooldown is the one mechanism standing between a looping agent and
  /// a user buried in approval windows: every `request_host_access` call for
  /// this exact pair inside the window is refused silently — no dialog shown
  /// at all — until it lapses.
  Future<void> denyWithCooldown({
    required String clientId,
    required String hostId,
    Duration cooldown = const Duration(minutes: 10),
  }) async {
    final until = DateTime.now().toUtc().add(cooldown);
    final existing = await dao.findGrant(clientId, hostId);
    if (existing == null) {
      // No grant has ever existed for this pair: create a cooldown-only
      // placeholder row so the next request still sees the cooldown. It is
      // marked [deniedMode] so it never reads as a grant once the cooldown
      // lapses: a refusal must not turn into access.
      await dao.upsertGrant(
        McpHostGrantsCompanion.insert(
          id: const Uuid().v4(),
          clientId: clientId,
          hostId: hostId,
          mode: deniedMode,
          grantedAt: DateTime.now().toUtc(),
          cooldownUntil: Value(until),
        ),
      );
    } else {
      await dao.setGrantCooldown(clientId, hostId, until);
    }
  }

  /// Revokes (client, host) access, in every connection.
  Future<void> revoke({
    required String clientId,
    required String hostId,
  }) async {
    _sessionGrants.removeWhere(
      (g) => g.clientId == clientId && g.hostId == hostId,
    );
    final existing = await dao.findGrant(clientId, hostId);
    if (existing != null) {
      await dao.deleteGrant(existing.id);
    }
  }

  /// Revokes every grant a client holds, e.g. when the client itself is
  /// deleted.
  Future<void> revokeAllForClient(String clientId) {
    _sessionGrants.removeWhere((g) => g.clientId == clientId);
    return dao.deleteGrantsForClient(clientId);
  }

  /// Drops every "this session" grant scoped to a dropped MCP connection.
  void revokeByConnectionScope(String connectionScopeId) => _sessionGrants
      .removeWhere((g) => g.connectionScopeId == connectionScopeId);

  /// Drops every "this session" grant, whichever connection it belonged to.
  /// Used when the server starts: no connection from before it is still open.
  /// The table is swept too, for rows an older version stored there.
  Future<void> revokeSessionScoped() {
    _sessionGrants.clear();
    return dao.deleteSessionGrants();
  }

  /// The panic button: drops every grant for every client on every host.
  /// Deliberately unconditional — no dialog, no partial revoke.
  Future<void> revokeEverything() {
    _sessionGrants.clear();
    return dao.deleteAllGrants();
  }
}
