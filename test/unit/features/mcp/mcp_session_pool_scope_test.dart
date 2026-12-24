import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/network/ssh_session_manager.dart';
import 'package:shellvibe/features/hosts/domain/models/host_model.dart';
import 'package:shellvibe/features/mcp/data/mcp_host_connector.dart';
import 'package:shellvibe/features/mcp/data/mcp_session_pool.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_models.dart';
import 'package:shellvibe/features/mcp/domain/services/mcp_session_mirror.dart';

import '../../core/mcp/fake_shell_channel.dart';

class _ChannelSession implements SSHSession {
  _ChannelSession(this.fake);

  final FakeShellChannel fake;

  @override
  Stream<Uint8List> get stdout => fake.stdout.map((b) => Uint8List.fromList(b));

  @override
  Stream<Uint8List> get stderr => fake.stderr.map((b) => Uint8List.fromList(b));

  @override
  Future<void> get done => fake.done;

  @override
  int? get exitCode => fake.exitStatus;

  @override
  void write(Uint8List data) => fake.write(data);

  @override
  void close() => fake.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Manager implements SSHSessionManager {
  _Manager(this.connector);

  final _Connector connector;
  bool closed = false;

  @override
  Future<SSHSession> openExec(String command) async {
    await connector.execGate?.future;
    return _ChannelSession(FakeShellChannel());
  }

  @override
  Stream<SSHClient?> get clientChanges => const Stream.empty();

  @override
  Future<void> close() async => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Connector implements McpHostConnector {
  /// Hold the dial, or the shell request after it, until completed.
  Completer<void>? connectGate;
  Completer<void>? execGate;
  final managers = <_Manager>[];

  @override
  Future<McpConnection> connect(HostModel host) async {
    await connectGate?.future;
    final manager = _Manager(this);
    managers.add(manager);
    return McpConnection(target: manager, jumpManagers: const []);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A tab that takes until [gate] to come up.
class _SlowMirror extends NullMcpSessionMirror {
  _SlowMirror(this.gate);

  final Completer<void> gate;
  final closed = <String>[];

  @override
  Future<String?> open({
    required String sessionId,
    required String hostLabel,
    required String cwd,
    required String clientName,
    required String mode,
    required FutureOr<void> Function() onUserClosed,
  }) async {
    await gate.future;
    return 'tab';
  }

  @override
  Future<void> close(String surfaceId, {String? reason}) async =>
      closed.add(surfaceId);
}

/// Every agent window shares one client token; a session belongs to the
/// connection that opened it.
void main() {
  late _Connector connector;
  late McpSessionPool pool;

  setUp(() => pool = McpSessionPool(connector: connector = _Connector()));
  tearDown(() => pool.dispose());

  Future<McpSession> open(McpSessionPool pool, String scope) => pool.open(
    clientId: 'client-1',
    connectionScopeId: scope,
    clientName: 'claude-code',
    mode: 'guarded',
    host: HostModel(
      id: 'h',
      workspaceId: 'w',
      label: 'box',
      hostname: 'box.example.com',
      createdAt: DateTime(2026),
    ),
  );

  Matcher throwsCode(McpErrorCode code) =>
      throwsA(isA<McpToolException>().having((e) => e.code, 'code', code));

  // The vault lock and the panic button close everything; a session still on
  // its way is in no list yet.
  group('a session closed while it is opening is not left behind', () {
    final closers = <String, Future<void> Function(McpSessionPool)>{
      'closeAll': (pool) => pool.closeAll(),
      'closeForClient': (pool) => pool.closeForClient('client-1'),
      'closeForScope': (pool) => pool.closeForScope('window-a'),
    };
    for (final MapEntry(key: name, value: close) in closers.entries) {
      for (final stage in ['dial', 'shell']) {
        test('$name during the $stage', () async {
          final gate = Completer<void>();
          if (stage == 'dial') {
            connector.connectGate = gate;
          } else {
            connector.execGate = gate;
          }
          final opening = expectLater(
            open(pool, 'window-a'),
            throwsCode(McpErrorCode.sessionNotFound),
          );
          await pumpEventQueue();
          await close(pool);
          gate.complete();
          await opening;

          expect(pool.sessionsForClient('client-1'), isEmpty);
          expect(connector.managers.single.closed, isTrue);
        });
      }
    }

    test('while its tab comes up', () async {
      final gate = Completer<void>();
      final mirror = _SlowMirror(gate);
      final pool = McpSessionPool(connector: connector, mirror: mirror);
      addTearDown(pool.dispose);
      final opening = expectLater(
        open(pool, 'window-a'),
        throwsCode(McpErrorCode.sessionNotFound),
      );
      await pumpEventQueue();
      await pool.closeAll();
      gate.complete();
      await opening;

      expect(connector.managers.single.closed, isTrue);
      expect(mirror.closed, ['tab']);
    });
  });

  test('one window filling its quota leaves the others theirs', () async {
    await Future.wait([for (var i = 0; i < 10; i++) open(pool, 'window-a')]);
    await expectLater(
      open(pool, 'window-a'),
      throwsCode(McpErrorCode.sessionLimitReached),
    );
    await open(pool, 'window-b');

    await pool.closeForScope('window-a');
    expect(pool.sessionsForClient('client-1'), hasLength(1));
  });

  test('sessions still opening count towards the quota', () async {
    final results = await Future.wait([
      for (var i = 0; i < 12; i++)
        open(pool, 'window-a').then((_) => true, onError: (Object _) => false),
    ]);
    expect(results.where((ok) => ok), hasLength(10));
  });

  test(
    'another connection of the same client cannot see or use a session',
    () async {
      final session = await open(pool, 'window-a');

      expect(
        pool.requireOwned('client-1', 'window-a', session.sessionId),
        same(session),
      );
      expect(
        () => pool.requireOwned('client-1', 'window-b', session.sessionId),
        throwsA(
          isA<McpToolException>().having(
            (e) => e.code,
            'code',
            McpErrorCode.sessionNotFound,
          ),
        ),
      );
      expect(
        pool.sessionsForClient('client-1', connectionScopeId: 'window-b'),
        isEmpty,
      );
      expect(pool.sessionsForClient('client-1'), [session]);
    },
  );
}
