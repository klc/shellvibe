import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../mcp_errors.dart';
import 'shell_channel.dart';
import 'shell_result.dart';
import 'shell_output_framer.dart';

/// A PTY-less remote shell kept alive across many commands, framed with a
/// sentinel protocol so `cd` and environment survive between calls.
///
/// This is `docs/mcp_plan.md` Faz 2's "kalıcı shell protokolü" — the
/// highest-risk piece of the MCP shell layer, because a bug here does not
/// fail loudly, it desyncs silently: a later command's output gets
/// attributed to an earlier one and the agent acts on wrong data. Two
/// properties make that failure mode survivable:
///
/// ## Ordering (problem 3 in the plan)
///
/// Exactly one command runs at a time per session. [run] calls are queued
/// on [_enqueue], a hand-rolled Future chain rather than a mutex package —
/// each call waits for the previous call's Future to complete before its
/// own body starts, and publishes its own completion as the new tail of the
/// chain. This is deliberately *not* a queue of pending commands with
/// cancellation or priority; MCP tool calls are already serialized by the
/// agent's own tool-call protocol, so the only property needed is "second
/// caller waits for the first," which a plain Future chain gives for free.
/// Different [PersistentShellSession] instances (different sessions) have
/// independent chains and run fully in parallel.
///
/// ## Hang recovery (problem 1 in the plan)
///
/// See the recovery chain inside [_runLocked] for the four-step escalation
/// (timeout → Ctrl-C → fresh probe → channel reopen) and why each step is
/// tried before the next.
class PersistentShellSession {
  PersistentShellSession({
    required ShellChannel channel,
    required Future<ShellChannel> Function() reopen,
    this.outputCapBytes = 100 * 1024,
    // A named parameter cannot start with an underscore, so these two fields
    // cannot be expressed as initializing formals while staying private.
    // ignore: prefer_initializing_formals
  }) : _channel = channel,
       // ignore: prefer_initializing_formals
       _reopen = reopen {
    _attachListeners();
  }

  final int outputCapBytes;
  final Future<ShellChannel> Function() _reopen;

  ShellChannel _channel;

  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;

  /// Completes once the current channel has ended on its own and all of its
  /// stdout has been fed to the framers, with the shell's exit status. Set
  /// for each channel by [_attachListeners].
  Future<int?> _ended = Completer<int?>().future;

  /// Set by [close]; no command runs and no channel is reopened after it.
  bool _closed = false;

  /// Bumped by every [interrupt]. A [run] captures it before it starts
  /// waiting and compares afterwards, which is how it tells "my sentinel
  /// never came" apart from "someone pulled the channel out from under me".
  int _interruptCount = 0;

  /// Completed by [interrupt] to wake a run that is waiting on a sentinel
  /// the torn-down channel can no longer deliver. Replaced with a fresh
  /// completer each time, so the re-normalization that follows the teardown
  /// waits on its own sentinels normally.
  Completer<void> _interruptSignal = Completer<void>();

  /// The channel rebuild in progress, whether [interrupt] or step 3 of hang
  /// recovery started it.
  ///
  /// Both join it rather than starting a second one: two rebuilds at once
  /// would each reopen a channel, leak one of them and overwrite the other's
  /// listeners. Every run waits for it before writing its command, since
  /// [interrupt] does not take the run queue and a command written now would
  /// land in a channel that is being closed or replaced. The run that was
  /// interrupted waits for it too, so it hands the queue on to a usable
  /// session.
  Future<void>? _reset;

  /// Framers currently eligible to receive bytes from the channel. Normally
  /// holds exactly one entry (the in-flight command); during hang recovery
  /// it briefly holds two (the original command's framer plus a fresh probe
  /// framer) so that a merely-delayed original sentinel is still recognized
  /// instead of being silently dropped the instant recovery escalates.
  final List<ShellOutputFramer> _liveFramers = [];

  String _cwd = '';

  /// Working directory as of the last sentinel line read from this session,
  /// updated by every call — `initialize`, `run`, and the recovery probes.
  String get cwd => _cwd;

  bool _busy = false;

  /// True while a command is running (including while it is stuck in the
  /// hang-recovery chain). Second `run` calls do not flip this early; they
  /// simply wait in [_enqueue] until it is available.
  bool get isBusy => _busy;

