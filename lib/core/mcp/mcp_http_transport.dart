import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'mcp_protocol.dart';

/// Handles one already-authenticated JSON-RPC request and returns the value
/// that becomes the `result` field of the JSON-RPC response.
///
/// [connectionId] is the bridge process the request came through (see
/// [McpHttpTransport.connectionHeader]), or null from a client that does not
/// send one.
///
/// Any exception thrown here is caught by [McpHttpTransport] itself (see its
/// class docstring) and reported to the caller as a generic `-32603`
/// internal error — this callback never needs its own top-level try/catch to
/// keep the server alive.
typedef McpTransportRequestHandler =
    Future<Object?> Function(
      String clientId,
      JsonRpcRequest request,
      String? connectionId,
    );

/// Handles one already-authenticated notification. Nothing is sent back.
typedef McpTransportNotificationHandler =
    void Function(
      String clientId,
      JsonRpcNotification notification,
      String? connectionId,
    );

/// Verifies a bearer token and returns the id of the client it belongs to,
/// or `null` if the token is missing, malformed, revoked, or expired.
typedef McpTransportAuthenticator =
    Future<String?> Function(String bearerToken);

/// Raised by [McpHttpTransport.start] when no free loopback port could be
/// found within [McpHttpTransport.maxPortAttempts] tries.
class McpHttpTransportStartException implements Exception {
  final String message;
  const McpHttpTransportStartException(this.message);

  @override
  String toString() => 'McpHttpTransportStartException: $message';
}

/// The localhost HTTP transport for the MCP server: `POST /mcp` for
/// JSON-RPC requests/notifications. There is no server→client stream (no
/// `GET /mcp` SSE endpoint): v0 never sends server-initiated messages, so
/// `GET` is answered `405` like every other method.
///
/// This is the `dart:io` `HttpServer` sibling of
/// `core/network/device_link/device_link_server.dart` — same house pattern
/// (bind, `listen`, per-request try/catch so one bad request can never take
/// the listener down) — but deliberately does **not** reuse that file's
/// shape verbatim: Device Link is a TLS **WebSocket** server that binds
/// `InternetAddress.anyIPv4` by design (a phone on the LAN has to reach it).
/// MCP is the opposite: a plaintext HTTP server that must be reachable from
/// nowhere but this machine, because the only thing standing between an
/// agent process and a user's SSH credentials is "you have to already be
/// running as this OS user to hold the bearer token" — see
/// `mcp_endpoint_file.dart`. Loopback-only binding is what makes that true.
///
/// **Loopback-only, no exceptions.** [start] binds exclusively to
/// [InternetAddress.loopbackIPv4] (`127.0.0.1`). There is no constructor
/// parameter, no setting, and no code path anywhere in this class that can
/// bind `InternetAddress.anyIPv4` (`0.0.0.0`) or any other interface — the
/// bind address is not configurable at all, on purpose. Binding to any
/// non-loopback interface would put a bearer-token-gated shell/SSH gateway
/// on the LAN (or the open internet, on a misconfigured host), which no
/// setting should ever be able to do by accident.
///
/// **Origin validation is mandatory, not optional.** Every request's
/// `Origin` header (see [_originAllowed]) is checked before anything else
/// runs, including authentication. This defends against DNS rebinding: a
/// malicious web page cannot itself connect to `127.0.0.1`, but it CAN get
/// the *victim's browser* to do so, by first resolving a DNS name it
/// controls to a public IP (passing the browser's same-origin checks at
/// fetch time) and then re-pointing that same name to `127.0.0.1` for the
/// actual TCP connection. The browser still attaches the page's real
/// `Origin` header to the request, though — a header the bridge/CLI clients
/// this server is meant to talk to never send a *browser* origin for in the
/// first place. Rejecting any `Origin` that is not our own reserved marker
/// closes that hole without needing CORS or TLS on a loopback socket.
final class McpHttpTransport {
  /// Handles authenticated requests. See [McpTransportRequestHandler].
  final McpTransportRequestHandler onRequest;

  /// Handles authenticated notifications; without it they are only
  /// acknowledged.
  final McpTransportNotificationHandler? onNotification;

