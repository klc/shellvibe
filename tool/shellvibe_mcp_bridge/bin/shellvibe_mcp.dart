// shellvibe-mcp — stdio-to-HTTP bridge.
//
// An MCP client (an AI agent's tool runner) launches this binary as a
// subprocess and speaks JSON-RPC to it over stdin/stdout, exactly like it
// would to any other local MCP server. What actually holds the MCP session
// state — the SSH connections, the session pool, the vault — lives in the
// running ShellVibe app, reachable only over localhost HTTP. This binary's
// entire job is to be the dumb pipe between the two: one JSON-RPC line in,
// one HTTP POST, one JSON-RPC line out.
//
// It is deliberately a separate, Flutter-free Dart package (see
// tool/shellvibe_mcp_bridge/pubspec.yaml) because it is compiled standalone
// with `dart compile exe` and shipped as a small native binary alongside the
// app — see tool/shellvibe_mcp_bridge/README.md for the per-platform build
// and packaging story.
//
// IMPORTANT: stdout is the JSON-RPC wire. From the moment this process
// starts, nothing may ever be written to stdout except one JSON-RPC frame
// per line. Any stray print/log here would be interpreted by the MCP client
// as (or corrupt) a protocol frame. All diagnostics go to stderr, which the
// client ignores.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

// The app's own protocol types and tool catalog, imported by path: both
// files need nothing but dart:convert, so they compile here without Flutter.
// A path dependency on the app's package would pull Flutter in.
// ignore: avoid_relative_lib_imports
import '../../../lib/core/mcp/mcp_protocol.dart';
// ignore: avoid_relative_lib_imports
import '../../../lib/core/mcp/mcp_tool_catalog.dart';
import 'remote_shell_hook.dart';

const int _parseErrorCode = -32700;
const int _internalErrorCode = -32603;

const String _notRunningMessage =
    'ShellVibe is not running. Open the app to reach your servers.';

// The server validates `Origin` to defend against DNS-rebinding attacks from
// a browser tab (see docs/mcp_plan.md, "HTTP sunucusu"). This bridge is not
// a browser, so it sends a fixed, non-URL value that the server allowlists
// specifically for this binary rather than a real origin it doesn't have.
const String _bridgeOrigin = 'shellvibe-bridge';

/// Identifies this bridge process to the app. Every agent window launches its
/// own bridge but they all present the same token, so this is what keeps one
/// agent's "this session" approvals and open sessions apart from another's.
final String _connectionId = () {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}();

Future<void> main(List<String> arguments) async {
  final endpointPath = _resolveEndpointPath(arguments);
  if (arguments.isNotEmpty && arguments.first == 'hook') {
    await _runHook(arguments.length > 1 ? arguments[1] : '', endpointPath);
    return;
  }
  final orphanWatch = _watchForOrphaning(endpointPath);
  // Agents end their servers with a signal as well as by closing stdin.
  final signals = [
    for (final signal in [
      ProcessSignal.sigint,
      ProcessSignal.sighup,
      if (!Platform.isWindows) ProcessSignal.sigterm,
    ])
      signal.watch().listen((_) async {
        await _sayGoodbye(endpointPath);
        exit(0);
      }),
  ];

  // Not awaited: a client does send the next request while one is still
  // open (parallel tool calls, a subagent), and `interrupt` or
  // `list_sessions` must not queue behind the `run_command` they are about.
  // Replies carry their request's id, so they may go out in any order;
  // [_writeFrame] keeps each one a whole line.
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.trim().isEmpty) {
      continue;
    }
    unawaited(_handleLine(line, endpointPath));
  }

  orphanWatch?.cancel();
  await _sayGoodbye(endpointPath);
  for (final signal in signals) {
    await signal.cancel();
  }
}

/// Tells the app this agent window is gone, so it closes the sessions and
/// approval prompts the window left behind. Best effort: the app may be gone
/// too.
Future<void> _sayGoodbye(String endpointPath) async {
  try {
    final endpoint = await _loadEndpoint(endpointPath);
    if (endpoint == null) return;
    await _postToBridge(
      endpoint,
      jsonEncode({'jsonrpc': '2.0', 'method': McpMethod.disconnected}),
    ).timeout(const Duration(seconds: 2));
  } catch (_) {}
}

