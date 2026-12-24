@TestOn('mac-os || linux')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/network/ssh_session_manager.dart';
import 'package:shellvibe/features/hosts/domain/models/host_model.dart';
import 'package:shellvibe/features/mcp/data/mcp_host_connector.dart';
import 'package:shellvibe/features/snippets/data/services/ssh_remote_command_session_factory.dart';
import 'package:shellvibe/features/snippets/domain/models/runbook_model.dart';
import 'package:shellvibe/features/snippets/domain/models/runbook_step_model.dart';
import 'package:shellvibe/features/snippets/domain/services/runbook_executor.dart';
import 'package:shellvibe/features/snippets/domain/services/runbook_run_service.dart';

/// An [SSHSession] over a real local `/bin/sh`.
class _ShSession implements SSHSession {
  _ShSession(this.process, this.host, this.log) {
    _done = process.exitCode.then((code) {
      // dartssh2 has no exit code for a shell a signal ended.
      exitCode = code < 0 ? null : code;
      closed = true;
    });
    unawaited(process.stdin.done.catchError((Object _) {}));
  }

  final Process process;
  final String host;
  final List<String> log;
  bool closed = false;
  late final Future<void> _done;

  @override
  int? exitCode;

  @override
  Stream<Uint8List> get stdout => process.stdout.map(Uint8List.fromList);

  @override
  Stream<Uint8List> get stderr => process.stderr.map(Uint8List.fromList);

  @override
  Future<void> get done => _done;

  @override
  void write(Uint8List data) {
    if (!closed) process.stdin.add(data);
  }

  @override
  void kill(SSHSignal signal) =>
      log.add(closed ? 'late signal $host' : 'signal $host');

