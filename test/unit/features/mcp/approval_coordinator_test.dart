import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_models.dart';
import 'package:shellvibe/features/mcp/domain/services/approval_coordinator.dart';

CommandApprovalRequest _commandRequest({
  bool canRemember = true,
  String clientId = 'client-1',
}) {
  return CommandApprovalRequest(
    clientId: clientId,
    clientName: 'Claude Desktop',
    hostId: 'host-1',
    hostLabel: 'prod-web-01',
    command: 'rm -rf ./logs/*.gz',
    cwd: '/var/log',
    category: RiskCategory.destructiveFs,
    canRemember: canRemember,
  );
}

HostAccessRequest _hostAccessRequest() {
  return const HostAccessRequest(
    clientId: 'client-1',
    clientName: 'Claude Desktop',
    workspaceId: 'default',
    reason: 'Investigating a disk-full alert',
    candidates: [
      HostAccessCandidate(
        hostId: 'host-1',
        label: 'prod-web-01',
        suggestedMode: McpAccessMode.readonly,
        maxMode: McpAccessMode.guarded,
      ),
      HostAccessCandidate(
        hostId: 'host-2',
        label: 'staging-api',
        suggestedMode: McpAccessMode.guarded,
        maxMode: McpAccessMode.guarded,
      ),
    ],
  );
}

