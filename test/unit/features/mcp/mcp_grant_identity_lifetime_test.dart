import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:shellvibe/features/mcp/data/mcp_server_controller.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_client_repository.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_grant_repository.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/shared/database/app_database.dart';

/// Lifetimes of "this session" grants and of client identities.
void main() {
  late AppDatabase db;
  late McpGrantRepository grants;
  late McpClientRepository clients;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    grants = McpGrantRepository(db.mcpDao);
    clients = McpClientRepository(db.mcpDao);
    for (final ws in ['ws-a', 'ws-b']) {
      await db.workspacesDao.insertWorkspace(
        WorkspacesCompanion.insert(id: ws, name: ws, createdAt: DateTime(2026)),
      );
    }
    for (final host in ['host-1', 'host-2']) {
      await db.hostsDao.insertHost(
        HostsCompanion.insert(
          id: host,
          workspaceId: 'ws-a',
          label: host,
          hostname: '$host.example.test',
          createdAt: DateTime(2026),
        ),
      );
    }
    await db.mcpDao.insertClient(
      McpClientsCompanion.insert(
        id: 'client-1',
        workspaceId: 'ws-a',
        name: 'Agent',
        tokenHash: 'hash-1',
        createdAt: DateTime(2026),
      ),
    );
  });

  tearDown(() => db.close());

  group('session-scoped grants', () {
    Future<void> grantBoth() async {
      await grants.grant(
        clientId: 'client-1',
        hostId: 'host-1',
        mode: McpAccessMode.readonly,
        connectionScopeId: 'scope-1',
      );
      await grants.grant(
        clientId: 'client-1',
        hostId: 'host-2',
        mode: McpAccessMode.readonly,
      );
    }

    test('end with their connection; always grants stay', () async {
      await grantBoth();
      grants.revokeByConnectionScope('scope-1');

      expect(await grants.effectiveMode('client-1', 'host-1'), isNull);
      expect(
        await grants.effectiveMode('client-1', 'host-2'),
        McpAccessMode.readonly,
      );
    });

    test('belong to the connection that got them', () async {
      await grantBoth();

      expect(
        await grants.effectiveMode(
          'client-1',
          'host-1',
          connectionScopeId: 'scope-2',
        ),
        isNull,
      );
      expect(
        await grants.effectiveMode(
          'client-1',
          'host-1',
          connectionScopeId: 'scope-1',
        ),
        McpAccessMode.readonly,
      );
      final other = await grants.activeGrantsForClient(
        'client-1',
        connectionScopeId: 'scope-2',
      );
      expect(other.map((g) => g.hostId), ['host-2']);
    });

    test('one window granted or refused leaves the other\'s alone', () async {
      Future<McpAccessMode?> held(String scope, String host) =>
          grants.effectiveMode('client-1', host, connectionScopeId: scope);
      for (final host in ['host-1', 'host-2']) {
        await grants.grant(
          clientId: 'client-1',
          hostId: host,
          mode: McpAccessMode.guarded,
          connectionScopeId: 'scope-1',
        );
      }

      await grants.grant(
        clientId: 'client-1',
        hostId: 'host-1',
        mode: McpAccessMode.readonly,
        connectionScopeId: 'scope-2',
      );
      await grants.denyWithCooldown(clientId: 'client-1', hostId: 'host-2');

      expect(await held('scope-1', 'host-1'), McpAccessMode.guarded);
      expect(await held('scope-1', 'host-2'), McpAccessMode.guarded);
      expect(await held('scope-2', 'host-1'), McpAccessMode.readonly);
      expect(await held('scope-2', 'host-2'), isNull);
      expect(await grants.isInCooldown('client-1', 'host-2'), isTrue);
    });

    test('a session upgrade does not use up a lasting grant', () async {
      await grantBoth();
      await grants.grant(
        clientId: 'client-1',
        hostId: 'host-2',
        mode: McpAccessMode.autonomous,
        connectionScopeId: 'scope-1',
      );
      expect(
        await grants.effectiveMode(
          'client-1',
          'host-2',
          connectionScopeId: 'scope-1',
        ),
        McpAccessMode.autonomous,
      );
      // The panel lists a host once, at what any window can do there.
      expect(
        (await grants.activeGrantsForClient(
          'client-1',
        )).map((g) => (g.hostId, g.mode)),
        unorderedEquals([('host-1', 'readonly'), ('host-2', 'autonomous')]),
      );

      grants.revokeByConnectionScope('scope-1');
      expect(
        await grants.effectiveMode('client-1', 'host-2'),
        McpAccessMode.readonly,
      );
    });

    for (final (name, revoke) in <(String, Future<void> Function())>[
      (
        'revoking the host',
        () => grants.revoke(clientId: 'client-1', hostId: 'host-1'),
      ),
      ('suspending the client', () => grants.revokeAllForClient('client-1')),
      ('the panic button', () => grants.revokeEverything()),
    ]) {
      test('$name ends them in every window', () async {
        await grantBoth();
        await revoke();
        expect(await grants.effectiveMode('client-1', 'host-1'), isNull);
      });
    }

    test('all end when the server starts again', () async {
      await grantBoth();
      await grants.revokeSessionScoped();

      expect(await grants.effectiveMode('client-1', 'host-1'), isNull);
      expect(
        await grants.effectiveMode('client-1', 'host-2'),
        McpAccessMode.readonly,
      );
    });
  });

  group('client identity', () {
    test(
      'a revoked token is recognised as revoked, an unknown one is not',
      () async {
        final (id, token) = await clients.createClient(
          workspaceId: 'ws-a',
          name: 'Agent 2',
        );
        expect(await clients.isRevoked(token), isFalse);

        await clients.revokeClient(id);
        expect(await clients.isRevoked(token), isTrue);
        expect(await clients.isRevoked('not-a-token'), isFalse);
      },
    );

    group('the system token issued on every server start', () {
      const name = McpServerController.systemClientName;

      test('keeps the row, so grants survive a restart', () async {
        final first = await clients.issueSystemToken(
          workspaceId: 'ws-a',
          name: name,
        );
        final id = (await clients.authenticate(first))!.id;
        await grants.grant(
          clientId: id,
          hostId: 'host-1',
          mode: McpAccessMode.guarded,
        );

        final second = await clients.issueSystemToken(
          workspaceId: 'ws-a',
          name: name,
        );

        expect(second, isNot(first));
        expect(await clients.authenticate(first), isNull);
        final row = (await clients.authenticate(second))!;
        expect(row.id, id);
        expect(row.expiresAt, isNull, reason: 'rotated, never expired');
        expect(await grants.effectiveMode(id, 'host-1'), McpAccessMode.guarded);
      });

      test('keeps a suspension until it is reinstated', () async {
        final token = await clients.issueSystemToken(
          workspaceId: 'ws-a',
          name: name,
        );
        await clients.revokeClient((await clients.authenticate(token))!.id);

        final restarted = await clients.issueSystemToken(
          workspaceId: 'ws-a',
          name: name,
        );
        expect(await clients.authenticate(restarted), isNull);
        expect(await clients.isRevoked(restarted), isTrue);

        final reinstated = await clients.issueSystemToken(
          workspaceId: 'ws-a',
          name: name,
          reinstate: true,
        );
        expect(await clients.authenticate(reinstated), isNotNull);
      });

      test('kills the token of the workspace it no longer serves', () async {
        final old = await clients.issueSystemToken(
          workspaceId: 'ws-a',
          name: name,
        );
        await clients.issueSystemToken(workspaceId: 'ws-b', name: name);

        expect(await clients.authenticate(old), isNull);
        expect(
          (await clients.listClientsNamed(name)).map((c) => c.workspaceId),
          unorderedEquals(['ws-a', 'ws-b']),
        );
      });
    });

    test('system client rows are found in every workspace', () async {
      for (final ws in ['ws-a', 'ws-b']) {
        await clients.createClient(
          workspaceId: ws,
          name: McpServerController.systemClientName,
        );
      }

      final rows = await clients.listClientsNamed(
        McpServerController.systemClientName,
      );
      expect(rows.map((c) => c.workspaceId), unorderedEquals(['ws-a', 'ws-b']));
    });
  });
}