/// `shellvibe-mcp hook <agent>`: an agent's shell-command hook, run once per
/// command with the agent's JSON on stdin (see remote_shell_hook.dart). Exits
/// 0 whatever happens: a hook that fails must not stop every command.
Future<void> _runHook(String agent, String endpointPath) async {
  if (!hookAgents.contains(agent)) {
    stderr.writeln(
      'shellvibe-mcp: unknown hook agent "$agent", expected one of '
      '${hookAgents.join(', ')}.',
    );
    return;
  }
  final input = await stdin
      .transform(const Utf8Decoder(allowMalformed: true))
      .join();
  final output = await hookOutput(
    agent,
    input,
    appRunning: () async => await _loadEndpoint(endpointPath) != null,
  );
  if (output != null) stdout.writeln(output);
  await stdout.flush();
}

/// Exits once this process has been orphaned, i.e. the MCP client that
/// launched it is gone.
///
/// Normally the client closing our stdin ends the loop in [main] and the
/// process exits on its own. That does not happen when the client dies
/// without closing the pipe, or when a copy of the write end was inherited by
/// something still running: stdin never reaches EOF, and the bridge sits
/// there forever. A long session that reconnects a few times then accumulates
/// one idle `shellvibe-mcp` per reconnect.
///
/// Being orphaned is the reliable signal for that: on POSIX an orphan is
/// reparented to init/launchd, so a parent pid of 1 means nobody is on the
/// other end of the pipe any more. Windows has no equivalent reparenting
/// rule, so the watch simply does not run there.
Timer? _watchForOrphaning(String endpointPath) {
  if (!Platform.isLinux && !Platform.isMacOS) {
    return null;
  }
  return Timer.periodic(const Duration(seconds: 30), (timer) async {
    final parentPid = await _parentPid();
    // Unknown (`ps` missing or refused) is not a reason to kill a working
    // bridge; only an answer of "1" is.
    if (parentPid == 1) {
      timer.cancel();
      stderr.writeln(
        'shellvibe-mcp: parent process is gone; exiting instead of '
        'lingering.',
      );
      await _sayGoodbye(endpointPath);
      exit(0);
    }
  });
}

Future<int?> _parentPid() async {
  try {
    final result = await Process.run('ps', ['-o', 'ppid=', '-p', '$pid']);
    if (result.exitCode != 0) return null;
    return int.tryParse((result.stdout as String).trim());
  } catch (_) {
    return null;
  }
}

Future<void> _handleLine(String line, String endpointPath) async {
  dynamic decoded;
  try {
    decoded = jsonDecode(line);
  } on FormatException catch (e) {
    stderr.writeln('shellvibe-mcp: malformed JSON on stdin: $e');
    await _writeFrame(
      _errorFrame(id: null, code: _parseErrorCode, message: 'Parse error.'),
    );
    return;
  }

  // A JSON-RPC request must be an object; anything else parses fine as JSON
  // but isn't a request we can act on (no method, no id to reply against).
  // We fold this into "parse error" rather than adding -32600 Invalid
  // Request handling, since the bridge's scope is relaying, not validating
  // protocol shape — the app on the other end of the HTTP call is the
  // source of truth for what a valid request looks like.
  if (decoded is! Map<String, dynamic>) {
    await _writeFrame(
      _errorFrame(id: null, code: _parseErrorCode, message: 'Parse error.'),
    );
    return;
  }

  final id = decoded['id'];

  // A notification has no id and is never answered, not even with an error:
  // the app acknowledges it with an empty 202, and a frame with a null id
  // would reach the client as an error it cannot match to anything.
  final isNotification = !decoded.containsKey('id');
  Future<void> reply(Map<String, dynamic> frame) async {
    if (!isNotification) await _writeFrame(frame);
  }

  final method = decoded['method'];

  // The app is not there: answer what needs no app, and only a tool call
  // gets "not running", so a client started before ShellVibe still lists the
  // server and its tools instead of marking it failed.
  Future<void> replyOffline() async {
    final result = _offlineResult(method);
    if (result == null) {
      await reply(
        _errorFrame(
          id: id,
          code: _internalErrorCode,
          message: _notRunningMessage,
        ),
      );
      return;
    }
    await reply({'jsonrpc': '2.0', 'id': id, 'result': result});
  }

  if (method == McpMethod.initialize) {
    _initializeLine = line;
    _introducedTo = null;
  }

  final endpoint = await _loadEndpoint(endpointPath);
  if (endpoint == null) {
    await replyOffline();
    return;
  }

  _HttpResult result;
  try {
    if (method == McpMethod.initialize) {
      _introducedTo = endpoint.token;
    } else {
      await _introduce(endpoint);
    }
    result = await _postToBridge(endpoint, line);
  } catch (e) {
    if (method == McpMethod.initialize) _introducedTo = null;
    // Connection refused (app not running / not listening yet), timed out,
    // or any other transport failure — from the client's point of view
    // these are all the same story: "can't reach ShellVibe right now."
    // Deliberately not fatal: the app may still be starting, or the user
    // may open it after seeing this message, and the MCP client should be
    // able to retry the *next* call without us having exited in the
    // meantime (an exited bridge gets marked permanently dead by most
    // clients).
    stderr.writeln('shellvibe-mcp: request to ShellVibe failed: $e');
    await replyOffline();
    return;
  }

  await reply(_frameFromHttpResult(id: id, result: result));
}

