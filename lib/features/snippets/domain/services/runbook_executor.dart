import 'dart:async';

import '../models/runbook_model.dart';
import '../models/runbook_step_model.dart';
import 'remote_command_session.dart';
import 'runbook_run_service.dart';
import 'snippet_variable_parser.dart';

/// One try at a step; the last one decides the step.
class StepAttempt {
  final bool success;
  final int? exitCode;
  final String output;
  final String? errorMessage;

  /// The command was refused without running: the shell is gone.
  final bool shellLost;

  const StepAttempt({
    required this.success,
    this.exitCode,
    required this.output,
    this.errorMessage,
    this.shellLost = false,
  });
}

/// Result of executing a single runbook step: the fields of the attempt that
/// decided it.
class RunbookStepResult {
  final RunbookStepModel step;
  final bool success;
  final int? exitCode;
  final String output;
  final String? errorMessage;

  /// The command as sent, after `${INPUT:...}` substitution.
  final String command;

  /// Attempts made: 1 plus the retries that were used.
  final int attempts;

  /// Wall time across every attempt and the waits between them.
  final int? durationMs;

  /// Only the tail of the output was kept (history storage caps it).
  final bool outputTruncated;

  const RunbookStepResult({
    required this.step,
    required this.success,
    this.exitCode,
    required this.output,
    this.errorMessage,
    this.command = '',
    this.attempts = 1,
    this.durationMs,
    this.outputTruncated = false,
  });
}

/// [text] with every non-empty string in [secrets] replaced by `[redacted]`,
/// longest first so a value that contains another is masked whole. Exact
/// matches only: a program that transforms the value before echoing it is out
/// of reach.
String redactSecrets(String text, Iterable<String> secrets) {
  final list = secrets.where((s) => s.isNotEmpty).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  var out = text;
  for (final secret in list) {
    out = out.replaceAll(secret, '[redacted]');
  }
  return out;
}

/// [result] with [secrets] masked in its command, output and error, so a
/// secret someone typed into a prompt is never shown, even where a command
/// echoed it back.
RunbookStepResult redactStepResult(
  RunbookStepResult result,
  Iterable<String> secrets,
) {
  if (!secrets.any((s) => s.isNotEmpty)) return result;
  return RunbookStepResult(
    step: result.step,
    success: result.success,
    exitCode: result.exitCode,
    output: redactSecrets(result.output, secrets),
    errorMessage: result.errorMessage == null
        ? null
        : redactSecrets(result.errorMessage!, secrets),
    command: redactSecrets(result.command, secrets),
    attempts: result.attempts,
    durationMs: result.durationMs,
    outputTruncated: result.outputTruncated,
  );
}

/// Overall execution result for a runbook run.
class RunbookExecutionResult {
  final String runbookId;
  final bool overallSuccess;
  final List<RunbookStepResult> stepResults;

  /// The first step that failed, whether or not the run went on past it.
  final RunbookStepModel? failedStep;

  /// True when the run was stopped by the caller. Distinct from a failure:
  /// [failedStep] is null and the steps that never ran were reported
  /// `cancelled`, not `failed`.
  final bool cancelled;

  const RunbookExecutionResult({
    required this.runbookId,
    required this.overallSuccess,
    required this.stepResults,
    this.failedStep,
    this.cancelled = false,
  });
}

/// Execution engine for multi-step automation scripts across terminal sessions.
class RunbookExecutor {
  /// Pause between attempts of a step with retries. Fixed and short: it is a
  /// breath for a service that is restarting, not a back-off policy.
  final Duration retryDelay;

  const RunbookExecutor({this.retryDelay = const Duration(seconds: 2)});

