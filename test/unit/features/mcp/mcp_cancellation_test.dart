import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/mcp/mcp_http_transport.dart';
import 'package:shellvibe/core/mcp/mcp_protocol.dart';
import 'package:shellvibe/core/network/ssh_session_manager.dart';
import 'package:shellvibe/features/hosts/domain/models/host_model.dart';
import 'package:shellvibe/features/mcp/data/mcp_host_connector.dart';
import 'package:shellvibe/features/mcp/data/mcp_providers.dart';
import 'package:shellvibe/features/mcp/data/mcp_server_controller.dart';
import 'package:shellvibe/features/mcp/data/mcp_session_pool.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_repository_providers.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_models.dart';
import 'package:shellvibe/features/mcp/domain/services/mcp_service_providers.dart';
import 'package:shellvibe/features/vault/presentation/notifiers/vault_notifier.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/providers/database_providers.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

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
  final channel = FakeShellChannel();
  bool closed = false;

  @override
  Future<SSHSession> openExec(String command) async => _ChannelSession(channel);

  @override
  Stream<SSHClient?> get clientChanges => const Stream.empty();

  @override
  Future<void> close() async {
    closed = true;
    await channel.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Connector implements McpHostConnector {
  /// Holds the dial until completed.
  Completer<void>? gate;
  final managers = <_Manager>[];

  @override
  Future<McpConnection> connect(HostModel host) async {
    await gate?.future;
    final manager = _Manager();
    managers.add(manager);
    return McpConnection(target: manager, jumpManagers: const []);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Vault extends VaultNotifier {
  @override
  Future<VaultState> build() async =>
      const VaultState(status: VaultStatus.unlocked);

  void beginLock() => state = const AsyncData(
    VaultState(status: VaultStatus.unlocked, isLocking: true),
  );
}

final class _EmptyStorage extends SecureStorageService {
  _EmptyStorage() : super(storage: const FlutterSecureStorage());

  @override
  Future<String?> read({required String key}) async => null;
}

/// The running server, driven over HTTP the way the bridge drives it, with
/// its endpoint file in a temp directory instead of this user's home.
void main() {
  late Directory home;
  late AppDatabase db;
  late _Connector connector;
  late McpSessionPool pool;
  late ProviderContainer container;
  late File endpoint;
  var ids = 0;

  /// Runs [body] with the server up. `McpEndpointFile` resolves its path from
  /// `HOME`, which a test cannot change, so its files are redirected.
  Future<void> withServer(Future<void> Function() body) {
    final root = Zone.current;
    String redirect(String path) {
      final at = path.indexOf('${Platform.pathSeparator}.shellvibe');
      return at == -1 || path.startsWith(home.path)
          ? path
          : home.path + path.substring(at);
    }

    return IOOverrides.runZoned(
      () async {
        container = ProviderContainer(
          overrides: [
            appDatabaseProvider.overrideWithValue(db),
            secureStorageServiceProvider.overrideWithValue(_EmptyStorage()),
            mcpSessionPoolProvider.overrideWithValue(pool),
            vaultProvider.overrideWith(_Vault.new),
          ],
        );
        await container.read(vaultProvider.future);
        final controller = container.read(mcpServerControllerProvider);
        await controller.start();
        expect(endpoint.existsSync(), isTrue, reason: 'redirected');
        final client =
            (await container
                    .read(mcpClientRepositoryProvider)
                    .listClientsNamed(McpServerController.systemClientName))
                .single;
        await container
            .read(mcpGrantRepositoryProvider)
            .grant(
              clientId: client.id,
              hostId: 'host-a',
              mode: McpAccessMode.guarded,
            );
        try {
          await body();
        } finally {
          await controller.stop();
          container.dispose();
          await pumpEventQueue();
        }
      },
      createFile: (path) => root.run(() => File(redirect(path))),
      createDirectory: (path) => root.run(() => Directory(redirect(path))),
    );
  }

  setUp(() async {
    home = Directory.systemTemp.createTempSync('mcp_cancel_');
    endpoint = File('${home.path}/.shellvibe/mcp-endpoint.json');
    db = AppDatabase(NativeDatabase.memory());
    connector = _Connector();
    pool = McpSessionPool(connector: connector);
    await db.hostsDao.insertHost(
      HostsCompanion.insert(
        id: 'host-a',
        workspaceId: 'default',
        label: 'box',
        hostname: 'box.example.com',
        createdAt: DateTime(2026),
        mcpVisible: const Value(true),
        mcpDefaultMode: const Value('guarded'),
      ),
    );
  });

  tearDown(() async {
    pool.dispose();
    await db.close();
    home.deleteSync(recursive: true);
  });

  /// Posts [message] as the bridge of [window] and returns the reply's
  /// `result`, or null when it has none (a notification, a dropped server).
  Future<Map<String, Object?>?> post(
    String window,
    Map<String, Object?> message,
  ) async {
    final target = jsonDecode(endpoint.readAsStringSync()) as Map;
    final client = HttpClient();
    try {
      final request = await client.post(
        '127.0.0.1',
        target['port'] as int,
        '/mcp',
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer ${target['token']}')
        ..set(McpHttpTransport.connectionHeader, window)
        ..contentType = ContentType.json;
      request.write(jsonEncode({'jsonrpc': '2.0', ...message}));
      final response = await request.close();
      final body = await utf8.decoder.bind(response).join();
      if (body.isEmpty) return null;
      return (jsonDecode(body) as Map)['result'] as Map<String, Object?>?;
    } on IOException {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<Map<String, Object?>?> callTool(
    String window,
    String name,
    Map<String, Object?> arguments, {
    int? id,
  }) => post(window, {
    'id': id ?? ++ids,
    'method': McpMethod.toolsCall,
    'params': {'name': name, 'arguments': arguments},
  });

  Future<String> openSession(String window) async {
    final result = await callTool(window, 'open_session', {'hostId': 'host-a'});
    final text = ((result!['content'] as List).single as Map)['text'] as String;
    return (jsonDecode(text) as Map)['sessionId'] as String;
  }

  Future<void> until(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out waiting');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  List<PendingId> prompts() => [
    for (final p in container.read(approvalCoordinatorProvider).currentCommands)
      (p.id, p.request.command),
  ];

  bool ran(String command) => [
    for (final m in connector.managers)
      for (var i = 0; i < m.channel.envelopes.length; i++)
        m.channel.commandAt(i),
  ].contains(command);

  void approve(String promptId) => container
      .read(approvalCoordinatorProvider)
      .resolveCommand(promptId, const ApprovalDecision(approved: true));

  test('a cancelled call takes its prompt down, and only its own', () async {
    await withServer(() async {
      final a = await openSession('window-a');
      final b = await openSession('window-b');
      final calls = [
        callTool('window-a', 'run_command', {
          'sessionId': a,
          'command': 'rm -rf ./a',
        }, id: 900),
        callTool('window-b', 'run_command', {
          'sessionId': b,
          'command': 'rm -rf ./b',
        }, id: 900),
      ];
      await until(() => prompts().length == 2);
      final cancelled = prompts().singleWhere((p) => p.$2 == 'rm -rf ./a');

      await post('window-a', {
        'method': McpMethod.cancelled,
        'params': {'requestId': 900, 'reason': 'user pressed Esc'},
      });
      expect((await calls[0])!['isError'], isTrue);
      expect(prompts().map((p) => p.$2), ['rm -rf ./b']);

      // The user was already reaching for the button.
      approve(cancelled.$1);
      approve(prompts().single.$1);
      expect((await calls[1])!['isError'], isFalse);
      expect(ran('rm -rf ./a'), isFalse);
      expect(ran('rm -rf ./b'), isTrue);
      // The session itself is still the agent's.
      expect(pool.find(a), isNotNull);
    });
  });

  test('a call cancelled behind another on its session never runs', () async {
    await withServer(() async {
      final session = await openSession('window-a');
      final channel = connector.managers.single.channel..holdNext = true;
      final first = callTool('window-a', 'run_command', {
        'sessionId': session,
        'command': 'ls /slow',
      });
      await until(() => ran('ls /slow'));
      final second = callTool('window-a', 'run_command', {
        'sessionId': session,
        'command': 'ls /second',
      }, id: 901);
      await until(() => pool.find(session)!.busy);
      await Future<void>.delayed(const Duration(milliseconds: 100));

      await post('window-a', {
        'method': McpMethod.cancelled,
        'params': {'requestId': 901},
      });
      channel.emitSentinel(channel.pendingNonce);

      expect((await first)!['isError'], isFalse);
      expect((await second)!['isError'], isTrue);
      expect(ran('ls /second'), isFalse);
    });
  });

  test('a window that closed leaves no prompt and no session', () async {
    await withServer(() async {
      final a = await openSession('window-a');
      final b = await openSession('window-b');
      final call = callTool('window-a', 'run_command', {
        'sessionId': a,
        'command': 'rm -rf ./a',
      });
      await until(() => prompts().isNotEmpty);

      await post('window-a', {'method': McpMethod.disconnected});
      await call;

      expect(prompts(), isEmpty);
      expect(pool.sessionsForClient(pool.find(b)!.clientId), hasLength(1));
      expect(connector.managers.first.closed, isTrue);
      expect(ran('rm -rf ./a'), isFalse);
    });
  });

  test('a session cancelled while it opens is closed again', () async {
    await withServer(() async {
      connector.gate = Completer<void>();
      final call = callTool('window-a', 'open_session', {
        'hostId': 'host-a',
      }, id: 902);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await post('window-a', {
        'method': McpMethod.cancelled,
        'params': {'requestId': 902},
      });
      connector.gate!.complete();

      expect((await call)!['isError'], isTrue);
      expect(connector.managers.single.closed, isTrue);
    });
  });

  test('a remembered approval ends with read only access', () async {
    await withServer(() async {
      final session = await openSession('window-a');
      Future<Map<String, Object?>?> run() => callTool(
        'window-a',
        'run_command',
        {'sessionId': session, 'command': 'rm -rf ./cache'},
      );
      final first = run();
      await until(() => prompts().isNotEmpty);
      container
          .read(approvalCoordinatorProvider)
          .resolveCommand(
            prompts().single.$1,
            const ApprovalDecision(approved: true, scope: ApprovalScope.always),
          );
      expect((await first)!['isError'], isFalse);
      expect((await run())!['isError'], isFalse, reason: 'remembered');

      Future<void> limitTo(String mode) =>
          (db.update(db.hosts)..where((h) => h.id.equals('host-a'))).write(
            HostsCompanion(mcpDefaultMode: Value(mode)),
          );
      await limitTo('readonly');
      final refused = await run();
      expect(refused!['isError'], isTrue);
      expect('$refused', contains('POLICY_DENIED'));

      // It is held back, not forgotten.
      await limitTo('guarded');
      expect((await run())!['isError'], isFalse);
    });
  });

  test('a vault lock ends a session that is still opening', () async {
    await withServer(() async {
      connector.gate = Completer<void>();
      final call = callTool('window-a', 'open_session', {'hostId': 'host-a'});
      await Future<void>.delayed(const Duration(milliseconds: 200));

      (container.read(vaultProvider.notifier) as _Vault).beginLock();
      await until(() => !endpoint.existsSync());
      await call;
      connector.gate!.complete();
      await until(() => connector.managers.isNotEmpty);
      await until(() => connector.managers.single.closed);

      expect(connector.managers.single.channel.envelopes, isEmpty);
    });
  });
}

typedef PendingId = (String id, String command);
