import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/features/hosts/data/repositories/hosts_repository.dart';
import 'package:shellvibe/features/mcp/data/mcp_host_connector.dart';
import 'package:shellvibe/features/mcp/data/mcp_session_pool.dart';
import 'package:shellvibe/core/mcp/mcp_errors.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_approval_repository.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_audit_repository.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_grant_repository.dart';
import 'package:shellvibe/features/mcp/data/tools/discovery_tools.dart';
import 'package:shellvibe/features/mcp/data/tools/mcp_tool_handler.dart';
import 'package:shellvibe/features/mcp/data/tools/session_tools.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_models.dart';
import 'package:shellvibe/features/mcp/domain/services/approval_coordinator.dart';
import 'package:shellvibe/features/mcp/domain/services/policy_engine.dart';
import 'package:shellvibe/shared/database/app_database.dart';

/// Fails every connection attempt.
class _NoConnector implements McpHostConnector {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Denies every candidate, like a Deny click or an unanswered prompt.
class _DenyAll extends ApprovalCoordinator {
  _DenyAll([this.reason = 'timeout']);

  final String reason;

  @override
  Future<HostAccessResult> requestHostAccess(
    HostAccessRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) async => HostAccessResult(
    granted: const [],
    denied: [
      for (final c in request.candidates)
        HostAccessDenial(hostId: c.hostId, reason: reason),
    ],
  );
}

/// Approves every candidate at [mode], whatever the window offered.
class _ApproveAs extends ApprovalCoordinator {
  _ApproveAs(this.mode);

  final McpAccessMode mode;
  final requests = <HostAccessRequest>[];

  @override
  Future<HostAccessResult> requestHostAccess(
    HostAccessRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    requests.add(request);
    return HostAccessResult(
      granted: [
        for (final c in request.candidates)
          HostAccessGrant(hostId: c.hostId, mode: mode),
      ],
      denied: const [],
    );
  }
}

/// Answers every command approval with [approved], recording what it was
/// asked.
class _AnswerCommands extends ApprovalCoordinator {
  _AnswerCommands({required this.approved});

  final bool approved;
  final requests = <CommandApprovalRequest>[];

  @override
  Future<ApprovalDecision> requestCommandApproval(
    CommandApprovalRequest request, {
    Duration timeout = const Duration(seconds: 120),
  }) async {
    requests.add(request);
    return ApprovalDecision(approved: approved);
  }
}

void main() {
  late AppDatabase db;
  late McpGrantRepository grants;
  late McpAuditRepository audit;

  const ctx = McpToolContext(
    clientId: 'client-1',
    clientName: 'Agent',
    workspaceId: 'default',
    connectionScopeId: 'scope-1',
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
    await db.mcpDao.insertClient(
      McpClientsCompanion.insert(
        id: 'client-1',
        workspaceId: 'default',
        name: 'Agent',
        tokenHash: 'hash-1',
        createdAt: DateTime.now(),
      ),
    );
    await db.hostsDao.insertHost(
      HostsCompanion.insert(
        id: 'host-a',
        workspaceId: 'default',
        label: 'host-a',
        hostname: 'a.example.test',
        createdAt: DateTime.now(),
      ),
    );
    grants = McpGrantRepository(db.mcpDao);
    audit = McpAuditRepository(db.mcpDao);
  });

  tearDown(() => db.close());

  Future<Map<String?, String>> auditedDecisions(String tool) async => {
    for (final row in await audit.query())
      if (row.tool == tool) row.hostId: row.decision,
  };

  test('every host in a request is audited with how it was answered', () async {
    final tool = RequestHostAccessTool(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      hostsDao: db.hostsDao,
      grantRepository: grants,
      approvalCoordinator: _ApproveAs(McpAccessMode.readonly),
      auditRepository: audit,
    );

    await tool.execute(ctx, {
      'hostIds': ['host-a', 'ghost'],
      'reason': 'check disk',
    });
    // A repeat is answered from the live grant, without a window.
    await tool.execute(ctx, {
      'hostIds': ['host-a'],
      'reason': 'again',
    });

    final rows = await audit.query();
    expect(
      rows.map((r) => (r.hostId, r.decision)),
      unorderedEquals([
        ('host-a', 'confirmed'),
        ('ghost', 'auto_denied'),
        ('host-a', 'allowed'),
      ]),
    );
    final confirmed = rows.singleWhere((r) => r.decision == 'confirmed');
    expect(confirmed.hostLabel, 'host-a');
    expect(confirmed.argsJson, contains('check disk'));
  });