  /// Serializes [run] calls: each new call chains onto this Future and
  /// replaces it with its own completion, so calls execute strictly in
  /// arrival order. See the ordering section of the class docstring.
  Future<void> _mutex = Future<void>.value();

  /// The exec request a channel for this session is opened with (sshd runs
  /// it as `$SHELL -c <this>`).
  ///
  /// `/bin/sh` comes up through the user's login shell (`-l`), so it
  /// inherits what `~/.profile`, `~/.bash_profile` or `~/.zprofile` set up —
  /// PATH entries for Homebrew, `~/.local/bin`, nvm — as an interactive
  /// login would. Neither shell reads stdin before `/bin/sh` does, which is
  /// what an `exec /bin/sh` line written to a login shell's stdin got wrong
  /// on dash (see [initialize]). csh and tcsh reject `-l` next to `-c`; for
  /// them `/bin/sh` is exec'd directly, with the environment their own
  /// `-c` startup (`.cshrc`/`.tcshrc`) already set up. The wrapper is plain
  /// `sh` inside single quotes so it reads the same to sh, bash, zsh, fish
  /// and csh as the outer shell.
  static const remoteCommand =
      '/bin/sh -c \'case "\${SHELL##*/}" in ""|csh|tcsh) exec /bin/sh;; esac; '
      'exec "\$SHELL" -l -c "exec /bin/sh"\'';

  /// [remoteCommand] for a shell running as [user] instead of the login
  /// user, through passwordless `sudo` (`-n` fails at once rather than
  /// waiting on a password prompt nobody can answer here).
  ///
  /// The switch is in the exec request itself, not a line written to the
  /// shell: dash reads stdin in blocks, so lines written after an `exec sudo`
  /// line could be swallowed by the shell being replaced (see [initialize]),
  /// and a reopened channel would come back as the login user. `/bin/sh -l`
  /// rather than the user's own login shell, because service users
  /// (`www-data`) usually have `nologin` there. [user] must already be
  /// validated as a plain user name; it is not quoted.
  static String remoteCommandAs(String user) =>
      'sudo -n -H -u $user -- /bin/sh -c \'cd 2>/dev/null; exec /bin/sh -l\'';

  static const _kMaxTimeout = Duration(seconds: 600);
  static const _kRecoveryWait = Duration(seconds: 3);
  static const _kProbeTimeout = Duration(seconds: 10);

  /// Normalizes the channel's `/bin/sh` into a known-good, script-friendly
  /// shell, then confirms it is actually responding before returning.
  ///
  /// The channel must already run `/bin/sh` (an exec request, not a login
  /// shell): the login shell may be fish or csh, where the `export VAR=`
  /// lines below are syntax errors, and switching from it with an
  /// `exec /bin/sh` line on stdin does not work everywhere — dash reads its
  /// input in blocks, so the exec'd shell never sees the lines after it.
  ///
  /// History is disabled in two portable steps rather than a bare
  /// `set +o history`. On Debian and Ubuntu `/bin/sh` is dash, which has no
  /// `history` option at all: `set` is a POSIX *special* builtin, so the
  /// error is not a failed command the shell shrugs off but a fatal one that
  /// makes a non-interactive shell exit outright — taking the channel with
  /// it before the probe below can ever answer. `||` does not save it; only
  /// keeping the failure inside a subshell does. `unset HISTFILE` covers the
  /// same ground portably, and the guarded `set` still turns the option off
  /// on shells that actually have it.
  ///
  /// If the probe never responds, this throws
  /// [McpErrorCode.shellUnsupported] rather than returning with a shell that
  /// might be half-normalized: a session that silently skipped `TERM=dumb`
  /// or `set +o history` would misbehave in ways far harder to diagnose
  /// than an upfront refusal to open at all.
  Future<void> initialize() async {
    _channel.write(
      utf8.encode(
        'export PS1= PS2= TERM=dumb PAGER=cat GIT_PAGER=cat LESS=FRX\n'
        'export DEBIAN_FRONTEND=noninteractive\n'
        'unset HISTFILE\n'
        '(set +o history) 2>/dev/null && set +o history 2>/dev/null\n',
      ),
    );

    final nonce = _newNonce();
    final framer = ShellOutputFramer(nonce: nonce, capBytes: outputCapBytes);
    _liveFramers.add(framer);
    try {
      _channel.write(utf8.encode(_buildEnvelope('true', nonce)));
      // Not woken by [interrupt]: the rebuild an interrupt starts runs this
      // very probe, and an interrupt landing on a rebuild already under way
      // joins it rather than cutting it short.
      final match = await _waitSentinel(
        framer,
        _kProbeTimeout,
        interruptible: false,
      );
      if (match == null) {
        throw const McpToolException(
          McpErrorCode.shellUnsupported,
          'Shell did not respond to the normalization probe in time. The '
          'host may not have a POSIX /bin/sh, or the session is stuck; a '
          'half-normalized session is worse than none, so it was not opened.',
        );
      }
      _cwd = match.cwd;
    } finally {
      _liveFramers.remove(framer);
    }
  }