void main() {
  late ApprovalCoordinator coordinator;

  setUp(() => coordinator = ApprovalCoordinator());
  tearDown(() => coordinator.dispose());

  group('fail-closed timeouts', () {
    test('an unanswered command approval resolves as denied', () async {
      final future = coordinator.requestCommandApproval(
        _commandRequest(),
        timeout: const Duration(milliseconds: 40),
      );

      final decision = await future;
      expect(decision.approved, isFalse);
    });

    test('an unanswered host-access request denies every candidate with reason '
        'timeout', () async {
      final request = _hostAccessRequest();
      final result = await coordinator.requestHostAccess(
        request,
        timeout: const Duration(milliseconds: 40),
      );

      expect(result.granted, isEmpty);
      expect(result.denied.length, request.candidates.length);
      expect(result.denied.map((d) => d.reason).toSet(), {'timeout'});
      expect(result.denied.map((d) => d.hostId).toSet(), {'host-1', 'host-2'});
    });

    // Each kind: (start a request, read back its one pending (id, expiresAt)).
    const window = Duration(milliseconds: 200);
    final kinds =
        <String, (Future<Object?> Function(), (String, DateTime) Function())>{
          'command': (
            () => coordinator.requestCommandApproval(
              _commandRequest(),
              timeout: window,
            ),
            () {
              final p = coordinator.currentCommands.single;
              return (p.id, p.expiresAt);
            },
          ),
          'host access': (
            () => coordinator.requestHostAccess(
              _hostAccessRequest(),
              timeout: window,
            ),
            () {
              final p = coordinator.currentHostAccess.single;
              return (p.id, p.expiresAt);
            },
          ),
          'runbook': (
            () => coordinator.requestRunbookApproval(
              const RunbookApprovalRequest(
                clientId: 'client-1',
                clientName: 'Claude Desktop',
                runbookTitle: 'Deploy',
                steps: [],
                hosts: [],
                strategyLabel: 'sequential',
              ),
              timeout: window,
            ),
            () {
              final p = coordinator.currentRunbooks.single;
              return (p.id, p.expiresAt);
            },
          ),
          'host add': (
            () => coordinator.requestHostAdd(
              const HostAddRequest(
                clientId: 'client-1',
                clientName: 'Claude Desktop',
                label: 'new',
                hostname: 'new.example.test',
                port: 22,
              ),
              timeout: window,
            ),
            () {
              final p = coordinator.currentHostAdds.single;
              return (p.id, p.expiresAt);
            },
          ),
        };
    for (final MapEntry(key: kind, value: (request, pending))
        in kinds.entries) {
      test('a $kind request shown late gets its full time from then', () async {
        var done = false;
        final future = request().whenComplete(() => done = true);
        final (id, _) = pending();

        // It waited in line behind another prompt for most of its time.
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final deadline = coordinator.restartClock(id);
        expect(deadline, isNotNull);
        expect(pending().$2, deadline);

        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(done, isFalse, reason: 'counted from when it was shown');

        await future;
        expect(coordinator.restartClock(id), isNull);
      });
    }

    test('a timed-out request is dropped from the pending list', () async {
      await coordinator.requestCommandApproval(
        _commandRequest(),
        timeout: const Duration(milliseconds: 40),
      );
      expect(coordinator.currentCommands, isEmpty);
    });
  });

  group('resolveCommand', () {
    test('an approval is returned to the caller with its scope', () async {
      final future = coordinator.requestCommandApproval(_commandRequest());
      final pending = coordinator.currentCommands.single;

      coordinator.resolveCommand(
        pending.id,
        const ApprovalDecision(
          approved: true,
          scope: ApprovalScope.fifteenMinutes,
        ),
      );

      final decision = await future;
      expect(decision.approved, isTrue);
      expect(decision.scope, ApprovalScope.fifteenMinutes);
    });

    test('a scope wider than once is forced down to once when the request may '
        'not be remembered — the coordinator does not trust the UI to have '
        'greyed the option out', () async {
      final future = coordinator.requestCommandApproval(
        _commandRequest(canRemember: false),
      );
      final pending = coordinator.currentCommands.single;

      coordinator.resolveCommand(
        pending.id,
        const ApprovalDecision(approved: true, scope: ApprovalScope.always),
      );

      final decision = await future;
      expect(decision.approved, isTrue, reason: 'the answer still stands');
      expect(decision.scope, ApprovalScope.once);
    });

    test('a refusal is passed through unchanged', () async {
      final future = coordinator.requestCommandApproval(_commandRequest());
      final pending = coordinator.currentCommands.single;

      coordinator.resolveCommand(pending.id, ApprovalDecision.denied);

      final decision = await future;
      expect(decision.approved, isFalse);
    });

    test('resolving an unknown id is a no-op rather than a crash', () {
      expect(
        () => coordinator.resolveCommand('no-such-id', ApprovalDecision.denied),
        returnsNormally,
      );
    });

    test('a second resolve for the same id is ignored', () async {
      final future = coordinator.requestCommandApproval(_commandRequest());
      final pending = coordinator.currentCommands.single;

      coordinator.resolveCommand(
        pending.id,
        const ApprovalDecision(approved: true),
      );
      // Would throw on a completed Completer if the guard were missing.
      coordinator.resolveCommand(pending.id, ApprovalDecision.denied);

      expect((await future).approved, isTrue);
    });
  });

  group('resolveHostAccess', () {
    test(
      'partial approval grants some candidates and denies the rest',
      () async {
        final future = coordinator.requestHostAccess(_hostAccessRequest());
        final pending = coordinator.currentHostAccess.single;

        coordinator.resolveHostAccess(
          pending.id,
          const HostAccessResult(
            granted: [
              HostAccessGrant(hostId: 'host-1', mode: McpAccessMode.readonly),
            ],
            denied: [HostAccessDenial(hostId: 'host-2', reason: 'user_denied')],
          ),
        );

        final result = await future;
        expect(result.granted.single.hostId, 'host-1');
        expect(result.granted.single.mode, McpAccessMode.readonly);
        expect(result.denied.single.hostId, 'host-2');
        expect(result.denied.single.reason, 'user_denied');
      },
    );

    test('each granted candidate keeps its own mode', () async {
      final future = coordinator.requestHostAccess(_hostAccessRequest());
      final pending = coordinator.currentHostAccess.single;

      coordinator.resolveHostAccess(
        pending.id,
        const HostAccessResult(
          granted: [
            HostAccessGrant(hostId: 'host-1', mode: McpAccessMode.readonly),
            HostAccessGrant(hostId: 'host-2', mode: McpAccessMode.guarded),
          ],
          denied: [],
        ),
      );

      final byHost = {for (final g in (await future).granted) g.hostId: g.mode};
      expect(byHost, {
        'host-1': McpAccessMode.readonly,
        'host-2': McpAccessMode.guarded,
      });
    });
  });

  group('pending streams', () {
    test('a registered request appears in the pending list', () {
      coordinator.requestCommandApproval(_commandRequest());
      expect(coordinator.currentCommands.length, 1);
      expect(
        coordinator.currentCommands.single.request.command,
        'rm -rf ./logs/*.gz',
      );
    });

    test('expiresAt reflects the requested timeout', () {
      coordinator.requestCommandApproval(
        _commandRequest(),
        timeout: const Duration(seconds: 120),
      );
      final pending = coordinator.currentCommands.single;
      final window = pending.expiresAt.difference(pending.requestedAt);
      expect(window, const Duration(seconds: 120));
    });

    test(
      'the pending stream emits on registration and on resolution',
      () async {
        final seen = <int>[];
        final sub = coordinator.pendingCommands.listen(
          (l) => seen.add(l.length),
        );

        coordinator.requestCommandApproval(_commandRequest());
        await Future<void>.delayed(Duration.zero);
        final id = coordinator.currentCommands.single.id;
        coordinator.resolveCommand(id, ApprovalDecision.denied);
        await Future<void>.delayed(Duration.zero);

        await sub.cancel();
        expect(seen, containsAllInOrder([1, 0]));
      },
    );
  });

  group('cancelAll', () {
    test('resolves every pending command as denied', () async {
      final a = coordinator.requestCommandApproval(_commandRequest());
      final b = coordinator.requestCommandApproval(_commandRequest());

      coordinator.cancelAll();

      expect((await a).approved, isFalse);
      expect((await b).approved, isFalse);
      expect(coordinator.currentCommands, isEmpty);
    });

    test('denies every pending host-access candidate', () async {
      final future = coordinator.requestHostAccess(_hostAccessRequest());

      coordinator.cancelAll();

      final result = await future;
      expect(result.granted, isEmpty);
      expect(result.denied.length, 2);
      expect(result.denied.map((d) => d.reason).toSet(), {'cancelled'});
    });
  });

  test('cancelForClient refuses only that client\'s prompts', () async {
    final mine = coordinator.requestCommandApproval(_commandRequest());
    final access = coordinator.requestHostAccess(_hostAccessRequest());
    coordinator.requestCommandApproval(_commandRequest(clientId: 'client-2'));

    coordinator.cancelForClient('client-1');

    expect((await mine).approved, isFalse);
    expect((await access).granted, isEmpty);
    expect(coordinator.currentHostAccess, isEmpty);
    expect(coordinator.currentCommands.map((c) => c.request.clientId), [
      'client-2',
    ]);
  });

  group('a cancelled call', () {
    late McpCancellation cancellation;
    setUp(() => cancellation = McpCancellation());

    Map<String, Future<bool> Function()> requests() => {
      'command': () async => (await coordinator.requestCommandApproval(
        CommandApprovalRequest(
          clientId: 'c',
          clientName: 'n',
          hostId: 'h',
          hostLabel: 'l',
          command: 'rm x',
          cwd: '/',
          category: RiskCategory.destructiveFs,
          canRemember: true,
          cancellation: cancellation,
        ),
      )).approved,
      'runbook': () async => (await coordinator.requestRunbookApproval(
        RunbookApprovalRequest(
          clientId: 'c',
          clientName: 'n',
          runbookTitle: 't',
          steps: const [],
          hosts: const [],
          strategyLabel: 's',
          cancellation: cancellation,
        ),
      )).approved,
      'host add': () async => (await coordinator.requestHostAdd(
        HostAddRequest(
          clientId: 'c',
          clientName: 'n',
          label: 'l',
          hostname: 'h',
          port: 22,
          cancellation: cancellation,
        ),
      )).approved,
      'host access': () async {
        final result = await coordinator.requestHostAccess(
          HostAccessRequest(
            clientId: 'c',
            clientName: 'n',
            workspaceId: 'w',
            reason: 'r',
            candidates: _hostAccessRequest().candidates,
            cancellation: cancellation,
          ),
        );
        // Not "user_denied", which would start a cooldown.
        expect(result.denied.map((d) => d.reason).toSet(), {'cancelled'});
        return result.granted.isNotEmpty;
      },
    };

    int pending() =>
        coordinator.currentCommands.length +
        coordinator.currentRunbooks.length +
        coordinator.currentHostAdds.length +
        coordinator.currentHostAccess.length;

    for (final kind in ['command', 'runbook', 'host add', 'host access']) {
      test('refuses its $kind prompt and takes it down', () async {
        final answer = requests()[kind]!();
        expect(pending(), 1);
        cancellation.cancel();
        expect(await answer, isFalse);
        expect(pending(), 0);
      });

      test('never puts a $kind prompt up', () async {
        cancellation.cancel();
        final answer = requests()[kind]!();
        expect(pending(), 0);
        expect(await answer, isFalse);
      });
    }
  });

  test('dispose resolves anything still pending rather than hanging', () async {
    final coordinator = ApprovalCoordinator();
    final future = coordinator.requestCommandApproval(_commandRequest());

    coordinator.dispose();

    expect((await future).approved, isFalse);
  });
}