  /// Verifies bearer tokens. See [McpTransportAuthenticator].
  final McpTransportAuthenticator authenticate;

  /// First port [start] tries. Never hard-coded elsewhere — every caller
  /// that needs "the" MCP port must read it back from [port] after [start]
  /// returns, never assume this value is the one actually bound.
  final int startPort;

  /// Requests allowed per client id per rolling minute before `429`.
  final int maxRequestsPerMinute;

  /// Upper bound on how many ports [start] will try (`startPort`,
  /// `startPort + 1`, ...) before giving up. Twenty is generous headroom for
  /// "something else is squatting on 7433" while still failing fast instead
  /// of scanning thousands of ports on a broken machine.
  static const int maxPortAttempts = 20;

  /// Largest request body read; a bigger one is answered `413`.
  static const int maxBodyBytes = 1024 * 1024;

  /// Length of the fixed rate-limit window. A fixed window (reset the count
  /// to zero every 60s) was chosen over a sliding one because a client
  /// bursting right at the window boundary is a tolerable failure mode for a
  /// *local* agent tool-calling loop — it is not defending against a remote
  /// attacker who would pick that boundary on purpose, only against a buggy
  /// or looping agent, and a fixed window is one field per client instead of
  /// a timestamp deque.
  static const Duration _rateLimitWindow = Duration(minutes: 1);

  /// The only origin value this transport accepts from a real, non-browser
  /// client. Deliberately not a URL (`http://...`) — a genuine browser
  /// origin is exactly what a DNS-rebinding page WOULD send, so accepting
  /// any browser-shaped origin here would defeat the point. Clients speaking
  /// to this server (the `shellvibe-mcp` stdio bridge, tests, ...) set this
  /// literal string themselves.
  static const String _allowedOrigin = 'shellvibe-bridge';

  /// Header carrying the id the `shellvibe-mcp` bridge picks once per
  /// process. Every agent presents the same bearer token, so this is the
  /// only thing that tells two agent windows apart.
  static const String connectionHeader = 'x-shellvibe-connection';

  /// Implementation-defined JSON-RPC error codes in the `-32000`..`-32099`
  /// "server error" range the spec reserves for transport-specific use.
  /// These three failures are detected by this transport itself, before a
  /// request ever reaches [onRequest] — they describe the HTTP/auth layer,
  /// not an MCP method outcome, so they do not belong to the standard
  /// `JsonRpcError` codes.
  static const int _originForbiddenCode = -32000;
  static const int _unauthorizedCode = -32001;
  static const int _rateLimitedCode = -32002;

  HttpServer? _httpServer;
  final Map<String, _RateWindow> _rateWindows = {};

  McpHttpTransport({
    required this.onRequest,
    required this.authenticate,
    this.onNotification,
    this.startPort = 7433,
    this.maxRequestsPerMinute = 120,
  });

  bool get isRunning => _httpServer != null;

  /// The bound port, or `null` before [start] / after [stop].
  int? get port => _httpServer?.port;

  /// Binds the server to the first free loopback port at or after
  /// [startPort] and starts accepting connections. Returns the bound port.
  ///
  /// Calling [start] while already running is a no-op that returns the
  /// existing [port] — callers do not need to check [isRunning] themselves.
  Future<int> start() async {
    final runningServer = _httpServer;
    if (runningServer != null) return runningServer.port;

    HttpServer? bound;
    for (var attempt = 0; attempt < maxPortAttempts; attempt++) {
      final candidate = startPort + attempt;
      try {
        bound = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          candidate,
          shared: false,
        );
        break;
      } on SocketException {
        // Port taken (by us in a previous run that hasn't released it yet,
        // or by something unrelated) — try the next one.
        continue;
      }
    }

    if (bound == null) {
      throw McpHttpTransportStartException(
        'Could not bind the MCP HTTP server to a free loopback port in the '
        'range $startPort-${startPort + maxPortAttempts - 1}',
      );
    }