  /// Runs one command over the persistent shell and returns its result.
  ///
  /// [timeout] is capped at 600 seconds regardless of what the caller
  /// requests — an unbounded wait would let one stuck agent tool call block
  /// the session (and the mutex behind it) indefinitely.
  ///
  /// [expectedCwd] is the working directory the command was approved for.
  /// It is checked once this call holds the queue, so a `cd` that ran in
  /// between (another call on the same session) cannot move an approved
  /// command somewhere it was never approved for: the command is refused
  /// with [McpErrorCode.policyDenied] instead of being run.
  ///
  /// [isCancelled] is asked at that same point: a call given up on while it
  /// waited in the queue is not run. A command already running is not
  /// affected; [interrupt] stops that.
  Future<ShellCommandResult> run(
    String command, {
    Duration timeout = const Duration(seconds: 60),
    String? expectedCwd,
    bool Function()? isCancelled,
  }) {
    final effectiveTimeout = timeout > _kMaxTimeout ? _kMaxTimeout : timeout;
    return _enqueue(
      () => _runLocked(command, effectiveTimeout, expectedCwd, isCancelled),
    );
  }

  /// Stops whatever [run] call is currently in flight, from outside the run
  /// queue — it must not wait behind the very call it is meant to interrupt,
  /// so it deliberately does not take the mutex.
  ///
  /// The SSH `signal` request is tried first because it is cheap and leaves
  /// the session intact when the server honours it. It usually does not:
  /// OpenSSH ignores the request, and without a PTY there is no line
  /// discipline to turn a `0x03` byte into SIGINT either — which is why this
  /// then tears the channel down and rebuilds it. That is the only mechanism
  /// that reliably stops a running command here, and it is what makes the
  /// promise this tool makes to the agent a true one.
  ///
  /// Any in-flight [run] is woken immediately rather than left waiting out a
  /// timeout on a channel that no longer exists, and comes back with
  /// `interrupted` and `sessionReset` both set.
  Future<void> interrupt() async {
    _channel.sendInterrupt();
    _interruptCount++;
    final waiter = _interruptSignal;
    _interruptSignal = Completer<void>();
    final reset = _resetChannel();
    if (!waiter.isCompleted) waiter.complete();
    await reset;
  }

  /// Closes the session for good. A [run] still waiting on its command is
  /// woken at once and comes back `interrupted`, rather than waiting out its
  /// timeout on a channel that is gone.
  Future<void> close() async {
    _closed = true;
    _interruptCount++;
    final waiter = _interruptSignal;
    _interruptSignal = Completer<void>();
    if (!waiter.isCompleted) waiter.complete();
    await _detachListeners();
    await _channel.close();
  }

