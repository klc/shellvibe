import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/mcp/mcp_http_transport.dart';
import 'package:shellvibe/core/mcp/mcp_protocol.dart';

void main() {
  test('a JsonRpcErrorException keeps its code instead of -32603', () async {
    final transport = McpHttpTransport(
      onRequest: (_, _, _) async => throw const JsonRpcErrorException(
        JsonRpcError.methodNotFound,
        'Unknown method "x".',
      ),
      authenticate: (_) async => 'client',
      startPort: 0,
    );
    final port = await transport.start();
    final client = HttpClient();
    try {
      final req = await client.post('127.0.0.1', port, '/mcp');
      req.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer t')
        ..contentType = ContentType.json;
      req.write(jsonEncode({'jsonrpc': '2.0', 'id': 7, 'method': 'x'}));
      final res = await req.close();
      final body =
          jsonDecode(await utf8.decoder.bind(res).join())
              as Map<String, Object?>;
      final error = body['error'] as Map<String, Object?>;
      expect(body['id'], 7);
      expect(error['code'], JsonRpcError.methodNotFound);
      expect(error['message'], 'Unknown method "x".');
    } finally {
      client.close(force: true);
      await transport.stop();
    }
  });

  test('a body over 1 MiB is refused with 413 before it is parsed', () async {
    var called = false;
    final transport = McpHttpTransport(
      onRequest: (_, _, _) async {
        called = true;
        return const {};
      },
      authenticate: (_) async => 'client',
      startPort: 0,
    );
    final port = await transport.start();
    final client = HttpClient();
    try {
      final req = await client.post('127.0.0.1', port, '/mcp');
      req.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer t')
        ..contentType = ContentType.json;
      req.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'x',
          'params': {'pad': 'a' * (1024 * 1024)},
        }),
      );
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, HttpStatus.requestEntityTooLarge);
      expect(called, isFalse);
    } finally {
      client.close(force: true);
      await transport.stop();
    }
  });

  test('each bridge connection reaches the handler and has its own rate '
      'limit', () async {
    final seen = <String?>[];
    final transport = McpHttpTransport(
      onRequest: (_, _, connectionId) async {
        seen.add(connectionId);
        return const {};
      },
      authenticate: (_) async => 'client',
      startPort: 0,
      maxRequestsPerMinute: 1,
    );
    final port = await transport.start();
    final client = HttpClient();
    Future<int> post(String? connection) async {
      final req = await client.post('127.0.0.1', port, '/mcp');
      req.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer t')
        ..contentType = ContentType.json;
      if (connection != null) {
        req.headers.set(McpHttpTransport.connectionHeader, connection);
      }
      req.write(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'x'}));
      final res = await req.close();
      await res.drain<void>();
      return res.statusCode;
    }

    try {
      expect(await post('window-a'), HttpStatus.ok);
      expect(await post('window-b'), HttpStatus.ok);
      expect(await post('window-a'), HttpStatus.tooManyRequests);
      expect(seen, ['window-a', 'window-b']);
    } finally {
      client.close(force: true);
      await transport.stop();
    }
  });

  test('a request still being checked when the server stops is not handled, '
      'and a notification reaches its handler', () async {
    final handled = <String>[];
    Completer<void>? checking;
    final transport = McpHttpTransport(
      onRequest: (_, request, _) async {
        handled.add(request.method);
        return const {};
      },
      onNotification: (_, notification, connection) =>
          handled.add('${notification.method} $connection'),
      authenticate: (_) async {
        await checking?.future;
        return 'client';
      },
      startPort: 0,
    );
    final port = await transport.start();
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<void> post(Map<String, Object?> message) async {
      final req = await client.post('127.0.0.1', port, '/mcp');
      req.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer t')
        ..set(McpHttpTransport.connectionHeader, 'window-a')
        ..contentType = ContentType.json;
      req.write(jsonEncode({'jsonrpc': '2.0', ...message}));
      await (await req.close()).drain<void>();
    }

    await post({'method': McpMethod.cancelled});
    expect(handled, ['${McpMethod.cancelled} window-a']);

    checking = Completer<void>();
    final dropped = expectLater(
      post({'id': 1, 'method': 'x'}),
      throwsA(isA<IOException>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await transport.stop();
    await dropped;
    checking.complete();
    await pumpEventQueue();
    expect(handled, hasLength(1));
  });
}