  test('a denied request is audited as denied', () async {
    final tool = RequestHostAccessTool(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      hostsDao: db.hostsDao,
      grantRepository: grants,
      approvalCoordinator: _DenyAll(),
      auditRepository: audit,
    );

    await tool.execute(ctx, {
      'hostIds': ['host-a'],
      'reason': 'deploy',
    });

    expect(await auditedDecisions('request_host_access'), {'host-a': 'denied'});
  });

  group('open_session', () {
    late McpSessionPool pool;

    setUp(() {
      pool = McpSessionPool(connector: _NoConnector());
      addTearDown(pool.dispose);
    });

    OpenSessionTool openTool([ApprovalCoordinator? coordinator]) =>
        OpenSessionTool(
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
          approvalCoordinator: coordinator ?? _AnswerCommands(approved: false),
        );

    Future<void> grantAt(McpAccessMode mode) async {
      await grants.grant(clientId: 'client-1', hostId: 'host-a', mode: mode);
      await (db.update(db.hosts)..where((h) => h.id.equals('host-a'))).write(
        const HostsCompanion(mcpDefaultMode: Value('autonomous')),
      );
    }

    test('runAs must be a plain user name', () async {
      await grantAt(McpAccessMode.guarded);
      final coordinator = _AnswerCommands(approved: true);

      await expectLater(
        openTool(
          coordinator,
        ).execute(ctx, {'hostId': 'host-a', 'runAs': 'root; rm -rf /'}),
        throwsA(isA<McpToolException>()),
      );
      expect(coordinator.requests, isEmpty);
    });

    test('runAs is refused in readonly mode without asking', () async {
      await grantAt(McpAccessMode.readonly);
      final coordinator = _AnswerCommands(approved: true);

      await expectLater(
        openTool(
          coordinator,
        ).execute(ctx, {'hostId': 'host-a', 'runAs': 'deploy'}),
        throwsA(
          isA<McpToolException>().having(
            (e) => e.code,
            'code',
            McpErrorCode.policyDenied,
          ),
        ),
      );
      expect(coordinator.requests, isEmpty);
      expect(await auditedDecisions('open_session'), {'host-a': 'denied'});
    });

    test('a remembered runAs does not outlive the host being limited to read '
        'only', () async {
      await grantAt(McpAccessMode.guarded);
      await McpApprovalRepository(db.mcpDao).remember(
        clientId: 'client-1',
        hostId: 'host-a',
        cwd: '',
        command: 'sudo -u deploy -s',
        scope: ApprovalScope.always,
      );
      await (db.update(db.hosts)..where((h) => h.id.equals('host-a'))).write(
        const HostsCompanion(mcpDefaultMode: Value('readonly')),
      );

      await expectLater(
        openTool().execute(ctx, {'hostId': 'host-a', 'runAs': 'deploy'}),
        throwsA(
          isA<McpToolException>().having(
            (e) => e.code,
            'code',
            McpErrorCode.policyDenied,
          ),
        ),
      );
    });

    test('runAs asks the user, and a "no" opens nothing', () async {
      await grantAt(McpAccessMode.guarded);
      final coordinator = _AnswerCommands(approved: false);

      await expectLater(
        openTool(
          coordinator,
        ).execute(ctx, {'hostId': 'host-a', 'runAs': 'deploy'}),
        throwsA(
          isA<McpToolException>().having(
            (e) => e.code,
            'code',
            McpErrorCode.policyDenied,
          ),
        ),
      );
      expect(coordinator.requests.single.command, 'sudo -u deploy -s');
      expect(coordinator.requests.single.category, RiskCategory.privilege);
      expect(await auditedDecisions('open_session'), {'host-a': 'denied'});
    });

    test('an approved runAs goes on to connect', () async {
      await grantAt(McpAccessMode.guarded);

      await expectLater(
        openTool(
          _AnswerCommands(approved: true),
        ).execute(ctx, {'hostId': 'host-a', 'runAs': 'deploy'}),
        throwsA(anything),
      );
      // _NoConnector fails the dial: the error row proves it got that far.
      expect(await auditedDecisions('open_session'), {'host-a': 'error'});
    });

    test('a session without a grant is audited as auto-denied', () async {
      await expectLater(
        openTool().execute(ctx, {'hostId': 'host-a'}),
        throwsA(isA<McpToolException>()),
      );

      expect(await auditedDecisions('open_session'), {'host-a': 'auto_denied'});
    });

    test('a session that fails to connect is audited as an error', () async {
      await grants.grant(
        clientId: 'client-1',
        hostId: 'host-a',
        mode: McpAccessMode.readonly,
      );

      await expectLater(
        openTool().execute(ctx, {'hostId': 'host-a'}),
        throwsA(anything),
      );

      expect(await auditedDecisions('open_session'), {'host-a': 'error'});
    });
  });