  Future<ShellCommandResult> _runLocked(
    String command,
    Duration timeout,
    String? expectedCwd,
    bool Function()? isCancelled,
  ) async {
    final stopwatch = Stopwatch()..start();

    // An [interrupt] that arrived while the queue was idle, or just before
    // this run reached the head of it, may still be rebuilding the channel.
    while (_reset != null) {
      try {
        await _reset;
      } catch (_) {
        // A failed rebuild leaves a dead channel behind; this command's own
        // hang recovery tries to rebuild it again.
      }
    }

    // The previous command ended the shell and reopening it failed then;
    // try once more rather than writing into a dead channel.
    if (_channel.isClosed) await _resetChannel();

    // After every wait above: [close] may have run during any of them.
    if (_closed) {
      throw const McpToolException(
        McpErrorCode.sessionNotFound,
        'This session has been closed.',
      );
    }
    if (isCancelled?.call() ?? false) {
      throw const McpToolException(
        McpErrorCode.internal,
        'The call was cancelled before the command was sent, so it did not '
        'run.',
      );
    }

    if (expectedCwd != null && expectedCwd != _cwd) {
      throw McpToolException(
        McpErrorCode.policyDenied,
        'The working directory changed from "$expectedCwd" to "$_cwd" '
        'before this command could run, so it was not run. Send it again '
        'to have it checked against the new directory.',
        details: {'cwd': _cwd},
      );
    }

    final framer = ShellOutputFramer(
      nonce: _newNonce(),
      capBytes: outputCapBytes,
    );
    _liveFramers.add(framer);

    // [interrupt] tore the channel down while this command was running.
    // Waiting for the rebuild before returning keeps the queue honest: the
    // next command must not be handed a channel that is still being
    // re-normalized.
    Future<ShellCommandResult> interruptedResult({
      bool timedOut = false,
    }) async {
      await _reset;
      return ShellCommandResult(
        stdout: framer.stdout,
        stderr: framer.stderr,
        exitCode: -1,
        cwd: _cwd,
        durationMs: stopwatch.elapsedMilliseconds,
        truncated: framer.truncation,
        interrupted: true,
        sessionReset: true,
        timedOut: timedOut,
        binary: framer.binary,
      );
    }

    final channel = _channel;
    final ended = _ended;

    // The command ended the shell itself (`exit`, `exec`, `set -e` and a
    // failure) or the connection dropped. Its sentinel will never come, but
    // the remote's exit status is the command's own result. A fresh shell is
    // opened for the next command; `sessionReset` says its state is gone.
    Future<ShellCommandResult> shellEndedResult() async {
      final status = await ended.timeout(_kRecoveryWait, onTimeout: () => null);
      try {
        await _resetChannel();
      } catch (_) {
        // Retried by the next run, which then fails honestly if it still
        // cannot reopen; this command's result is already known.
      }
      return ShellCommandResult(
        stdout: framer.stdout,
        stderr: framer.stderr,
        exitCode: status ?? -1,
        cwd: _cwd,
        durationMs: stopwatch.elapsedMilliseconds,
        truncated: framer.truncation,
        sessionReset: true,
        binary: framer.binary,
      );
    }

    try {
      channel.write(utf8.encode(_buildEnvelope(command, framer.nonce)));

      final epoch = _interruptCount;
      var match = await _waitSentinel(framer, timeout);
      if (match != null) {
        _cwd = match.cwd;
        return _resultFrom(framer, match, stopwatch.elapsedMilliseconds);
      }
      if (_interruptCount != epoch) return await interruptedResult();
      if (channel.isClosed) return await shellEndedResult();

      // --- Hang-recovery chain -------------------------------------------
      //
      // The sentinel never arriving means the command never released the
      // shell's control of stdin: an editor, `read` with no input, an
      // unterminated heredoc or quote. Each step below is strictly more
      // destructive than the last, tried in the order a human at a real
      // terminal would try them, and the caller is told exactly how far we
      // had to go — silently recovering and continuing would leave the
      // agent reasoning about shell state that no longer exists.

      // Step 1: ask the server to signal the shell. On the servers that
      // honour the request this kills the foreground process cleanly and the
      // sentinel already queued behind the command fires as the shell
      // regains stdin. Sending a raw `0x03` byte instead would do nothing of
      // the sort on this PTY-less channel — with no line discipline to read
      // it as Ctrl-C it is just input the shell later tries to execute,
      // splicing itself into the next command and desyncing the protocol.
      _channel.sendInterrupt();
      match = await _waitSentinel(framer, _kRecoveryWait);
      if (match != null) {
        _cwd = match.cwd;
        return _resultFrom(
          framer,
          match,
          stopwatch.elapsedMilliseconds,
          interrupted: true,
          timedOut: true,
        );
      }
      if (_interruptCount != epoch) {
        return await interruptedResult(timedOut: true);
      }
      if (channel.isClosed) return await shellEndedResult();

      // Step 2: probe with a fresh sentinel. Ctrl-C can land on a subshell
      // or a process that ignores SIGINT while the outer shell is actually
      // fine; a brand new envelope tells us whether the *shell* is still
      // alive, independent of whether the original command's own sentinel
      // will ever come. The original framer stays live (see _liveFramers
      // docstring) so a merely-delayed original sentinel is still caught.
      final probeFramer = ShellOutputFramer(
        nonce: _newNonce(),
        capBytes: outputCapBytes,
      );
      _liveFramers.add(probeFramer);
      try {
        _channel.write(utf8.encode(_buildEnvelope('true', probeFramer.nonce)));
        final probeMatch = await _waitSentinel(probeFramer, _kRecoveryWait);
        if (probeMatch != null) {
          _cwd = probeMatch.cwd;
          // The original command's exit code is genuinely unknown — only
          // reporting -1 here (rather than the probe's own, always-zero
          // exit code) keeps the result honest about what we do not know.
          // The original framer also read the probe's sentinel line, which
          // is not the command's output.
          final out = framer.stdout;
          final probeAt = out.lastIndexOf('\n__TERLY_${probeFramer.nonce}__');
          return _resultFrom(
            framer,
            SentinelMatch(exitCode: -1, cwd: probeMatch.cwd),
            stopwatch.elapsedMilliseconds,
            interrupted: true,
            timedOut: true,
            stdout: probeAt == -1 ? out : out.substring(0, probeAt),
          );
        }
        if (_interruptCount != epoch) {
          return await interruptedResult(timedOut: true);
        }
        if (channel.isClosed) return await shellEndedResult();
      } finally {
        _liveFramers.remove(probeFramer);
      }

      // Step 3: the shell itself is gone. Reading further from a channel
      // nothing will ever write to again just hangs the caller a second
      // time, so we tear down and rebuild instead of retrying further.
      // `sessionReset: true` is the honest signal the plan requires: every
      // shell variable, `cd`, and background job the agent built up is
      // gone, and it must replan rather than assume continuity.
      await _resetChannel();
      return ShellCommandResult(
        stdout: framer.stdout,
        stderr: framer.stderr,
        exitCode: -1,
        cwd: _cwd,
        durationMs: stopwatch.elapsedMilliseconds,
        truncated: framer.truncation,
        sessionReset: true,
        timedOut: true,
        binary: framer.binary,
      );
    } finally {
      _liveFramers.remove(framer);
    }
  }