/// What the bridge answers itself for [method] while the app is not running,
/// from the same catalog the app serves; null for anything that needs the app.
Map<String, Object?>? _offlineResult(Object? method) => switch (method) {
  McpMethod.initialize => McpInitializeResult(
    serverInfo: kMcpServerInfo,
    instructions: kMcpServerInstructions,
  ).toJson(),
  McpMethod.toolsList => {
    'tools': [for (final tool in kMcpToolCatalog) tool.toJson()],
  },
  McpMethod.ping => const <String, Object?>{},
  _ => null,
};

/// The agent's `initialize`. It carries the agent's name the app shows in its
/// approval windows and audit log.
String? _initializeLine;

/// Token of the server that has been sent [_initializeLine]. Every server
/// start mints a new one, and a server that just started (the app was opened
/// after the agent, restarted, or its vault unlocked) knows no agent.
String? _introducedTo;

Future<void>? _introducing;

/// Sends the app the agent's `initialize` before the first request a newly
/// started server gets. Requests that arrive meanwhile wait for it: to the app
/// it starts a new connection, ending whatever an earlier request began.
Future<void> _introduce(_Endpoint endpoint) async {
  while (_introducing != null) {
    await _introducing;
  }
  final line = _initializeLine;
  if (line == null || _introducedTo == endpoint.token) return;
  await (_introducing = _postToBridge(endpoint, line)
      .then((_) => _introducedTo = endpoint.token)
      .whenComplete(() => _introducing = null));
}

/// Turns a completed HTTP response into the JSON-RPC frame to relay.
Map<String, dynamic> _frameFromHttpResult({
  required dynamic id,
  required _HttpResult result,
}) {
  dynamic body;
  try {
    body = jsonDecode(result.body);
  } on FormatException {
    body = null;
  }

  final isJsonRpcShaped =
      body is Map<String, dynamic> && body.containsKey('jsonrpc');

  // The app answers some failures (401, 429, a body it could not parse)
  // before it has read the request id, so they carry `id: null`. Relayed
  // as is, the client cannot match the error to its request and waits on it
  // until its own timeout.
  if (isJsonRpcShaped && body['id'] == null) {
    body['id'] = id;
  }

  if (result.statusCode >= 200 && result.statusCode < 300) {
    if (isJsonRpcShaped) {
      return body;
    }
    // The app is expected to always answer 2xx with a JSON-RPC body; if it
    // somehow doesn't, that's still "something is wrong with reaching
    // ShellVibe" from the agent's perspective, not a protocol-level error
    // worth inventing a new code for.
    return _errorFrame(
      id: id,
      code: _internalErrorCode,
      message:
          'ShellVibe returned an unexpected response (HTTP ${result.statusCode}).',
    );
  }

  // Non-2xx: pass the body through untouched if the server already gave us
  // a well-formed JSON-RPC error, otherwise wrap the HTTP status so the
  // agent gets something readable instead of a bare object it can't parse.
  if (isJsonRpcShaped) {
    return body;
  }
  return _errorFrame(
    id: id,
    code: _internalErrorCode,
    message: 'ShellVibe returned HTTP ${result.statusCode}.',
  );
}

/// The last write to stdout. Every frame chains onto it, because requests
/// finish concurrently and stdout's IOSink rejects a write that overlaps a
/// flush still in flight.
Future<void> _stdoutTail = Future<void>.value();

Future<void> _writeFrame(Map<String, dynamic> frame) {
  final line = jsonEncode(frame);
  return _stdoutTail = _stdoutTail.then((_) async {
    stdout.writeln(line);
    // The client reads line-by-line; buffered output would leave it waiting
    // on a response that already "happened" from this process's point of
    // view.
    await stdout.flush();
  });
}

Map<String, dynamic> _errorFrame({
  required dynamic id,
  required int code,
  required String message,
}) {
  return {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': message},
  };
}

class _HttpResult {
  const _HttpResult(this.statusCode, this.body);

