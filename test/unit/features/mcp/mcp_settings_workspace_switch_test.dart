import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/features/mcp/data/mcp_host_connector.dart';
import 'package:shellvibe/features/mcp/data/mcp_providers.dart';
import 'package:shellvibe/features/mcp/data/mcp_server_controller.dart';
import 'package:shellvibe/features/mcp/data/mcp_session_pool.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_audit_repository.dart';
import 'package:shellvibe/features/mcp/data/repositories/mcp_client_repository.dart';
import 'package:shellvibe/features/mcp/data/tools/mcp_tool_registry.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/presentation/notifiers/mcp_settings_notifier.dart';
import 'package:shellvibe/features/workspaces/domain/models/workspace_model.dart';
import 'package:shellvibe/features/workspaces/presentation/providers/workspace_provider.dart';
import 'package:shellvibe/shared/database/app_database.dart';
import 'package:shellvibe/shared/database/daos/mcp_dao.dart';
import 'package:shellvibe/shared/providers/database_providers.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

/// Switching workspaces under a running server must move the bridge to the
/// new workspace: otherwise a restarted agent keeps seeing the old one's
/// hosts until the server itself is restarted.
void main() {
  late ProviderContainer container;
  late _FakeController controller;
  late AppDatabase db;

  Future<void> boot(Map<String, String> stored) async {
    controller = _FakeController(
      () => container.read(activeWorkspaceIdProvider),
    );
    final pool = McpSessionPool(connector: _NoConnector());
    addTearDown(pool.dispose);
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        workspacesProvider.overrideWith(
          (ref) async => [
            for (final id in ['a', 'b'])
              WorkspaceModel(id: id, name: id, createdAt: DateTime(2026)),
          ],
        ),
        secureStorageServiceProvider.overrideWithValue(_MemoryStorage(stored)),
        mcpServerControllerProvider.overrideWithValue(controller),
        mcpSessionPoolProvider.overrideWithValue(pool),
        activeWorkspaceIdProvider.overrideWith(_Workspace.new),
      ],
    );
    addTearDown(container.dispose);
    container.listen(mcpSettingsProvider, (_, _) {});
    await settle();
  }

  Future<void> switchTo(String id) async {
    container.read(activeWorkspaceIdProvider.notifier).state = id;
    await settle();
  }

  test('restarts the server for the new workspace', () async {
    await boot({
      'mcp_settings_a': '{"masterEnabled":true}',
      'mcp_settings_b': '{"masterEnabled":true}',
    });
    expect(controller.workspaceId, 'a');

    await switchTo('b');
    expect(controller.workspaceId, 'b');
    expect(controller.stops, 1);
  });

  test('panic keeps AI access off in every workspace', () async {
    final stored = {
      'mcp_settings_a': '{"masterEnabled":true}',
      'mcp_settings_b': '{"masterEnabled":true}',
    };
    await boot(stored);
    expect(controller.isRunning, isTrue);

    await container.read(mcpSettingsProvider.notifier).panic();
    await settle();
    await switchTo('b');

    expect(controller.isRunning, isFalse);
    expect(stored['mcp_settings_b'], contains('"masterEnabled":false'));
  });

  test('panic stops the server before it revokes, and revokes even if that '
      'fails', () async {
    await boot({'mcp_settings_a': '{"masterEnabled":true}'});
    await db.workspacesDao.insertWorkspace(
      WorkspacesCompanion.insert(id: 'a', name: 'a', createdAt: DateTime(2026)),
    );
    await db.mcpDao.insertClient(
      McpClientsCompanion.insert(
        id: 'client-a',
        workspaceId: 'a',
        name: 'Agent',
        tokenHash: 'hash-a',
        createdAt: DateTime(2026),
      ),
    );
    Future<bool> revoked() async =>
        (await db.mcpDao.getClientById('client-a'))!.revokedAt != null;
    bool? revokedAtStop;
    controller.onStop = () async {
      revokedAtStop = await revoked();
      throw StateError('endpoint file');
    };

    await expectLater(
      container.read(mcpSettingsProvider.notifier).panic(),
      throwsStateError,
    );
    controller.onStop = null;

    expect(revokedAtStop, isFalse);
    expect(await revoked(), isTrue);
  });

  test('panic leaves an audit row for every client it revokes', () async {
    await boot({'mcp_settings_a': '{"masterEnabled":true}'});
    await db.workspacesDao.insertWorkspace(
      WorkspacesCompanion.insert(id: 'b', name: 'b', createdAt: DateTime(2026)),
    );
    await db.mcpDao.insertClient(
      McpClientsCompanion.insert(
        id: 'client-b',
        workspaceId: 'b',
        name: 'Agent',
        tokenHash: 'hash-b',
        createdAt: DateTime(2026),
      ),
    );

    await container.read(mcpSettingsProvider.notifier).panic();

    final rows = await McpAuditRepository(db.mcpDao).query();
    expect(rows.map((r) => (r.tool, r.clientId, r.workspaceId, r.decision)), [
      ('panic', 'client-b', 'b', 'denied'),
    ]);
  });

  test(
    'a switched-off tool group is stored once for every workspace',
    () async {
      final stored = <String, String>{};
      await boot(stored);
      final switches = container.read(mcpToolSwitchesProvider);

      await container
          .read(mcpSettingsProvider.notifier)
          .setToolGroupEnabled(McpToolGroup.fileTransfer, false);
      expect(switches.disabled, {McpToolGroup.fileTransfer});
      expect(stored['mcp_disabled_tool_groups'], '["fileTransfer"]');

      // Another workspace shows and enforces the same switches.
      await switchTo('b');
      expect(container.read(mcpSettingsProvider).value!.disabledToolGroups, {
        McpToolGroup.fileTransfer,
      });
      expect(switches.disabled, {McpToolGroup.fileTransfer});

      await container
          .read(mcpSettingsProvider.notifier)
          .setToolGroupEnabled(McpToolGroup.fileTransfer, true);
      expect(switches.disabled, isEmpty);
      expect(stored['mcp_disabled_tool_groups'], '[]');
    },
  );

  test('two quick setting changes both stay', () async {
    final stored = <String, String>{};
    await boot(stored);
    final notifier = container.read(mcpSettingsProvider.notifier);

    await Future.wait([
      notifier.setToolGroupEnabled(McpToolGroup.fileTransfer, false),
      notifier.setToolGroupEnabled(McpToolGroup.addHost, false),
      notifier.setDefaultCommandTimeoutSeconds(90),
      notifier.setSessionIdleTimeoutMinutes(5),
      notifier.setMasterEnabled(true),
    ]);

    const off = {McpToolGroup.fileTransfer, McpToolGroup.addHost};
    final state = container.read(mcpSettingsProvider).value!;
    expect(state.disabledToolGroups, off);
    expect(state.defaultCommandTimeoutSeconds, 90);
    expect(state.sessionIdleTimeoutMinutes, 5);
    expect(state.masterEnabled, isTrue);
    expect(container.read(mcpToolSwitchesProvider).disabled, off);
    expect(
      stored['mcp_disabled_tool_groups'],
      allOf(contains('fileTransfer'), contains('addHost')),
    );
    expect(
      stored['mcp_settings_a'],
      allOf(
        contains('"defaultCommandTimeoutSeconds":90'),
        contains('"sessionIdleTimeoutMinutes":5'),
        contains('"masterEnabled":true'),
      ),
    );
  });

  test('switched-off tool groups are applied at launch', () async {
    await boot({'mcp_disabled_tool_groups': '["addHost","noSuchGroup"]'});
    expect(container.read(mcpToolSwitchesProvider).disabled, {
      McpToolGroup.addHost,
    });
  });

  test('stops the server when the new workspace has AI access off', () async {
    await boot({'mcp_settings_a': '{"masterEnabled":true}'});
    expect(controller.isRunning, isTrue);

    await switchTo('b');
    expect(controller.isRunning, isFalse);
  });
}

