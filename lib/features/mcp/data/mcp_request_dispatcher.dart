import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

import '../../../core/mcp/mcp_protocol.dart';
import '../../../core/mcp/mcp_tool_catalog.dart';
import '../../../shared/providers/database_providers.dart';
import '../domain/models/mcp_models.dart';
import 'mcp_providers.dart';
import 'repositories/mcp_repository_providers.dart';
import 'tools/mcp_tool_handler.dart';
import 'tools/mcp_tool_registry.dart';

part 'mcp_request_dispatcher.g.dart';

/// Turns a JSON-RPC request into an MCP response by routing it to the tool
/// registry.
///
/// This is the piece that makes the transport and the tools one system: the
/// transport knows how to authenticate and frame, the registry knows how to
/// run a tool, and nothing else knows both. [McpServerController] takes this
/// as its `onRequest` callback.
///
/// **Why tool failures come back as successful JSON-RPC responses.** MCP
/// distinguishes a *protocol* error (the client sent something the server
/// cannot process — a bad method, malformed params) from a *tool* error (the
/// tool ran and refused, or failed). Only the first is a JSON-RPC error
/// frame. A refusal like `POLICY_DENIED` is a normal `tools/call` result with
/// `isError: true`, because the agent is supposed to read it, understand why,
/// and adapt — a JSON-RPC error frame would look to most clients like the
/// server broke rather than like an answer.
class McpRequestDispatcher {
  final McpToolRegistry registry;

  /// Resolves the display name and workspace of an authenticated client.
  ///
  /// Taken as a callback rather than a repository so this class stays
  /// testable without a database, and so the lookup can be cached later
  /// without touching dispatch.
  final Future<({String name, String workspaceId})?> Function(String clientId)
  lookupClient;

  /// Called with the scope of a connection that has ended, so what it scoped
  /// to "this session" can be dropped.
  final void Function(String connectionScopeId)? onScopeEnded;

  /// Identifies each agent's current MCP connection, so approvals, grants
  /// and shell sessions scoped to "this session" end with it and stay out of
  /// every other agent's reach.
  ///
  /// Keyed by client and bridge process (see [_key]): every agent window
  /// presents the same client token, so the bridge's connection id is what
  /// tells two of them apart, and one of them reconnecting must not end the
  /// other's. A client that reconnects re-runs `initialize`, which is where
  /// its fresh scope is minted.
  final Map<String, String> _connectionScopes = {};

  /// `initialize.clientInfo.name` per connection, shown in approval windows
  /// so the user can tell which agent is asking.
  final Map<String, String> _agentNames = {};

  /// Every `tools/call` being handled, with the connection it came through.
  final Set<({String key, Object id, McpCancellation cancellation})> _calls =
      {};

  McpRequestDispatcher({
    required this.registry,
    required this.lookupClient,
    this.onScopeEnded,
  });

  /// The scope of [clientId]'s current connection through [connectionId].
  String connectionScopeFor(String clientId, [String? connectionId]) =>
      _connectionScopes.putIfAbsent(
        _key(clientId, connectionId),
        const Uuid().v4,
      );

  /// A client without a connection id (an older bridge) keeps the old
  /// behaviour: all of its connections share one scope.
  static String _key(String clientId, String? connectionId) =>
      connectionId == null ? clientId : '$clientId/$connectionId';

  /// Ends every client's current connection scope. Called when the server
  /// stops: no connection survives that, so nothing scoped to "this session"
  /// may answer for whatever connects after a restart.
  void endAllScopes() {
    cancelCalls();
    final ended = _connectionScopes.values.toList();
    _connectionScopes.clear();
    _agentNames.clear();
    for (final scope in ended) {
      onScopeEnded?.call(scope);
    }
  }

  /// Gives up every call being handled: none of them starts anything more.
  void cancelCalls() => _cancelCalls((_, _) => true);

  void _cancelCalls(bool Function(String key, Object id) matches) {
    for (final call in _calls) {
      if (matches(call.key, call.id)) call.cancellation.cancel();
    }
  }

  /// Ends the connection [key]: its calls, its name and its scope.
  void _endConnection(String key) {
    _cancelCalls((callKey, _) => callKey == key);
    _agentNames.remove(key);
    final ended = _connectionScopes.remove(key);
    if (ended != null) onScopeEnded?.call(ended);
  }

  /// A cancelled call, or a bridge saying it is about to exit.
  ///
  /// Ignored from a client without a connection id: its request ids are
  /// indistinguishable from another window's, so this could end a call that
  /// is not its own.
  void handleNotification(
    String clientId,
    JsonRpcNotification notification,
    String? connectionId,
  ) {
    if (connectionId == null) return;
    final key = _key(clientId, connectionId);
    switch (notification.method) {
      case McpMethod.cancelled:
        final id = notification.params['requestId'];
        _cancelCalls((callKey, callId) => callKey == key && callId == id);
      case McpMethod.disconnected:
        _endConnection(key);
    }
  }

  Future<Object?> handle(
    String clientId,
    JsonRpcRequest request, [
    String? connectionId,
  ]) async {
    final key = _key(clientId, connectionId);
    switch (request.method) {
      case McpMethod.ping:
        return const <String, Object?>{};

      case McpMethod.initialize:
        // A new handshake means a new connection, so anything the previous
        // one scoped to "this session" must not carry over to it.
        _endConnection(key);
        _connectionScopes[key] = const Uuid().v4();
        final agentName = _agentName(request.params['clientInfo']);
        if (agentName != null) _agentNames[key] = agentName;
        return McpInitializeResult(
          serverInfo: kMcpServerInfo,
          instructions: kMcpServerInstructions,
        ).toJson();

      case McpMethod.toolsList:
        return {
          'tools': registry.definitions().map((d) => d.toJson()).toList(),
        };

      case McpMethod.toolsCall:
        final call = (
          key: key,
          id: request.id,
          cancellation: McpCancellation(),
        );
        _calls.add(call);
        try {
          return (await _callTool(
            clientId,
            connectionId,
            request,
            call.cancellation,
          )).toJson();
        } finally {
          _calls.remove(call);
        }

      default:
        throw McpDispatchException(
          JsonRpcError.methodNotFound,
          'Unknown method "${request.method}".',
        );
    }
  }