  test('a lasting answer replaces the session grant it upgrades', () async {
    await (db.update(db.hosts)..where((h) => h.id.equals('host-a'))).write(
      const HostsCompanion(mcpDefaultMode: Value('autonomous')),
    );
    await grants.grant(
      clientId: 'client-1',
      hostId: 'host-a',
      mode: McpAccessMode.readonly,
      connectionScopeId: ctx.connectionScopeId,
    );

    // Not session scoped: _ApproveAs answers "always".
    await RequestHostAccessTool(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      hostsDao: db.hostsDao,
      grantRepository: grants,
      approvalCoordinator: _ApproveAs(McpAccessMode.autonomous),
      auditRepository: audit,
    ).execute(ctx, {
      'hostIds': ['host-a'],
      'reason': 'deploy',
      'requestedMode': 'autonomous',
    });

    expect(
      await grants.effectiveMode(
        'client-1',
        'host-a',
        connectionScopeId: ctx.connectionScopeId,
      ),
      McpAccessMode.autonomous,
    );
  });

  test('a repeat request for a granted host keeps the grant live', () async {
    await grants.grant(
      clientId: 'client-1',
      hostId: 'host-a',
      mode: McpAccessMode.guarded,
    );
    final tool = RequestHostAccessTool(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      hostsDao: db.hostsDao,
      grantRepository: grants,
      approvalCoordinator: _DenyAll(),
      auditRepository: audit,
    );

    final result =
        await tool.execute(ctx, {
              'hostIds': ['host-a'],
              'reason': 'again',
            })
            as Map<String, Object?>;

    expect(await grants.effectiveMode('client-1', 'host-a'), isNotNull);
    expect(result['granted'], [
      {'hostId': 'host-a', 'mode': 'guarded'},
    ]);
    expect(result['denied'], isEmpty);
  });

  for (final (reason, cools) in [
    ('user_denied', true),
    ('timeout', false),
    ('cancelled', false),
  ]) {
    test('a "$reason" denial ${cools ? 'starts' : 'does not start'} a '
        'cooldown', () async {
      final tool = RequestHostAccessTool(
        hostsRepository: HostsRepository(hostsDao: db.hostsDao),
        hostsDao: db.hostsDao,
        grantRepository: grants,
        approvalCoordinator: _DenyAll(reason),
        auditRepository: audit,
      );

      await tool.execute(ctx, {
        'hostIds': ['host-a'],
        'reason': 'check',
      });

      expect(await grants.isInCooldown('client-1', 'host-a'), cools);
    });
  }

  test('nothing is granted above a host\'s max access', () async {
    await (db.update(db.hosts)..where((h) => h.id.equals('host-a'))).write(
      const HostsCompanion(mcpDefaultMode: Value('readonly')),
    );
    final coordinator = _ApproveAs(McpAccessMode.autonomous);
    final tool = RequestHostAccessTool(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      hostsDao: db.hostsDao,
      grantRepository: grants,
      approvalCoordinator: coordinator,
      auditRepository: audit,
    );

    final result =
        await tool.execute(ctx, {
              'hostIds': ['host-a'],
              'reason': 'deploy',
              'requestedMode': 'autonomous',
            })
            as Map<String, Object?>;

    final candidate = coordinator.requests.single.candidates.single;
    expect(candidate.suggestedMode, McpAccessMode.readonly);
    expect(candidate.maxMode, McpAccessMode.readonly);
    expect(result['granted'], [
      {
        'hostId': 'host-a',
        'mode': 'readonly',
        'requestedMode': 'autonomous',
        'reason': 'max_mode',
      },
    ]);
    expect(
      await grants.effectiveMode('client-1', 'host-a'),
      McpAccessMode.readonly,
    );
  });