  /// Executes a [runbook] sequentially using [commandRunner].
  ///
  /// [commandRunner] is a callback receiving the command string and returning
  /// a record of the combined stdout/stderr output and the process exit code,
  /// so [RunbookStepModel.expectedExitCode] can be enforced for real.
  /// [variableValues] optional map of variable inputs to substitute into command templates.
  /// [onProgress] reports each step's status as it changes: `running` when it
  /// starts, then `success`, `failed` or `cancelled`.
  /// [onStepFinished] is called with a step's result as soon as it settles
  /// (success or failure, after its retries), so output can be shown before
  /// the run ends. A cancelled step has no result.
  /// [isCancelled] is polled before each step and again once a step's runner
  /// returns or throws; once true the in-flight step and every later one are
  /// reported `cancelled` and the run ends. It cannot stop a runner by itself —
  /// the caller interrupts that. [cancelSignal] completes at the same moment,
  /// so a wait between retries ends at once instead of out the full delay.
  ///
  /// A failing step ends the run unless its [RunbookStepModel.onFailure] is
  /// `continue`; either way the run's overall result is then a failure.
  ///
  /// [resolveSnippet] gives a snippet step the snippet's current code, or null
  /// when it no longer exists, which fails the step with a clear message.
  /// [awaitApproval] holds an approval step until a person continues it: true
  /// to go on, false when the run is stopped instead. Without one an approval
  /// step fails, rather than being waved through.
  Future<RunbookExecutionResult> executeRunbook(
    RunbookModel runbook,
    Future<(String output, int exitCode)> Function(
      String command,
      int timeoutSeconds,
    )
    commandRunner, {
    Map<String, String> variableValues = const {},
    Map<String, String> builtinValues = const {},
    void Function(RunbookStepModel step, RunStepStatus status)? onProgress,
    void Function(RunbookStepResult result)? onStepFinished,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
    Future<String?> Function(String snippetId)? resolveSnippet,
    Future<bool> Function(RunbookStepModel step)? awaitApproval,
  }) async {
    final results = <RunbookStepResult>[];
    RunbookStepModel? firstFailure;

    final sortedSteps = runbook.orderedSteps;

    bool cancelled() => isCancelled?.call() ?? false;

    RunbookExecutionResult cancelledFrom(int index) {
      for (final rest in sortedSteps.skip(index)) {
        onProgress?.call(rest, RunStepStatus.cancelled);
      }
      return RunbookExecutionResult(
        runbookId: runbook.id,
        overallSuccess: false,
        stepResults: results,
        failedStep: firstFailure,
        cancelled: true,
      );
    }

    for (var i = 0; i < sortedSteps.length; i++) {
      final step = sortedSteps[i];
      if (cancelled()) return cancelledFrom(i);
      onProgress?.call(step, RunStepStatus.running);

      final stopwatch = Stopwatch()..start();
      final attempts = <StepAttempt>[];
      var commandToRun = step.command;

      if (step.kind == StepKind.approval) {
        // The gate, not a command: held until someone continues the run. The
        // gate reports `waiting` itself, since only it knows whether anyone
        // will actually have to wait.
        final approved = awaitApproval == null
            ? null
            : await awaitApproval(step);
        if (cancelled()) return cancelledFrom(i);
        attempts.add(
          StepAttempt(
            success: approved == true,
            output: '',
            errorMessage: approved == true
                ? null
                : (awaitApproval == null
                      ? 'Nobody is set up to approve this step.'
                      : 'Not approved.'),
          ),
        );
      } else {
        // The snippet as it is now, not as it was when the step was saved.
        var code = step.command;
        String? missing;
        if (step.kind == StepKind.snippet) {
          final id = step.snippetId;
          final resolved = id == null || resolveSnippet == null
              ? null
              : await resolveSnippet(id);
          if (resolved == null) {
            missing =
                'The snippet this step runs was deleted. Pick another '
                'snippet for it.';
          } else {
            code = resolved;
          }
        }
        // Substitute variables in command
        // The host's own values first, so what a person typed into a prompt
        // is never read as a placeholder itself.
        commandToRun = SnippetVariableParser.substituteVariables(
          SnippetVariableParser.substituteBuiltins(code, builtinValues),
          variableValues,
        );

        if (missing != null) {
          attempts.add(
            StepAttempt(success: false, output: '', errorMessage: missing),
          );
        } else {
          final maxAttempts =
              1 + step.retries.clamp(0, RunbookStepModel.maxRetries);
          for (var attempt = 1; attempt <= maxAttempts; attempt++) {
            final outcome = await _attempt(step, commandToRun, commandRunner);
            if (cancelled()) return cancelledFrom(i);
            if (outcome.shellLost && attempts.isNotEmpty) {
              // The attempt before it is what the command really did.
              final ran = attempts.removeLast();
              attempts.add(
                StepAttempt(
                  success: false,
                  exitCode: ran.exitCode,
                  output: ran.output,
                  errorMessage: '${ran.errorMessage}\n${outcome.errorMessage}',
                ),
              );
              break;
            }
            attempts.add(outcome);
            if (outcome.success || attempt == maxAttempts) break;
            await Future.any<void>([
              Future<void>.delayed(retryDelay),
              ?cancelSignal,
            ]);
            if (cancelled()) return cancelledFrom(i);
          }
        }
      }

      final last = attempts.last;
      final result = RunbookStepResult(
        step: step,
        success: last.success,
        exitCode: last.exitCode,
        output: last.output,
        errorMessage: last.errorMessage,
        command: commandToRun,
        attempts: attempts.length,
        durationMs: stopwatch.elapsedMilliseconds,
      );
      results.add(result);
      onStepFinished?.call(result);

      if (last.success) {
        onProgress?.call(step, RunStepStatus.success);
        continue;
      }
      onProgress?.call(step, RunStepStatus.failed);
      firstFailure ??= step;
      if (step.onFailure == StepFailurePolicy.stop) {
        return RunbookExecutionResult(
          runbookId: runbook.id,
          overallSuccess: false,
          stepResults: results,
          failedStep: firstFailure,
        );
      }
    }

    return RunbookExecutionResult(
      runbookId: runbook.id,
      overallSuccess: firstFailure == null,
      stepResults: results,
      failedStep: firstFailure,
    );
  }

  /// Runs the step's command once and judges it against its expectations.
  Future<StepAttempt> _attempt(
    RunbookStepModel step,
    String command,
    Future<(String output, int exitCode)> Function(
      String command,
      int timeoutSeconds,
    )
    commandRunner,
  ) async {
    try {
      final (output, exitCode) = await commandRunner(
        command,
        step.timeoutSeconds,
      );

      // Check output verification pattern if specified
      bool patternMatches = true;
      String? patternError;
      if (step.expectedOutputPattern != null &&
          step.expectedOutputPattern!.isNotEmpty) {
        try {
          // Multi-line: `^`/`$` anchor to a line, as people read output; the
          // output always ends in a newline, which `$` alone never matches.
          patternMatches = RegExp(
            step.expectedOutputPattern!,
            multiLine: true,
          ).hasMatch(output);
        } catch (e) {
          patternMatches = false;
          patternError =
              'Invalid regex pattern "${step.expectedOutputPattern}": $e';
        }
      }

      final exitCodeMatches = exitCode == step.expectedExitCode;
      final success = patternMatches && exitCodeMatches;
      return StepAttempt(
        success: success,
        exitCode: exitCode,
        output: output,
        errorMessage: success
            ? null
            : (patternError ??
                  (exitCodeMatches
                      ? 'Output verification failed for pattern: "${step.expectedOutputPattern}"'
                      : 'Exit code $exitCode does not match expected ${step.expectedExitCode}')),
      );
    } catch (e) {
      return StepAttempt(
        success: false,
        output: '',
        errorMessage: e.toString(),
        shellLost: e is ShellLostException,
      );
    }
  }
}