  /// Closes the dead channel, opens a new one via [_reopen], re-normalizes
  /// it, and restores the working directory the agent was in — everything
  /// except that `cd` (variables, background jobs) is gone for good. A shell
  /// that cannot be brought that far is closed again and the error thrown.
  ///
  /// Joins the rebuild already in progress, if there is one (see [_reset]).
  Future<void> _resetChannel() {
    if (_closed) return Future<void>.value();
    return _reset ??= _rebuildChannel().whenComplete(() => _reset = null);
  }

  Future<void> _rebuildChannel() async {
    final previousCwd = _cwd;
    _liveFramers.clear();
    await _detachListeners();
    await _channel.close();
    final next = await _reopen();
    // [close] ran while the new channel was being opened.
    if (_closed) {
      await next.close();
      return;
    }
    _channel = next;
    _attachListeners();
    try {
      await initialize();
      await _restoreCwd(previousCwd);
    } catch (_) {
      // Left open, this shell would run the next command wherever it happens
      // to stand while [cwd] still named the old directory. Closed, it is
      // rebuilt before that command, and the old directory restored then.
      await _detachListeners();
      await next.close();
      _cwd = previousCwd;
      rethrow;
    }
  }

  Future<void> _restoreCwd(String previousCwd) async {
    if (previousCwd.isEmpty) return;
    final framer = ShellOutputFramer(
      nonce: _newNonce(),
      capBytes: outputCapBytes,
    );
    _liveFramers.add(framer);
    try {
      _channel.write(
        utf8.encode(
          _buildEnvelope('cd ${_shellQuote(previousCwd)}', framer.nonce),
        ),
      );
      final match = await _waitSentinel(
        framer,
        _kProbeTimeout,
        interruptible: false,
      );
      // No answer leaves the directory unknown: the `cd` may still land once
      // the host catches up, after the next command was approved for another.
      if (match == null) {
        throw const McpToolException(
          McpErrorCode.shellUnsupported,
          'The shell was reopened but did not answer in time, so it was '
          'closed. The next command opens a new one.',
        );
      }
      // Where the shell really is: the directory may be gone.
      _cwd = match.cwd;
    } finally {
      _liveFramers.remove(framer);
    }
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final previous = _mutex;
    final gate = Completer<void>();
    _mutex = gate.future;
    return previous.then((_) async {
      _busy = true;
      try {
        return await action();
      } finally {
        _busy = false;
        gate.complete();
      }
    });
  }