Future<void> settle() async {
  for (var i = 0; i < 5; i++) {
    await pumpEventQueue();
  }
}

class _Workspace extends ActiveWorkspaceIdNotifier {
  @override
  String build() => 'a';
}

class _FakeController extends McpServerController {
  _FakeController(String Function() active)
    : super(
        transportFactory:
            ({
              required onRequest,
              required onNotification,
              required authenticate,
            }) => throw UnimplementedError(),
        clients: McpClientRepository(_NoDao()),
        onRequest: (_, _, _) async => null,
        isVaultAvailable: () => true,
        activeWorkspaceId: active,
      );

  String? _bound;
  int stops = 0;
  Future<void> Function()? onStop;

  @override
  bool get isRunning => _bound != null;

  @override
  String? get workspaceId => _bound;

  @override
  int? get port => isRunning ? 7433 : null;

  @override
  Future<void> start({bool reinstate = false}) async =>
      _bound = activeWorkspaceId();

  @override
  Future<void> stop() async {
    if (_bound != null) stops++;
    _bound = null;
    await onStop?.call();
  }
}

class _NoDao implements McpDao {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoConnector implements McpHostConnector {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _MemoryStorage extends SecureStorageService {
  final Map<String, String> values;

  _MemoryStorage(this.values) : super(storage: const FlutterSecureStorage());

  @override
  Future<String?> read({required String key}) async => values[key];

  @override
  Future<void> write({required String key, required String value}) async {
    values[key] = value;
  }
}
