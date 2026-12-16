import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/mcp/mcp_tool_catalog.dart';
import 'package:shellvibe/core/network/ssh_session_manager.dart';
import 'package:shellvibe/features/hosts/data/repositories/hosts_repository.dart';
import 'package:shellvibe/features/hosts/domain/models/host_model.dart';
import 'package:shellvibe/features/mcp/data/mcp_host_connector.dart';
import 'package:shellvibe/features/mcp/data/mcp_session_pool.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_approval_repository.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_audit_repository.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_grant_repository.dart';
import 'package:shellvibe/features/mcp/data/tools/command_tools.dart';
import 'package:shellvibe/features/mcp/data/tools/mcp_tool_handler.dart';
import 'package:shellvibe/features/mcp/data/tools/session_tools.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_models.dart';
import 'package:shellvibe/features/mcp/domain/services/approval_coordinator.dart';
import 'package:shellvibe/features/mcp/domain/services/output_redactor.dart';
import 'package:shellvibe/features/mcp/domain/services/policy_engine.dart';
import 'package:shellvibe/features/vault/data/repositories/vault_repository.dart';
import 'package:shellvibe/features/vault/domain/models/identity_model.dart';
import 'package:shellvibe/shared/database/app_database.dart';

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
  @override
  Future<SSHSession> openExec(String command) async =>
      _ChannelSession(FakeShellChannel());

  @override
  Stream<SSHClient?> get clientChanges => const Stream.empty();

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Connector implements McpHostConnector {
  @override
  Future<McpConnection> connect(HostModel host) async =>
      McpConnection(target: _Manager(), jumpManagers: const []);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A vault whose every read fails with text the agent must not see.
class _BrokenVault implements VaultRepository {
  @override
  Future<IdentityModel?> getIdentityById(
    String id, {
    bool decryptSecrets = true,
  }) async => throw StateError('secret key material for root@10.0.0.5');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Calls that act on a session the agent already holds leave an audit row
/// too, not only the ones that ask the user something.
void main() {
  late AppDatabase db;
  late McpAuditRepository audit;
  late McpSessionPool pool;
  late McpSession session;

  const ctx = McpToolContext(
    clientId: 'client-1',
    clientName: 'Agent',
    workspaceId: 'default',
    connectionScopeId: 'scope-1',
  );

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    audit = McpAuditRepository(db.mcpDao);
    pool = McpSessionPool(connector: _Connector());
    session = await pool.open(
      clientId: ctx.clientId,
      connectionScopeId: ctx.connectionScopeId,
      clientName: ctx.clientName,
      mode: 'guarded',
      host: HostModel(
        id: 'host-a',
        workspaceId: 'default',
        label: 'box',
        hostname: 'box.example.com',
        createdAt: DateTime(2026),
      ),
    );
  });

  tearDown(() async {
    pool.dispose();
    await db.close();
  });

  Future<List<(String, String?, String)>> rows() async => [
    for (final r in await audit.query()) (r.tool, r.hostId, r.decision),
  ];

  test('close_session is audited', () async {
    await CloseSessionTool(
      sessionPool: pool,
      auditRepository: audit,
    ).execute(ctx, {'sessionId': session.sessionId});

    expect(await rows(), [('close_session', 'host-a', 'allowed')]);
  });

  test('interrupt is audited', () async {
    await InterruptTool(
      sessionPool: pool,
      auditRepository: audit,
    ).execute(ctx, {'sessionId': session.sessionId});

    expect(await rows(), [('interrupt', 'host-a', 'allowed')]);
  });

  test('run_command without a live grant is audited as auto-denied', () async {
    final tool = RunCommandTool(
      sessionPool: pool,
      hostsDao: db.hostsDao,
      grantRepository: McpGrantRepository(db.mcpDao),
      approvalRepository: McpApprovalRepository(db.mcpDao),
      auditRepository: audit,
      policyEngine: PolicyEngine(
        approvals: McpApprovalRepository(db.mcpDao),
        dao: db.mcpDao,
      ),
      approvalCoordinator: ApprovalCoordinator(),
      redactor: const OutputRedactor(),
    );

    await expectLater(
      tool.execute(ctx, {'sessionId': session.sessionId, 'command': 'ls'}),
      throwsA(
        isA<McpToolException>().having(
          (e) => e.code,
          'code',
          McpErrorCode.hostAccessRequired,
        ),
      ),
    );

    expect(await rows(), [('run_command', 'host-a', 'auto_denied')]);
  });

  test('run_command audits the agent description, secrets masked', () async {
    final tool = RunCommandTool(
      sessionPool: pool,
      hostsDao: db.hostsDao,
      grantRepository: McpGrantRepository(db.mcpDao),
      approvalRepository: McpApprovalRepository(db.mcpDao),
      auditRepository: audit,
      policyEngine: PolicyEngine(
        approvals: McpApprovalRepository(db.mcpDao),
        dao: db.mcpDao,
      ),
      approvalCoordinator: ApprovalCoordinator(),
      redactor: const OutputRedactor(),
    );
    final token = 'ghp_${'a' * 36}';

    await expectLater(
      tool.execute(ctx, {
        'sessionId': session.sessionId,
        'command': 'ls',
        'description': 'List files\nwith $token',
      }),
      throwsA(isA<McpToolException>()),
    );

    final args = (await audit.query()).single.argsJson;
    expect(args, contains('List files with'));
    expect(args, isNot(contains(token)));
  });

  test(
    'open_session reports the mode the host max allows, not the grant\'s',
    () async {
      await db.workspacesDao.insertWorkspace(
        WorkspacesCompanion.insert(
          id: 'default',
          name: 'Default',
          createdAt: DateTime(2026),
        ),
      );
      await db.hostsDao.insertHost(
        HostsCompanion.insert(
          id: 'host-a',
          workspaceId: 'default',
          label: 'box',
          hostname: 'box.example.com',
          createdAt: DateTime(2026),
          mcpDefaultMode: const Value('readonly'),
        ),
      );
      await db.mcpDao.insertClient(
        McpClientsCompanion.insert(
          id: ctx.clientId,
          workspaceId: 'default',
          name: ctx.clientName,
          tokenHash: 'hash',
          createdAt: DateTime(2026),
        ),
      );
      final grants = McpGrantRepository(db.mcpDao);
      await grants.grant(
        clientId: ctx.clientId,
        hostId: 'host-a',
        mode: McpAccessMode.autonomous,
      );

      final result =
          await OpenSessionTool(
                sessionPool: pool,
                hostsRepository: HostsRepository(hostsDao: db.hostsDao),
                hostsDao: db.hostsDao,
                grantRepository: grants,
                approvalRepository: McpApprovalRepository(db.mcpDao),
                auditRepository: audit,
                policyEngine: PolicyEngine(
                  approvals: McpApprovalRepository(db.mcpDao),
                  dao: db.mcpDao,
                ),
                approvalCoordinator: ApprovalCoordinator(),
              ).execute(ctx, {'hostId': 'host-a'})
              as Map<String, Object?>;

      expect(result['mode'], 'readonly');
    },
  );

  test('an undecryptable credential reaches the agent without its error '
      'text', () async {
    final connector = McpHostConnector(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      vaultRepository: _BrokenVault(),
      knownHostsDao: db.knownHostsDao,
    );

    await expectLater(
      connector.connect(
        HostModel(
          id: 'host-a',
          workspaceId: 'default',
          label: 'box',
          hostname: 'box.example.com',
          identityId: 'identity-1',
          createdAt: DateTime(2026),
        ),
      ),
      throwsA(
        isA<McpToolException>()
            .having((e) => e.message, 'message', contains('StateError'))
            .having((e) => e.message, 'message', isNot(contains('root@'))),
      ),
    );
  });

  group('agentDescription', () {
    final reader = _Reader();
    String? read(Object? value) =>
        reader.agentDescription({'description': value});

    test('absent or blank is null', () {
      expect(read(null), isNull);
      expect(read(' \n\t '), isNull);
    });

    test('line breaks, controls and bidi marks become one space', () {
      expect(read('a\nb\u202Ec\u200Bd\x07e'), 'a b c d e');
    });

    test('is cut to the limit with an ellipsis', () {
      final cut = read('x' * 500)!;
      expect(cut.length, maxAgentDescriptionChars);
      expect(cut, endsWith('…'));
    });
  });
}

class _Reader with McpArgReaders {}