  void _attachListeners() {
    final channel = _channel;
    final stdoutDone = Completer<void>();
    _ended = stdoutDone.future.then((_) => channel.done);
    _stdoutSub = channel.stdout.listen((chunk) {
      for (final framer in _liveFramers) {
        framer.feedStdout(chunk);
      }
    }, onDone: stdoutDone.complete);
    _stderrSub = _channel.stderr.listen((chunk) {
      for (final framer in _liveFramers) {
        framer.feedStderr(chunk);
      }
    });
  }

  Future<void> _detachListeners() async {
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
  }

  Future<SentinelMatch?> _waitSentinel(
    ShellOutputFramer framer,
    Duration wait, {
    bool interruptible = true,
  }) async {
    final interrupted = _interruptSignal.future;
    try {
      return await Future.any<SentinelMatch?>([
        framer.sentinel,
        if (interruptible) interrupted.then<SentinelMatch?>((_) => null),
        // A channel that ended can no longer deliver a sentinel.
        _ended.then<SentinelMatch?>((_) => null),
      ]).timeout(wait);
    } on TimeoutException {
      return null;
    }
  }

  ShellCommandResult _resultFrom(
    ShellOutputFramer framer,
    SentinelMatch match,
    int durationMs, {
    bool interrupted = false,
    bool timedOut = false,
    String? stdout,
  }) {
    return ShellCommandResult(
      stdout: stdout ?? framer.stdout,
      stderr: framer.stderr,
      exitCode: match.exitCode,
      cwd: match.cwd,
      durationMs: durationMs,
      truncated: framer.truncation,
      interrupted: interrupted,
      timedOut: timedOut,
      binary: framer.binary,
    );
  }

  String _newNonce() {
    final random = Random.secure();
    final bytes = List<int>.generate(8, (_) => random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Wraps [command] so its completion, exit code and resulting cwd can be
  /// read back deterministically, as
  /// `{ CMD\n} </dev/null ; printf '\n__TERLY_%s__%s|%s\n' "NONCE" "$?" "$(pwd -P)"`.
  /// The closing brace starts its own line so a trailing `# comment` or
  /// heredoc terminator in CMD cannot swallow it. The braces mean `$?`
  /// reflects the command's own exit status even when
  /// the command spans multiple statements.
  ///
  /// `</dev/null` keeps CMD off the shell's own stdin, which carries the
  /// envelopes that follow: without it `cat`, `read`, or a nested shell
  /// (`bash`, `sudo -s`, `ssh host`) would consume the next commands, and
  /// those would then run as root or on another host. The braces still run
  /// in the current shell, so `cd` and `export` persist.
  ///
  /// `pwd -P` rather than `$PWD`: the variable is whatever CMD assigned it.
  String _buildEnvelope(String command, String nonce) {
    return '{ $command\n} </dev/null ; printf \'\\n__TERLY_%s__%s|%s\\n\' "$nonce" "\$?" "\$(pwd -P 2>/dev/null)"\n';
  }

  /// POSIX single-quote escaping for interpolating [value] (a path) into a
  /// shell command literally, without word-splitting or glob expansion.
  String _shellQuote(String value) => "'${value.replaceAll("'", "'\\''")}'";
}