  @override
  void close() {
    log.add('close $host');
    closed = true;
    process.kill();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ShManager implements SSHSessionManager {
  _ShManager(this.host, this.log);

  final String host;
  final List<String> log;

  @override
  Future<SSHSession> openExec(String command) async =>
      _ShSession(await Process.start('/bin/sh', const []), host, log);

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ShConnector implements McpHostConnector {
  final List<String> log = [];

  @override
  Future<McpConnection> connect(HostModel host) async =>
      McpConnection(target: _ShManager(host.id, log), jumpManagers: const []);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

HostModel _host(String id) => HostModel(
  id: id,
  workspaceId: 'w',
  label: id,
  hostname: id,
  createdAt: DateTime(2026),
);

RunbookStepModel _step(
  int order,
  String command, {
  StepFailurePolicy onFailure = StepFailurePolicy.stop,
  int retries = 0,
  int timeoutSeconds = 30,
}) => RunbookStepModel(
  id: 's$order',
  runbookId: 'rb',
  stepOrder: order,
  command: command,
  onFailure: onFailure,
  retries: retries,
  timeoutSeconds: timeoutSeconds,
);

RunbookModel _runbook(List<RunbookStepModel> steps) => RunbookModel(
  id: 'rb',
  workspaceId: 'w',
  title: 'rb',
  createdAt: DateTime(2026),
  steps: steps,
);

void main() {
  late _ShConnector connector;
  late RunbookRunService service;

  setUp(() {
    connector = _ShConnector();
    service = RunbookRunService(
      sessionFactory: SshRemoteCommandSessionFactory(connector: connector),
      executor: const RunbookExecutor(retryDelay: Duration.zero),
    );
  });

  Future<HostRunResult> run(List<RunbookStepModel> steps) async =>
      (await service.start(_runbook(steps), [_host('h1')]).result).single;

  // What the last step would have done with the variable gone.
  const danger = r'echo "would run: rm -rf $REL/tmp"';

  group('a step that ends the shell keeps its result, and nothing runs in the '
      'fresh one', () {
    for (final (name, command, exitCode) in [
      ('exit 0', 'echo restarted; exit 0', 0),
      ('exec', 'exec echo restarted', 0),
      ('set -e', 'echo restarted; set -e; false', 1),
      (r'kill $$', r'echo restarted; kill -9 $$', null),
    ]) {
      test(name, () async {
        final result = await run([
          _step(1, 'REL=/srv/app/r42; export REL'),
          _step(2, command, onFailure: StepFailurePolicy.continueRun),
          _step(3, danger, onFailure: StepFailurePolicy.continueRun),
          _step(4, danger),
        ]);

        final steps = result.execution!.stepResults;
        expect(steps, hasLength(4));
        expect(steps[1].exitCode, exitCode);
        expect(steps[1].success, exitCode == 0);
        if (exitCode != null) expect(steps[1].output, contains('restarted'));
        for (final step in steps.skip(2)) {
          expect(step.success, isFalse);
          expect(step.output, isEmpty);
          expect(step.errorMessage, contains('Not run'));
          expect(step.errorMessage, contains('ended the shell'));
        }
        expect(result.status, RunHostStatus.failed);
      });
    }

    test('a shell that dies while an approval step waits', () async {
      final waiting = Completer<void>();
      final handle = service.start(
        _runbook([
          _step(
            1,
            r'REL=/srv/app/r42; (sleep 0.1; kill -9 $$) >/dev/null 2>&1 &',
          ),
          const RunbookStepModel(
            id: 'gate',
            runbookId: 'rb',
            stepOrder: 2,
            command: 'Go on?',
            kind: StepKind.approval,
          ),
          _step(3, danger),
        ]),
        [_host('h1')],
        onEvent: (event) {
          if (event is StepStatusEvent &&
              event.status == RunStepStatus.waiting) {
            waiting.complete();
          }
        },
      );
      await waiting.future;
      await Future<void>.delayed(const Duration(milliseconds: 600));
      handle.approve('gate');

      final last = (await handle.result).single.execution!.stepResults.last;
      expect(last.output, isEmpty);
      expect(last.errorMessage, contains('Not run'));
    });
  });

  test('a last step may end the shell', () async {
    final result = await run([_step(1, 'true'), _step(2, 'echo ok; exit 0')]);
    expect(result.status, RunHostStatus.succeeded);
  });

  test('a subshell keeps the shell and its variables', () async {
    final result = await run([
      _step(1, 'REL=/srv/app/r42; export REL'),
      _step(2, '(exit 0)'),
      _step(3, danger),
    ]);
    expect(result.status, RunHostStatus.succeeded);
    expect(
      result.execution!.stepResults.last.output,
      contains('rm -rf /srv/app/r42/tmp'),
    );
  });

  test('a first step that exits is still retried: no earlier state is '
      'lost', () async {
    final dir = Directory.systemTemp.createTempSync('sv_retry');
    addTearDown(() => dir.deleteSync(recursive: true));
    final marker = '${dir.path}/marker';
    final result = await run([
      _step(
        1,
        '[ -e $marker ] && echo up || { touch $marker; echo down; exit 1; }',
        retries: 2,
      ),
    ]);
    final step = result.execution!.stepResults.single;
    expect(step.success, isTrue);
    expect(step.attempts, 2);
    expect(step.output, contains('up'));
  });

  test('a later step that exits is not retried, and keeps what it '
      'said', () async {
    final result = await run([
      _step(1, 'REL=/srv/app/r42'),
      _step(2, r'echo "checking $REL"; exit 3', retries: 5),
    ]);
    final step = result.execution!.stepResults.last;
    expect(step.success, isFalse);
    expect(step.exitCode, 3);
    expect(step.output, contains('checking /srv/app/r42'));
    expect(step.errorMessage, contains('Exit code 3'));
    expect(step.errorMessage, contains('Not run'));
    expect(step.attempts, 1);
  });

  test('stopping a parallel run signals every host before closing '
      'any', () async {
    final running = <String>{};
    final handle = service.start(
      _runbook([_step(1, 'sleep 5')]),
      [_host('h1'), _host('h2'), _host('h3')],
      onEvent: (event) {
        if (event is StepStatusEvent && event.status == RunStepStatus.running) {
          running.add(event.hostId);
        }
      },
    );
    while (running.length < 3) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    connector.log.clear();

    await handle.cancel();
    await handle.result;

    // In whatever order the shells happened to open.
    expect(
      connector.log.take(3),
      unorderedEquals(['signal h1', 'signal h2', 'signal h3']),
    );
    expect(connector.log.where((l) => l.startsWith('late')), isEmpty);
  });
}