  group('asking for more than a held grant', () {
    RequestHostAccessTool toolWith(ApprovalCoordinator coordinator) =>
        RequestHostAccessTool(
          hostsRepository: HostsRepository(hostsDao: db.hostsDao),
          hostsDao: db.hostsDao,
          grantRepository: grants,
          approvalCoordinator: coordinator,
          auditRepository: audit,
        );

    Future<Map<String, Object?>> ask(
      ApprovalCoordinator coordinator,
      String? mode,
    ) async =>
        await toolWith(coordinator).execute(ctx, {
              'hostIds': ['host-a'],
              'reason': 'restart the app',
              'requestedMode': ?mode,
            })
            as Map<String, Object?>;

    setUp(
      () => grants.grant(
        clientId: 'client-1',
        hostId: 'host-a',
        mode: McpAccessMode.readonly,
      ),
    );

    test('opens the window and raises the grant when approved', () async {
      final coordinator = _ApproveAs(McpAccessMode.guarded);

      final result = await ask(coordinator, 'guarded');

      expect(
        coordinator.requests.single.candidates.single.suggestedMode,
        McpAccessMode.guarded,
      );
      expect(result['granted'], [
        {'hostId': 'host-a', 'mode': 'guarded'},
      ]);
      expect(
        await grants.effectiveMode('client-1', 'host-a'),
        McpAccessMode.guarded,
      );
    });

    for (final reason in ['user_denied', 'timeout', 'cancelled']) {
      test('keeps the held grant, live, when "$reason"', () async {
        final result = await ask(_DenyAll(reason), 'guarded');

        expect(result['granted'], [
          {
            'hostId': 'host-a',
            'mode': 'readonly',
            'requestedMode': 'guarded',
            'reason': reason,
          },
        ]);
        expect(result['denied'], isEmpty);
        expect(
          await grants.effectiveMode('client-1', 'host-a'),
          McpAccessMode.readonly,
        );
        expect(await grants.isInCooldown('client-1', 'host-a'), isFalse);
        expect(await auditedDecisions('request_host_access'), {
          'host-a': 'denied',
        });
      });
    }

    test('without a mode, or with a lower one, no window opens and nothing '
        'is lowered', () async {
      await grants.grant(
        clientId: 'client-1',
        hostId: 'host-a',
        mode: McpAccessMode.guarded,
      );
      final coordinator = _ApproveAs(McpAccessMode.readonly);

      for (final mode in [null, 'readonly', 'guarded']) {
        final result = await ask(coordinator, mode);
        expect(result['granted'], [
          {'hostId': 'host-a', 'mode': 'guarded'},
        ]);
      }
      expect(coordinator.requests, isEmpty);
    });

    test('above the host\'s max access, says so without a window', () async {
      await (db.update(db.hosts)..where((h) => h.id.equals('host-a'))).write(
        const HostsCompanion(mcpDefaultMode: Value('readonly')),
      );
      final coordinator = _ApproveAs(McpAccessMode.autonomous);

      final result = await ask(coordinator, 'guarded');

      expect(coordinator.requests, isEmpty);
      expect(result['granted'], [
        {
          'hostId': 'host-a',
          'mode': 'readonly',
          'requestedMode': 'guarded',
          'reason': 'max_mode',
        },
      ]);
    });
  });

  test('a mode the user lowers in the window is reported as lowered', () async {
    final tool = RequestHostAccessTool(
      hostsRepository: HostsRepository(hostsDao: db.hostsDao),
      hostsDao: db.hostsDao,
      grantRepository: grants,
      approvalCoordinator: _ApproveAs(McpAccessMode.readonly),
      auditRepository: audit,
    );

    final result =
        await tool.execute(ctx, {
              'hostIds': ['host-a'],
              'reason': 'deploy',
              'requestedMode': 'guarded',
            })
            as Map<String, Object?>;

    expect(result['granted'], [
      {
        'hostId': 'host-a',
        'mode': 'readonly',
        'requestedMode': 'guarded',
        'reason': 'user_lowered',
      },
    ]);
  });
}
