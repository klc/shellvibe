import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/network/ssh_session_manager.dart';
import 'package:shellvibe/core/network/tunnel_engine.dart';
import 'package:shellvibe/features/hosts/domain/models/host_model.dart';
import 'package:shellvibe/features/tunnels/domain/models/tunnel_rule_model.dart';
import 'package:shellvibe/features/tunnels/domain/services/tunnel_ssh_pool.dart';
import 'package:shellvibe/features/tunnels/presentation/providers/tunnels_providers.dart';
import 'package:shellvibe/features/vault/domain/models/identity_model.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/providers/database_providers.dart';

/// A rule changing under a start or a running forward, on real local ports.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late TunnelEngine engine;
  late _GatedPool pool;
  late ProviderContainer container;
  late TunnelsNotifier notifier;
  late int port;

  Future<void> addRule(String id, int localPort, {bool autoStart = false}) =>
      db.tunnelsDao.insertRule(
        PortForwardRulesCompanion.insert(
          id: id,
          hostId: 'h',
          type: 'local',
          localPort: localPort,
          remoteHost: const Value('127.0.0.1'),
          remotePort: const Value(5432),
          autoStart: Value(autoStart),
        ),
      );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    await db.workspacesDao.insertWorkspace(
      WorkspacesCompanion.insert(
        id: 'default',
        name: 'Default',
        createdAt: DateTime.now(),
      ),
    );
    await db.hostsDao.insertHost(
      HostsCompanion.insert(
        id: 'h',
        workspaceId: 'default',
        label: 'h',
        hostname: 'h.example.com',
        createdAt: DateTime.now(),
      ),
    );
    port = await _freePort();
    engine = TunnelEngine();
    pool = _GatedPool();
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        tunnelEngineProvider.overrideWithValue(engine),
        tunnelSshPoolProvider.overrideWithValue(pool),
      ],
    );
    container.listen(tunnelsProvider, (_, _) {});
    notifier = container.read(tunnelsProvider.notifier);
  });

  tearDown(() async {
    container.dispose();
    await engine.dispose();
    await db.close();
  });

  Future<TunnelRuleModel> load(String id) async {
    await notifier.loadRules();
    return container.read(tunnelsProvider).rules.firstWhere((r) => r.id == id);
  }

  test('a rule deleted while it connects opens no port', () async {
    await addRule('r', port);
    final start = notifier.startRule(await load('r'));
    await pool.asked.future;

    await notifier.deleteRule('r');
    pool.gate.complete();
    await start;

    expect(container.read(tunnelsProvider).rules, isEmpty);
    expect(engine.activeTunnelsList, isEmpty);
    expect(await _accepts(port), isFalse);
    expect(pool.claims, isEmpty);
  });

  test('a rule edited while it runs stops, freeing the old port', () async {
    await addRule('r', port);
    pool.gate.complete();
    final rule = await load('r');
    await notifier.startRule(rule);
    expect(await _accepts(port), isTrue);

    // How it is started is not what it forwards.
    await notifier.updateRule(_copy(rule, autoStart: true));
    expect(engine.isTunnelActive('r'), isTrue);

    await notifier.updateRule(_copy(rule, localPort: await _freePort()));
    expect(engine.isTunnelActive('r'), isFalse);
    expect(await _accepts(port), isFalse);
    expect(pool.claims, isEmpty);
  });

  test('two panes auto-starting the same rule leave it running', () async {
    await addRule('r', port, autoStart: true);
    pool.gate.complete();

    await Future.wait([
      notifier.autoStartRulesForHost('h'),
      notifier.autoStartRulesForHost('h'),
    ]);

    expect(engine.isTunnelActive('r'), isTrue);
    expect(await _accepts(port), isTrue);
  });

  test('a rule deleted while an earlier one auto-starts stays down', () async {
    final second = await _freePort();
    await addRule('r1', port, autoStart: true);
    await addRule('r2', second, autoStart: true);
    final starting = notifier.autoStartRulesForHost('h');
    final first = await pool.asked.future;
    final waiting = first == 'r1' ? 'r2' : 'r1';

    await notifier.deleteRule(waiting);
    pool.gate.complete();
    await starting;

    expect(engine.isTunnelActive(first), isTrue);
    expect(engine.isTunnelActive(waiting), isFalse);
  });

  group('engine', () {
    Future<void> start(int localPort) => engine.startLocalForward(
      ruleId: 'r',
      hostId: 'h',
      sshClient: _FakeClient(),
      localPort: localPort,
      remoteHost: 'x',
      remotePort: 1,
    );

    test('a stop that lands while the port opens wins', () async {
      final starting = start(port);
      final stopping = engine.stopTunnel('r');
      await Future.wait([starting, stopping]);

      expect(engine.activeTunnelsList, isEmpty);
      expect(await _accepts(port), isFalse);
    });

    test('the last of two starts is the one left running', () async {
      final other = await _freePort();
      await Future.wait([start(port), start(other)]);

      expect(engine.activeTunnelsList.single.localPort, other);
      expect(await _accepts(port), isFalse);
      expect(await _accepts(other), isTrue);
    });

    test('a start after a failed one still works', () async {
      final blocker = await ServerSocket.bind('127.0.0.1', port);
      await expectLater(start(port), throwsA(isA<SocketException>()));
      expect(engine.activeTunnelsList.single.error, isNotNull);

      await blocker.close();
      await start(port);
      expect(engine.isTunnelActive('r'), isTrue);
    });
  });
}

TunnelRuleModel _copy(
  TunnelRuleModel rule, {
  int? localPort,
  bool? autoStart,
}) => TunnelRuleModel(
  id: rule.id,
  hostId: rule.hostId,
  type: rule.type,
  localPort: localPort ?? rule.localPort,
  remoteHost: rule.remoteHost,
  remotePort: rule.remotePort,
  autoStart: autoStart ?? rule.autoStart,
);

Future<int> _freePort() async {
  final socket = await ServerSocket.bind('127.0.0.1', 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<bool> _accepts(int port) async {
  try {
    (await Socket.connect('127.0.0.1', port)).destroy();
    return true;
  } on SocketException {
    return false;
  }
}

final class _FakeClient extends Fake implements SSHClient {
  @override
  Future<void> get done => Completer<void>().future;

  @override
  Future<SSHForwardChannel> forwardLocal(
    String remoteHost,
    int remotePort, {
    String localHost = 'localhost',
    int localPort = 0,
  }) async => throw StateError('no server');
}

/// Hands out a client once [gate] opens, and tracks who holds one.
final class _GatedPool extends Fake implements TunnelSshPool {
  final gate = Completer<void>();
  final asked = Completer<String>();
  final claims = <String>{};

  @override
  Future<SSHClient> acquire({
    required String ruleId,
    required HostModel host,
    IdentityModel? identity,
    HostKeyPromptCallback? onHostKeyPrompt,
  }) async {
    if (!asked.isCompleted) asked.complete(ruleId);
    await gate.future;
    claims.add(ruleId);
    return _FakeClient();
  }

  @override
  Future<void> release(String ruleId) async => claims.remove(ruleId);
}