  Future<McpToolResult> _callTool(
    String clientId,
    String? connectionId,
    JsonRpcRequest request,
    McpCancellation cancellation,
  ) async {
    final name = request.params['name'];
    if (name is! String || name.isEmpty) {
      throw McpDispatchException(
        JsonRpcError.invalidParams,
        'tools/call requires a "name" string naming the tool to run.',
      );
    }

    final rawArgs = request.params['arguments'];
    if (rawArgs != null && rawArgs is! Map) {
      throw McpDispatchException(
        JsonRpcError.invalidParams,
        'tools/call "arguments" must be an object.',
      );
    }
    // Argument names are camelCase in every schema; a model that writes
    // `session_id` anyway means the same thing, so snake_case keys are read
    // as their camelCase twins — here, once, for every tool.
    final args = <String, Object?>{
      if (rawArgs != null)
        for (final entry in (rawArgs as Map).entries)
          _camel('${entry.key}'): entry.value,
    };

    // Before the wait below: a connection that ends meanwhile must not get a
    // new scope through a call it left behind.
    final connectionScopeId = connectionScopeFor(clientId, connectionId);
    final client = await lookupClient(clientId);
    if (client == null) {
      // The token authenticated a moment ago, so this means the client was
      // revoked mid-conversation. Say so plainly instead of failing as a
      // generic internal error, so the agent stops retrying.
      return McpToolResult.error(
        'This client has been revoked. It stays shut out until the user '
        'turns AI access off and on again in ShellVibe under AI Access.',
      );
    }

    final ctx = McpToolContext(
      clientId: clientId,
      clientName: _agentNames[_key(clientId, connectionId)] ?? client.name,
      workspaceId: client.workspaceId,
      connectionScopeId: connectionScopeId,
      cancellation: cancellation,
    );

    try {
      return McpToolResult.json(await registry.call(ctx, name, args));
    } on McpToolException catch (e) {
      // A refusal is an answer, not a transport failure — see the class
      // docstring. The wire code travels in the payload so the agent can
      // branch on it rather than parse prose.
      return McpToolResult(
        content: [
          {'type': 'text', 'text': _encodeToolError(e)},
        ],
        isError: true,
      );
    } on McpDispatchException {
      // Genuinely a protocol-level problem; it belongs in a JSON-RPC error
      // frame, not in a tool result.
      rethrow;
    } on Object catch (e) {
      // Everything the tool layer did not model as an [McpToolException]
      // still has to reach the agent as something it can act on. Letting it
      // escape produces a bare `-32603 Internal error`, from which a
      // credential that cannot be decrypted, an unreachable server and an
      // outright bug all look identical — and none of them tell the agent
      // whether to retry, pick another host, or ask the user to fix
      // something.
      //
      // Only the error's type goes back, never its text: connection errors
      // carry `user@hostname:port`, and the agent is only ever meant to see
      // an opaque hostId.
      return McpToolResult.error('$name failed: ${e.runtimeType}');
    }
  }

  /// The agent's self-reported name, made safe to show: printable, trimmed,
  /// at most 64 characters. It is the agent's own claim, not a verified
  /// identity.
  static String? _agentName(Object? clientInfo) {
    if (clientInfo is! Map) return null;
    final raw = clientInfo['name'];
    if (raw is! String) return null;
    final name = raw.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').trim();
    if (name.isEmpty) return null;
    return name.length > 64 ? name.substring(0, 64) : name;
  }

  static String _camel(String key) => key.replaceAllMapped(
    RegExp(r'_([a-z])'),
    (m) => m.group(1)!.toUpperCase(),
  );

  String _encodeToolError(McpToolException e) {
    final payload = e.toJson();
    return payload.entries
        .map((entry) => '${entry.key}: ${entry.value}')
        .join('\n');
  }
}

/// A protocol-level failure that must be returned as a JSON-RPC error frame
/// rather than as a tool result — an unknown method, or malformed params.
class McpDispatchException extends JsonRpcErrorException {
  const McpDispatchException(super.code, super.message);

  @override
  String toString() => 'McpDispatchException($code): $message';
}

/// Provider for [McpRequestDispatcher].
///
/// `keepAlive` because the server holds it for its whole lifetime; an
/// auto-disposing dispatcher would mint a new connection scope the first time
/// no widget happened to be watching it.
@Riverpod(keepAlive: true)
McpRequestDispatcher mcpRequestDispatcher(Ref ref) {
  final registry = ref.watch(mcpToolRegistryProvider);
  final dao = ref.watch(mcpDaoProvider);
  final approvals = ref.watch(mcpApprovalRepositoryProvider);
  final grants = ref.watch(mcpGrantRepositoryProvider);
  final pool = ref.watch(mcpSessionPoolProvider);

  return McpRequestDispatcher(
    registry: registry,
    lookupClient: (clientId) async {
      final row = await dao.getClientById(clientId);
      if (row == null) return null;
      return (name: row.name, workspaceId: row.workspaceId);
    },
    onScopeEnded: (scope) {
      unawaited(pool.closeForScope(scope));
      unawaited(approvals.revokeByConnectionScope(scope));
      grants.revokeByConnectionScope(scope);
    },
  );
}