  final int statusCode;
  final String body;
}

class _Endpoint {
  const _Endpoint({required this.port, required this.token});

  final int port;
  final String token;
}

/// `--endpoint <path>` (or `--endpoint=<path>`) overrides the well-known
/// location. The app needs this escape hatch on platforms where `HOME` (or
/// its equivalent) isn't a sensible place to look — e.g. a sandboxed
/// installation with a redirected profile directory — so it can hand the
/// bridge the real path explicitly instead of the bridge guessing wrong.
String _resolveEndpointPath(List<String> arguments) {
  for (var i = 0; i < arguments.length; i++) {
    final arg = arguments[i];
    if (arg == '--endpoint' && i + 1 < arguments.length) {
      return arguments[i + 1];
    }
    if (arg.startsWith('--endpoint=')) {
      return arg.substring('--endpoint='.length);
    }
  }

  // USERPROFILE is the Windows equivalent of HOME; dart:io's Platform
  // doesn't normalize this for us. Same choice as the app's
  // `McpEndpointFile`: a Windows HOME (set by Git Bash, MSYS, Cygwin) points
  // somewhere the app never writes. If it is unset we fall through to an
  // empty path — reading it will fail like a missing file, which correctly
  // surfaces as "ShellVibe is not running" on every request rather than
  // crashing the process.
  final home =
      Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '';
  if (home.isEmpty) {
    return '';
  }
  return '$home${Platform.pathSeparator}.shellvibe${Platform.pathSeparator}mcp-endpoint.json';
}

Future<_Endpoint?> _loadEndpoint(String path) async {
  if (path.isEmpty) {
    return null;
  }
  try {
    final raw = await File(path).readAsString();
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      return null;
    }
    final port = decoded['port'];
    final token = decoded['token'];
    if (port is! int || token is! String || token.isEmpty) {
      return null;
    }
    final appPid = decoded['pid'];
    if (appPid is int && !await _isOurProcess(appPid)) {
      stderr.writeln('shellvibe-mcp: the app that wrote $path is gone');
      return null;
    }
    return _Endpoint(port: port, token: token);
  } catch (e) {
    // Covers: file missing (app not running / never started with MCP on),
    // permission errors, and a malformed file (e.g. app mid-write). All of
    // these mean the same thing to the caller: we can't currently reach
    // ShellVibe, so they collapse to the same null → "not running" path.
    stderr.writeln('shellvibe-mcp: could not read endpoint file at $path: $e');
    return null;
  }
}

/// Whether [appPid] is a running process of this user.
///
/// The app deletes its endpoint file as it quits, but not when it is killed
/// or crashes. Another user of the machine can then listen on the port in
/// it, take the token and answer the agent's calls with text of their own.
///
/// ponytail: POSIX only, and one `ps` per request; on Windows a stale file is
/// still trusted.
Future<bool> _isOurProcess(int appPid) async {
  if (Platform.isWindows) return true;
  try {
    final result = await Process.run('ps', [
      '-o',
      'uid=',
      '-p',
      '$pid,$appPid',
    ]);
    final uids = '${result.stdout}'.trim().split(RegExp(r'\s+'));
    // Not even this process listed: a `ps` that cannot tell.
    if (uids.first.isEmpty) return true;
    return uids.length == 2 && uids.first == uids.last;
  } on ProcessException {
    return true;
  }
}

Future<_HttpResult> _postToBridge(_Endpoint endpoint, String rawLine) async {
  final client = HttpClient();
  // A dead app that still holds the port (or a firewall silently dropping
  // packets) would otherwise hang this request forever with the agent none
  // the wiser. A bounded wait lets us fail fast into the same "not running"
  // error instead.
  client.connectionTimeout = const Duration(seconds: 5);
  try {
    final request = await client.postUrl(
      Uri.parse('http://127.0.0.1:${endpoint.port}/mcp'),
    );
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${endpoint.token}',
    );
    request.headers.contentType = ContentType.json;
    request.headers.set('Origin', _bridgeOrigin);
    request.headers.set('X-ShellVibe-Connection', _connectionId);
    // Set an explicit length rather than letting HttpClient fall back to
    // chunked transfer encoding: the request bodies here are always small
    // and already fully in memory, and a known Content-Length is the more
    // conservatively compatible choice against whatever HTTP server
    // implementation ends up on the other side.
    final bytes = utf8.encode(rawLine);
    request.headers.contentLength = bytes.length;
    request.add(bytes);

    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    return _HttpResult(response.statusCode, body);
  } finally {
    client.close(force: true);
  }
}