    _httpServer = bound;
    bound.listen(
      _handleRequest,
      onError: (Object error, StackTrace stackTrace) {
        stderr.writeln('McpHttpTransport: listener error: $error\n$stackTrace');
      },
    );
    return bound.port;
  }

  /// Stops accepting connections and releases the port. Safe to call when
  /// not running.
  Future<void> stop() async {
    final server = _httpServer;
    if (server == null) return;
    _httpServer = null;
    _rateWindows.clear();

    // `force: true` drops any request still mid-flight rather than waiting
    // for it to finish — the caller of `stop` (the vault-lock path, in
    // particular) needs "no more MCP activity" to be true the moment this
    // future completes, not "eventually, once whatever was running wraps up".
    await server.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (!_originAllowed(request)) {
        await _respondError(
          request,
          HttpStatus.forbidden,
          const JsonRpcError(
            code: _originForbiddenCode,
            message: 'Origin header is not permitted to reach the MCP server',
          ),
        );
        return;
      }

      if (request.uri.path != '/mcp') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }

      if (request.method != 'POST') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }
      await _handlePost(request);
    } on Object catch (error, stackTrace) {
      // This is the backstop for the whole request lifecycle: nothing above
      // — origin/auth checks, body parsing, [onRequest] itself — may ever
      // let an exception escape and kill the server's `listen` loop.
      stderr.writeln(
        'McpHttpTransport: unhandled error on ${request.method} '
        '${request.uri.path}: $error\n$stackTrace',
      );
      try {
        await _respondError(
          request,
          HttpStatus.internalServerError,
          const JsonRpcError(
            code: JsonRpcError.internalError,
            message: 'Internal error handling request',
          ),
        );
      } on Object {
        // The response may already be closed/broken; there is nothing left
        // to do but drop it.
      }
    }
  }

  /// Blocks DNS rebinding — see the class docstring. `null`/empty is
  /// deliberately accepted: non-browser HTTP clients (the stdio bridge,
  /// `curl`, tests) routinely send no `Origin` header at all, and that is
  /// exactly the traffic this server exists to serve. What must never pass
  /// is a header present with any value other than our own marker, because
  /// that is what a browser-driven request — legitimate or rebound — looks
  /// like.
  bool _originAllowed(HttpRequest request) {
    final origin = request.headers.value('origin');
    if (origin == null || origin.isEmpty) return true;
    return origin == _allowedOrigin;
  }

  String? _bearerToken(HttpRequest request) {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header == null) return null;
    const prefix = 'Bearer ';
    if (!header.startsWith(prefix)) return null;
    final token = header.substring(prefix.length).trim();
    return token.isEmpty ? null : token;
  }

  /// Authenticates and rate-limits [request], writing the appropriate `401`
  /// or `429` (plus a JSON-RPC error body naming the problem) and returning
  /// `null` if either check fails.
  Future<String?> _authenticateAndRateLimit(HttpRequest request) async {
    final token = _bearerToken(request);
    if (token == null) {
      await _respondError(
        request,
        HttpStatus.unauthorized,
        const JsonRpcError(
          code: _unauthorizedCode,
          message:
              'Missing or malformed "Authorization: Bearer <token>" header',
        ),
      );
      return null;
    }

    final clientId = await authenticate(token);
    if (clientId == null) {
      await _respondError(
        request,
        HttpStatus.unauthorized,
        const JsonRpcError(
          code: _unauthorizedCode,
          message: 'Bearer token is invalid, revoked, or expired',
        ),
      );
      return null;
    }

    if (!_admitRequest('$clientId/${_connectionId(request) ?? ''}')) {
      await _respondError(
        request,
        HttpStatus.tooManyRequests,
        JsonRpcError(
          code: _rateLimitedCode,
          message:
              'Client "$clientId" exceeded $maxRequestsPerMinute requests/minute',
        ),
      );
      return null;
    }

    return clientId;
  }

  /// At most 64 characters, so an id cannot grow the rate-limit table or
  /// the scope keys without bound.
  String? _connectionId(HttpRequest request) {
    final id = request.headers.value(connectionHeader)?.trim();
    if (id == null || id.isEmpty || id.length > 64) return null;
    return id;
  }

  /// [key] is per client and connection, so one looping agent cannot use up
  /// the budget of another window that shares its token.
  bool _admitRequest(String key) {
    final now = DateTime.now();
    final window = _rateWindows.putIfAbsent(key, () => _RateWindow(now));
    if (now.difference(window.start) >= _rateLimitWindow) {
      window.start = now;
      window.count = 0;
    }
    window.count += 1;
    return window.count <= maxRequestsPerMinute;
  }

  Future<void> _handlePost(HttpRequest request) async {
    final clientId = await _authenticateAndRateLimit(request);
    if (clientId == null) return;

    final String? raw;
    try {
      raw = await _readBody(request);
    } on Object {
      await _respondError(
        request,
        HttpStatus.badRequest,
        const JsonRpcError(
          code: JsonRpcError.parseError,
          message: 'Could not read the request body',
        ),
      );
      return;
    }
    if (raw == null) {
      await _respondError(
        request,
        HttpStatus.requestEntityTooLarge,
        const JsonRpcError(
          code: JsonRpcError.invalidRequest,
          message: 'The request body is larger than 1 MiB',
        ),
      );
      return;
    }

    final JsonRpcMessage message;
    try {
      message = JsonRpcMessage.parse(raw);
    } on McpProtocolException catch (error) {
      await _respondError(
        request,
        HttpStatus.badRequest,
        JsonRpcError(
          code: error.code == 'parse_error'
              ? JsonRpcError.parseError
              : JsonRpcError.invalidRequest,
          message: error.message,
        ),
      );
      return;
    }

    // [stop] ran while this request was still being read: it must not start
    // anything the stop has already gone past.
    if (!isRunning) return;

    switch (message) {
      case JsonRpcNotification():
        onNotification?.call(clientId, message, _connectionId(request));
        // Fire-and-acknowledge per the MCP Streamable HTTP transport: a
        // notification has no id to reply to, so the only meaningful
        // response is "received", not a result.
        request.response.statusCode = HttpStatus.accepted;
        await request.response.close();

      case JsonRpcRequest():
        Object? result;
        try {
          result = await onRequest(clientId, message, _connectionId(request));
        } on JsonRpcErrorException catch (error) {
          await _respondJson(
            request,
            HttpStatus.ok,
            JsonRpcError(
              id: message.id,
              code: error.code,
              message: error.message,
              data: error.data,
            ).toJson(),
          );
          return;
        } on Object catch (error, stackTrace) {
          stderr.writeln(
            'McpHttpTransport: onRequest threw for method '
            '"${message.method}" (client $clientId): $error\n$stackTrace',
          );
          await _respondJson(
            request,
            HttpStatus.ok,
            JsonRpcError(
              id: message.id,
              code: JsonRpcError.internalError,
              message: 'Internal error handling request',
            ).toJson(),
          );
          return;
        }
        await _respondJson(
          request,
          HttpStatus.ok,
          JsonRpcResponse(id: message.id, result: result).toJson(),
        );

      case JsonRpcResponse():
      case JsonRpcError():
        // This server never sends server-initiated requests in v0, so a
        // peer has nothing of ours to reply to.
        await _respondError(
          request,
          HttpStatus.badRequest,
          const JsonRpcError(
            code: JsonRpcError.invalidRequest,
            message:
                'POST /mcp only accepts JSON-RPC requests and notifications',
          ),
        );
    }
  }

  Future<void> _respondJson(
    HttpRequest request,
    int statusCode,
    Map<String, Object?> body,
  ) async {
    request.response
      ..statusCode = statusCode
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }

  /// [request]'s body as text, or null once it passes [maxBodyBytes].
  static Future<String?> _readBody(HttpRequest request) async {
    final bytes = BytesBuilder(copy: false);
    var size = 0;
    await for (final chunk in request) {
      size += chunk.length;
      // Past the cap the rest is read and dropped rather than cut off: a
      // client still sending would never see the 413.
      if (size <= maxBodyBytes) bytes.add(chunk);
    }
    return size > maxBodyBytes ? null : utf8.decode(bytes.takeBytes());
  }

  Future<void> _respondError(
    HttpRequest request,
    int statusCode,
    JsonRpcError error,
  ) => _respondJson(request, statusCode, error.toJson());
}

class _RateWindow {
  DateTime start;
  int count = 0;
  _RateWindow(this.start);
}
