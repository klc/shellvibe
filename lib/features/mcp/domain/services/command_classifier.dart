import '../models/mcp_enums.dart';
import '../models/mcp_models.dart';
import 'readonly_command_gate.dart';

/// Classifies a raw shell command into a [RiskCategory].
///
/// Two halves with different promises:
///
/// - [RiskCategory.readonlySafe] runs without asking in every access mode, so
///   it **is** a boundary and fails closed: [classifyReadonly] reads the words
///   the shell will see and refuses whatever it cannot read exactly.
/// - Naming *which* risk a command carries **is a UX aid, not a boundary.** It
///   gives an agent, the approval dialog and the audit log a plain-language
///   read on what a command is about to do. It matches text with regular
///   expressions, not a real shell grammar, so it is trivially evaded by
///   anyone who wants to evade it; what it misses is still
///   [RiskCategory.unclassified], never safe. Known evasions we accept and do
///   not try to fully close:
///
/// ```sh
/// echo cm0gLXJmIC8= | base64 -d | sh   # base64-encoded `rm -rf /`
/// a=r; b=m; $a$b -rf /                  # command built from variable pieces
/// python3 -c "import os; os.system(...)"  # shell text hidden inside a string
/// ```
///
/// The first and third lines are caught by the checks below (they land on
/// [RiskCategory.opaqueExec]); variable splitting is not caught at all — there
/// is no literal pattern left to match once the command is built one
/// character at a time at runtime. Catching two out of three is not a
/// reason to call this "coverage": a determined evasion only has to find the
/// gap once. Do not market the risk names as protection. The real security
/// boundaries beside the read-only gate are, and remain:
///
/// 1. Human approval before a risky command runs.
/// 2. Server-side restriction — a least-privilege agent SSH user and a
///    narrow `sudoers` file on the host.
/// 3. The audit log plus a kill switch to cut access when something looks
///    wrong.
///
/// The risk names only ever make those three boundaries easier to use well, by
/// putting a readable label and (for [RiskCategory.interactive]) a working
/// alternative in front of the human or the agent before they need it.
class CommandClassifier {
  const CommandClassifier();

  /// [cwd] is the directory [command] starts in, when the caller knows it.
  /// Without it `cat config` cannot be told apart from `~/.ssh/config`.
  CommandClassification classify(String command, {String cwd = ''}) {
    final trimmed = command.trim();
    if (trimmed.isEmpty) {
      return const CommandClassification(
        RiskCategory.unclassified,
        reason: 'empty command',
      );
    }

    // opaqueExec is checked on the whole, unsplit command: the thing that
    // makes it opaque — a pipe landing on a shell interpreter, an `eval`,
    // a `python -c` string — is a relationship between tokens the
    // segment-by-segment pass below would otherwise tear apart. It outranks
    // every other category once found.
    // The shell joins a line that ends in a backslash with the next one
    // (`cat .e\⏎nv`), except in a comment or single quotes, so both readings
    // are checked and the worse one wins.
    final joined = trimmed.replaceAll('\\\n', '');
    final opaqueReason = _matchOpaqueExec(trimmed) ?? _matchOpaqueExec(joined);
    if (opaqueReason != null) {
      return CommandClassification(
        RiskCategory.opaqueExec,
        reason: opaqueReason,
      );
    }

    _SegmentResult? best;
    var bestSeverity = -1;
    for (final text in {trimmed, joined}) {
      // Every directory named so far: a `cd` can fail, so a later one does
      // not rule out an earlier one.
      var dirs = cwd;
      for (final rawSegment in _splitSegments(_maskLiterals(text))) {
        final segment = rawSegment.trim();
        if (segment.isEmpty) continue;
        final result = _classifySegment(segment, dirs);
        dirs += _cdTarget.firstMatch(_runCommand(segment))?[1] ?? '';
        if (result == null) continue;
        final severity = _severity(result.category);
        // Strictly greater so that, on a tie, the earliest segment in the
        // command wins and its reason is the one surfaced.
        if (severity > bestSeverity) {
          bestSeverity = severity;
          best = result;
        }
      }
    }

    // Nothing risky was recognized, which is not the same as safe. The
    // untrimmed text is what runs: `trim` also drops characters that the
    // shell does not treat as blanks.
    if (best == null) {
      return classifyReadonly(
        command,
        cwd: cwd,
        isSecretPath: (path) =>
            isCredentialPath(path) ||
            _hasSecretComponent(path) ||
            // A `$` or `{` that got this far is literal.
            _mayExpandToSecret(
              path.replaceAll(RegExp(r'[${]'), '_'),
              reader: true,
            ),
      );
    }
    return CommandClassification(
      best.category,
      reason: best.reason,
      batchAlternative: best.batchAlternative,
    );
  }

  /// [classify] for Full access, which asks only about deleting files,
  /// running as another user and what cannot be read.
  ///
  /// Three things differ. A delete or `sudo` anywhere in the command wins over
  /// every category that mode allows (`cat .env; rm x` is a delete). `sed -i`
  /// is an edit like any other, not a delete. And a command substitution is
  /// read instead of being opaque as such; it stays [RiskCategory.opaqueExec]
  /// when its output is what runs (`$(x) -rf /`, `bash <(curl …)`) or its text
  /// cannot be taken apart.
  CommandClassification classifyFullAccess(String command, {String cwd = ''}) {
    final plain = classify(command, cwd: cwd);
    if (plain.category == RiskCategory.interactive ||
        plain.category == RiskCategory.readonlySafe) {
      return plain;
    }

    final trimmed = command.trim();
    final pieces = <String>{};
    var result = plain;
    for (final text in {trimmed, trimmed.replaceAll('\\\n', '')}) {
      pieces.add(text);
      if (_matchOpaqueExec(text, substitution: false) != null) return plain;
      if (!_commandSubstitution.hasMatch(text)) continue;

      final opened = _openSubstitutions(text);
      if (opened == null || opened.any(_runsSubstitution)) return plain;
      final inner = classify(opened.join('\n'), cwd: cwd);
      if (inner.category == RiskCategory.opaqueExec ||
          inner.category == RiskCategory.interactive) {
        return plain;
      }
      // Its output can still turn a read into something else.
      result = inner.category == RiskCategory.readonlySafe
          ? const CommandClassification(RiskCategory.unclassified)
          : inner;
      // Cut at every edge as well: a `)` in quotes can end a substitution
      // early above and leave its commands looking like arguments.
      pieces
        ..addAll(opened)
        ..add(text.replaceAll(_substitutionEdge, '\n'));
    }

    for (final segment in pieces.expand(_splitSegments)) {
      final s = _runCommand(segment);
      final asks =
          _checkPrivilege(s) ?? _checkDestructiveFs(s, sedInPlace: false);
      if (asks != null) {
        return CommandClassification(asks.category, reason: asks.reason);
      }
    }
    // Only `sed -i` gets here as destructive.
    if (result.category == RiskCategory.destructiveFs) {
      return CommandClassification(
        RiskCategory.unclassified,
        reason: result.reason,
      );
    }
    return result;
  }

  /// Whether the name of a command [command] runs comes from a variable
  /// (`s=systemctl; $s stop x`), so its text does not say what runs.
  bool hasVariableCommandName(String command) {
    final joined = command.replaceAll('\\\n', '');
    return [joined, joined.replaceAll(_substitutionEdge, '\n')]
        .expand(_splitSegments)
        .any((segment) => _variableCommandName.hasMatch(_runCommand(segment)));
  }

  static final RegExp _variableCommandName = RegExp(
    r'^\s*(?:(?:if|while|until)\s+)?\S*\$',
  );

  static final RegExp _substitutionEdge = RegExp(r'[$<>]?\(|[)`]');
  static final RegExp _backticks = RegExp('`([^`]*)`');
  static final RegExp _innermostParens = RegExp(r'([$<>]?)\(([^()]*)\)');

  /// Stands for the output of a substitution in [_openSubstitutions].
  static const _output = '\x02';

  /// [text] with every substitution replaced by [_output], followed by the
  /// text of each one, or null when the parentheses do not add up.
  static List<String>? _openSubstitutions(String text) {
    if (text.contains(r'\`')) return null;
    final inner = <String>[];
    var rest = text.replaceAllMapped(_backticks, (m) {
      inner.add(m[1]!);
      return _output;
    });
    final pieces = <String>[];
    for (var i = -1; i < inner.length; i++) {
      if (i >= 0) rest = inner[i];
      while (_innermostParens.hasMatch(rest)) {
        rest = rest.replaceAllMapped(_innermostParens, (m) {
          if (m[1]!.isEmpty) return ' ${m[2]} ';
          pieces.add(m[2]!);
          return _output;
        });
      }
      if (rest.contains(RegExp('[()`]'))) return null;
      pieces.add(rest);
    }
    return pieces;
  }

  /// `X="… …"`, whose blanks would make its second word the command word.
  static final RegExp _quotedAssignment = RegExp(r'\b[A-Za-z_]\w*="[^"]*"');
  static final RegExp _outputAsCommand = RegExp('^\\s*\\S*$_output');

  /// A shell or interpreter handed [_output] as its script or inside `-c`.
  static final RegExp _outputAsScript = RegExp(
    r'(?:(?:^|[\s/])(?:(?:ba|z|da|k)?sh|python[\d.]*|perl|ruby|node|php)'
    r'|^\s*(?:source|\.))(?:\s+-\S+)*(?:[\s<]*|\s+-\w*[ce]\s.*)'
    '$_output',
  );

  /// Whether a command in [piece] is, or is a script made of, the output of
  /// a substitution.
  static bool _runsSubstitution(String piece) =>
      piece.split(_operatorSplit).any((segment) {
        final s = _runCommand(segment.replaceAll(_quotedAssignment, ''));
        return _outputAsCommand.hasMatch(s) || _outputAsScript.hasMatch(s);
      });

  // ---------------------------------------------------------------------
  // Severity ranking used to pick the worst segment of a compound command.
  // ---------------------------------------------------------------------

  /// Higher wins. `readonlySafe` is the floor; `opaqueExec` is the ceiling
  /// (and is actually never reached here, since it is decided before the
  /// command is split — kept for completeness and so the ranking reads as a
  /// total order on its own).
  ///
  /// `interactive` ranks above the state-mutating categories because it is
  /// refused unconditionally in every access mode (see the plan's decision
  /// matrix), which makes it the more restrictive outcome regardless of what
  /// else is on the command line. `secretRead` ranks above the mutating
  /// categories and below `interactive` because exposing credentials can
  /// still be partially mitigated by masking, where an interactive command
  /// simply cannot run at all here.
  int _severity(RiskCategory category) => switch (category) {
    RiskCategory.readonlySafe => 0,
    RiskCategory.unclassified => 1,
    RiskCategory.destructiveFs ||
    RiskCategory.privilege ||
    RiskCategory.serviceControl ||
    RiskCategory.package ||
    RiskCategory.identityPerm ||
    RiskCategory.networkFw ||
    RiskCategory.database ||
    RiskCategory.vcs ||
    RiskCategory.container ||
    // Never classified; ranked with the mutating rows to stay exhaustive.
    RiskCategory.fileTransfer => 2,
    RiskCategory.secretRead => 3,
    RiskCategory.interactive => 4,
    RiskCategory.opaqueExec => 5,
  };

  // ---------------------------------------------------------------------
  // Splitting
  // ---------------------------------------------------------------------

  /// Shell operators that chain independent commands: `;`, `&&`, `||`, `|`,
  /// `|&`, `&` and newline. `||` is listed before the bare `|` alternative so
  /// the regex engine prefers the longer match at each position.
  /// `&` ends a command too (background list). A `&` that is part of a
  /// redirect (`2>&1`, `>&2`, `&>`, `<&3`) is not a separator.
  static final RegExp _operatorSplit = RegExp(
    r'\|\||&&|;|\|&|\||(?<![<>&])&(?![>&])|\r?\n',
  );

  List<String> _splitSegments(String command) => command.split(_operatorSplit);

  /// [text] with `$` and `{` blanked inside single quotes, where the shell
  /// does not expand them (`sed -n '$p' f`). A comment or here-document can
  /// hold a lone quote, so such a text is left as it is.
  static String _maskLiterals(String text) => text.contains(RegExp('#|<<'))
      ? text
      : text.replaceAllMapped(_quotedSpan, (m) {
          final span = m[0]!;
          return span.startsWith("'")
              ? span.replaceAll(RegExp(r'[${]'), '\x01')
              : span;
        });
  static final RegExp _quotedSpan = RegExp(
    r"""'[^']*'|"(?:\\[\s\S]|[^"\\])*"|\\[\s\S]""",
  );

  static final RegExp _cdTarget = RegExp(r'^\s*cd(\s+.*)$');

  // ---------------------------------------------------------------------
  // opaqueExec — checked against the whole command, before splitting.
  // ---------------------------------------------------------------------

  /// A pipeline that hands its output to a shell interpreter for execution,
  /// e.g. `curl … | sh`, `wget … | bash`, `base64 -d | sh`.
  static final RegExp _pipeIntoShell = RegExp(
    r'\|\s*(?:sudo\s+)?(?:sh|bash|zsh|dash|ksh)\b',
    caseSensitive: false,
  );

  /// `sh -c '…'` / `bash -c "…"` etc. used directly, at the start of the
  /// command or right after a shell operator.
  static final RegExp _shellDashC = RegExp(
    r'(?:^|[;&|]|\n)\s*(?:sh|bash|zsh|dash|ksh)\s+(?:-\S+\s+)*-c\b',
    caseSensitive: false,
  );

  /// `eval …` — runs a string the classifier cannot see into.
  static final RegExp _evalUsage = RegExp(r'\beval\b', caseSensitive: false);

  /// `$(…)`, backticks and `<(…)` — a nested command whose text the
  /// segment splitter never sees, so ``ls `rm -rf /` `` would otherwise read
  /// as a plain `ls`.
  static final RegExp _commandSubstitution = RegExp(r'\$\(|`|<\(');

  /// `python[3] -c "…os.system(...)…"` or `…subprocess…` — shell text
  /// embedded in an interpreter's `-c` string. The scan between `-c` and the
  /// call deliberately does not stop at `;` or `&`: those are legal, common
  /// characters *inside* the quoted Python string itself (e.g. `import os;
  /// os.system(...)`), so excluding them would make the check miss the
  /// plan's own example.
  static final RegExp _pythonInlineShellOut = RegExp(
    r'\bpython3?\b[^\n]*-c\b[^\n]*(?:os\.system|subprocess\.)',
    caseSensitive: false,
  );

  String? _matchOpaqueExec(String command, {bool substitution = true}) {
    if (_pipeIntoShell.hasMatch(command)) {
      return 'pipes its output into a shell interpreter, so the classifier '
          'cannot see what actually runs';
    }
    if (_shellDashC.hasMatch(command)) {
      return 'runs an opaque string via `sh -c` / `bash -c`, hiding the '
          'real command from the classifier';
    }
    if (_evalUsage.hasMatch(command)) {
      return '`eval` executes an opaque string the classifier cannot read';
    }
    if (substitution && _commandSubstitution.hasMatch(command)) {
      return 'embeds a command substitution (`\$(…)`, backticks or `<(…)`) '
          'whose contents the classifier cannot see';
    }
    if (_pythonInlineShellOut.hasMatch(command)) {
      return 'runs shell commands from inside a Python `-c` string via '
          '`os.system`/`subprocess`, hiding them from the classifier';
    }
    return null;
  }

  // ---------------------------------------------------------------------
  // Per-segment classification.
  //
  // Order matters: each check below either returns a result or null (no
  // match, try the next check). A segment that falls through every check
  // carries no known risk; whether the command is safe is then decided by
  // `classifyReadonly` for the command as a whole.
  // ---------------------------------------------------------------------

  _SegmentResult? _classifySegment(String segment, String dirs) {
    // The risky checks read the command the shell actually runs.
    final s = _runCommand(segment);
    // Interactive goes first: `sudo vim x` or `less .env` must be refused as
    // interactive (it cannot run on a PTY-less channel at all) rather than
    // surfaced as a privilege/secret prompt that then hangs if approved.
    return _checkInteractive(s) ??
        _checkPrivilege(s) ??
        _checkSecretRead(s, segment, dirs) ??
        _checkDestructiveFs(s) ??
        _checkServiceControl(s) ??
        _checkPackage(s) ??
        _checkIdentityPerm(s) ??
        _checkNetworkFw(s) ??
        _checkDatabase(s) ??
        _checkVcs(s) ??
        _checkContainer(s);
  }

  static final RegExp _quoteOrEscape = RegExp(r'''['"\\]''');

  /// What sits in front of the command word without changing what runs: a
  /// shell keyword, a wrapper with its flags and numbers (`nice -n 10`,
  /// `timeout 5`) or a `VAR=value` assignment.
  static final RegExp _leadNoise = RegExp(
    r'^\s*(?:[({!]|(?:then|do|else|elif|env|exec|command|builtin|nohup|time|'
    r'nice|timeout|xargs)(?=\s|$)|-\S*|\d+(?:\.\d+)?[smhd]?(?=\s|$)|'
    r'[A-Za-z_]\w*=\S*)\s*',
  );
  static final RegExp _commandDir = RegExp(r'^(?:[^\s/]*/)+');

  /// [segment] with quotes and backslashes removed and [_leadNoise] and the
  /// command word's directory stripped: `FOO=1 /bin/rm` is `rm`.
  // ponytail: a wrapper option that takes a value (`env -u VAR rm`,
  // `timeout -s KILL 5 rm`) leaves the value as the command word.
  static String _runCommand(String segment) {
    var s = segment.replaceAll(_quoteOrEscape, '');
    for (;;) {
      final next = s.replaceFirst(_leadNoise, '').replaceFirst(_commandDir, '');
      if (next == s) return s;
      s = next;
    }
  }

  // -- privilege ----------------------------------------------------------

  static final RegExp _privilegeLead = RegExp(
    r'^\s*(?:sudo|su|doas)\b',
    caseSensitive: false,
  );
  static final RegExp _chmodSetuid = RegExp(
    r'\bchmod\b.*(?:u\+s\b|\+s\b)',
    caseSensitive: false,
  );

  _SegmentResult? _checkPrivilege(String s) {
    if (_privilegeLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.privilege,
        reason:
            'runs as another user with elevated privileges (`sudo`/`su`/`doas`)',
      );
    }
    if (_chmodSetuid.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.privilege,
        reason: 'sets the setuid bit, letting the file run as its owner',
      );
    }
    return null;
  }

  // -- secretRead -----------------------------------------------------------

  /// Every command that prints file contents: the ones `classifyReadonly`
  /// knows as readers, and dump/copy tools that are never readonlySafe.
  static final RegExp _secretReadCommand = RegExp(
    r'^\s*(?:cat|head|tac|nl|cut|grep|egrep|fgrep|tail|sort|uniq|sed|strings|'
    r'xxd|od|hexdump|cp|scp)\b',
    caseSensitive: false,
  );
  // Anything under `.ssh`, and private keys by their bare file name, so
  // `cd ~/.ssh && cat id_ed25519` is caught too.
  static final RegExp _credentialPath = RegExp(
    r'\.ssh\b'
    r'|\bid_(?:rsa|dsa|ecdsa|ed25519)\b'
    r'|\.env(?:rc|[._][\w.-]+)?\b'
    r'|/etc/shadow\b'
    r'|/etc/gshadow\b'
    r'|\.pem\b'
    r'|\.key\b'
    r'|credentials\b'
    r'|\.aws/credentials\b'
    r'|\.netrc\b'
    r'|\.pgpass\b'
    r'|\.git-credentials\b'
    r'|/proc/[^/\s]+/environ\b'
    r'|\.kube/config\b'
    r'|\.docker/config\.json\b'
    r'|\.npmrc\b'
    r'|\.pypirc\b'
    r'|\.(?:bash|zsh|mysql|psql|python)_history\b'
    r'|\bssh_host_\w+_key\b(?!\.pub)'
    r'|/run/secrets\b'
    r'|\.gnupg\b'
    r'|\.my\.cnf\b'
    r'|\.vault-token\b'
    r'|\.htpasswd\b'
    r'|\.(?:p12|pfx|jks|ppk)\b',
    caseSensitive: false,
  );

  /// Commands that name a path without printing what is in it, so a
  /// credential path among their arguments is not a read.
  static final RegExp _namesPathOnly = RegExp(
    r'^\s*(?:ls|cd|stat|basename|dirname|realpath|pwd|echo|printf|which|'
    r'type)(?=\s|$)',
  );

  /// `ps` with the BSD `e` flag prints every process's environment.
  static final RegExp _psEnvironment = RegExp(
    r'^\s*ps(?=\s|$).*\s[A-Za-z]*e[A-Za-z]*(?=\s|$)',
  );

  /// `ps -e`, which can turn into that flag; see [psOnlyLists].
  static final RegExp _psEvery = RegExp(r'^\s*ps\s.*(?<=\s)-[A-Za-z]*e');
  static final RegExp _anyRedirect = RegExp(r'\d?>>?&?\s*\S+');
  // kubectl does not care about the case of a resource name.
  static final RegExp _kubectlGet = RegExp(
    r'^\s*kubectl(?=\s|$).*\sget\s(.*)$',
  );
  static final RegExp _kubectlSecret = RegExp(
    r'\bsecrets?\b',
    caseSensitive: false,
  );

  /// Whether [path] names credential material by the same list
  /// [_credentialPath] checks commands against, so a file transfer and a
  /// `cat` agree on what a secret is.
  static bool isCredentialPath(String path) => _credentialPath.hasMatch(path);

  /// A word after the command that is neither an option nor absolute.
  static final RegExp _relativeOperand = RegExp(r'\S\s+[^\s/-]');

  static final RegExp _bareEnvDump = RegExp(
    r'^\s*(?:env|printenv)(?:\s+-0)?\s*$',
    caseSensitive: false,
  );

  /// Names a glob in a reader's arguments must not be able to expand to.
  static const List<String> _secretNames = [
    '.env',
    '.ssh',
    '.aws',
    '.netrc',
    '.pgpass',
    '.git-credentials',
    'credentials',
    'shadow',
    'gshadow',
    'id_rsa',
    'id_dsa',
    'id_ecdsa',
    'id_ed25519',
    'x.pem',
    'x.key',
    'environ',
    '.kube',
    '.docker',
    '.npmrc',
    '.pypirc',
    '.bash_history',
    '.zsh_history',
    '.envrc',
    '.gnupg',
    '.my.cnf',
    '.vault-token',
    '.htpasswd',
    'ssh_host_rsa_key',
    'ssh_host_ed25519_key',
  ];

  /// Whether a path component is one of [_secretNames], whatever leads to
  /// it: `cd /etc && cat shadow`, `/etc/./shadow`, `~/.aws/config`.
  static bool _hasSecretComponent(String path) => path
      .split(_blank)
      .expand((word) => word.split(_pathBreak))
      .any(_secretNames.contains);
  static final RegExp _pathBreak = RegExp(r'[/=:]+');

  /// Whether a word in [segment] could expand to one of [_secretNames]:
  /// through a glob or brace (`cat .e*`, `cat /etc/sha*`, `cat .{env,bak}`)
  /// or a variable (`cat .e${x}nv`, `cat $f`). For a command that is not a
  /// [reader] only a variable or brace next to literal text counts, so
  /// `make $TARGET` is left alone, and so is the directory in
  /// `cat $HOME/app.log`.
  static bool _mayExpandToSecret(String segment, {required bool reader}) {
    for (final word in segment.replaceAll(_quoteOrEscape, '').split(_blank)) {
      final parts = word.split(_pathBreak);
      for (final (i, part) in parts.indexed) {
        final counts = reader
            ? i == parts.length - 1 || !_onlyVariable.hasMatch(part)
            : part.contains(_variableOrBrace) && !_onlyExpansion.hasMatch(part);
        if (counts && _mayExpandTo(part, _secretNames)) return true;
      }
    }
    return false;
  }

  static final RegExp _blank = RegExp(r'\s+');
  static final RegExp _variableOrBrace = RegExp(r'[${]');
  static final RegExp _onlyVariable = RegExp(r'^\$(?:\w+|\{\w+\})$');
  static final RegExp _onlyExpansion = RegExp(
    r'^(?:\$\w+|\$?\{[^}]*\}?|\{\{.*\}\})$',
  );

  /// Whether the shell could expand [part], one path component without its
  /// quotes, to one of [names]. A plain `[…]` counts as any one character,
  /// `{…}`, a variable and an odd bracket as anything, which only ever
  /// over-matches. As in the shell, a glob matches a dotfile only if it
  /// starts with `.`.
  static bool _mayExpandTo(String part, List<String> names) {
    if (!part.contains(RegExp(r'[*?[{$]'))) return false;
    final regex = StringBuffer('^');
    for (var i = 0; i < part.length; i++) {
      final expansion = _expansion.matchAsPrefix(part, i);
      if (expansion != null) {
        // Once is enough, and `.*.*.*…` takes forever to not match.
        if (!regex.toString().endsWith('.*')) regex.write('.*');
        i = expansion.end - 1;
      } else if (part[i] == '?') {
        regex.write('.');
      } else if (_plainBracket.matchAsPrefix(part, i) case final bracket?) {
        regex.write('.');
        i = bracket.end - 1;
      } else if (part[i] == '[') {
        regex.write('.*');
        break;
      } else {
        regex.write(RegExp.escape(part[i]));
      }
    }
    regex.write(r'$');
    final pattern = RegExp(regex.toString());
    final dotfiles = part.startsWith(RegExp(r'[.{$]'));
    return names.any(
      (name) => (dotfiles || !name.startsWith('.')) && pattern.hasMatch(name),
    );
  }

  // Up to the last `}`, so nested braces and `${x:-{}` are covered.
  static final RegExp _expansion = RegExp(r'\*|\$?\{(?:.*\}|.*$)|\$(?:\w+|.)?');
  static final RegExp _plainBracket = RegExp(r'\[[!^]?[\w.-]+\]');

  /// [s] is the segment as [_runCommand] returns it; [segment] is raw.
  /// [dirs] names every directory it may run in.
  _SegmentResult? _checkSecretRead(String s, String segment, String dirs) {
    final reader = _secretReadCommand.hasMatch(s);
    // A credential path is a read whatever command it is handed to, and so
    // is one put in a variable (`x=.env`, which leaves [s] empty).
    if ((s.isEmpty &&
            _credentialPath.hasMatch(segment.replaceAll(_quoteOrEscape, ''))) ||
        (!_namesPathOnly.hasMatch(s) &&
            (_credentialPath.hasMatch(s) ||
                _mayExpandToSecret(s, reader: reader))) ||
        (reader &&
            (_hasSecretComponent(s) ||
                (_relativeOperand.hasMatch(s) &&
                    (_credentialPath.hasMatch(dirs) ||
                        _hasSecretComponent(dirs) ||
                        _mayExpandToSecret('$dirs/', reader: true)))))) {
      return const _SegmentResult(
        RiskCategory.secretRead,
        reason: 'reads a path that typically holds credential material',
      );
    }
    if (_psEnvironment.hasMatch(s) ||
        (_psEvery.hasMatch(s) &&
            !psOnlyLists(s.replaceAll(_anyRedirect, '')))) {
      return const _SegmentResult(
        RiskCategory.secretRead,
        reason: '`ps e` prints every process environment, secrets included',
      );
    }
    final resource = _kubectlGet.firstMatch(s)?[1] ?? '';
    if (_kubectlSecret.hasMatch(resource) ||
        resource
            .split(RegExp(r'[\s,/]+'))
            .any(
              (word) =>
                  !word.startsWith('{{') &&
                  _mayExpandTo(word, const ['secret', 'secrets']),
            )) {
      return const _SegmentResult(
        RiskCategory.secretRead,
        reason: '`kubectl get secret` prints the secret values',
      );
    }
    // `env` is stripped from [s] as a wrapper, so a bare one is only seen raw.
    if (_bareEnvDump.hasMatch(s) || _bareEnvDump.hasMatch(segment)) {
      return const _SegmentResult(
        RiskCategory.secretRead,
        reason:
            'dumps the full process environment, which often carries secrets',
      );
    }
    return null;
  }

  // -- interactive ----------------------------------------------------------

  static final RegExp _interactiveEditor = RegExp(
    r'^\s*(?:vim|vi|nvim|nano|emacs)\b',
    caseSensitive: false,
  );
  static final RegExp _lessMore = RegExp(
    r'^\s*(?:less|more)\b',
    caseSensitive: false,
  );
  static final RegExp _htopLead = RegExp(r'^\s*htop\b', caseSensitive: false);
  static final RegExp _topLead = RegExp(
    r'^\s*top(?=\s|$)',
    caseSensitive: false,
  );
  static final RegExp _batchFlag = RegExp(r'-b\b', caseSensitive: false);
  static final RegExp _tailLead = RegExp(
    r'^\s*tail(?=\s|$)',
    caseSensitive: false,
  );
  static final RegExp _followFlag = RegExp(
    r'-f\b|--follow\b',
    caseSensitive: false,
  );
  static final RegExp _mysqlLead = RegExp(r'^\s*mysql\b', caseSensitive: false);
  static final RegExp _mysqlExecuteFlag = RegExp(
    r'-e\b|--execute\b',
    caseSensitive: false,
  );
  static final RegExp _psqlLead = RegExp(r'^\s*psql\b', caseSensitive: false);
  static final RegExp _psqlCommandFlag = RegExp(
    r'-c\b|--command\b',
    caseSensitive: false,
  );
  static final RegExp _tmuxLead = RegExp(r'^\s*tmux\b', caseSensitive: false);
  static final RegExp _sshBare = RegExp(
    r'^\s*ssh\b(?:\s+-{1,2}\S+)*\s+\S+\s*$',
    caseSensitive: false,
  );

  /// `sudo vim` is still `vim`. Only bare flags are skipped; `sudo -u bob
  /// vim` keeps its user argument in front and falls through to privilege,
  /// which is the stricter of the two outcomes anyway.
  static final RegExp _privilegeStrip = RegExp(
    r'^\s*(?:sudo|doas)\b(?:\s+-\S+)*\s+',
    caseSensitive: false,
  );

  _SegmentResult? _checkInteractive(String segment) {
    final s = segment.replaceFirst(_privilegeStrip, '');
    if (_interactiveEditor.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason:
            'opens an interactive terminal editor and blocks the session. '
            'Read the file with `cat` instead, or write it with a heredoc '
            '(`cat > file <<EOF … EOF`) through run_command',
        batchAlternative: 'cat <file>',
      );
    }
    if (_lessMore.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason: 'is an interactive pager and blocks the session',
        batchAlternative: 'cat <file>',
      );
    }
    if (_htopLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason: 'has no batch mode and blocks the session',
        batchAlternative: 'top -b -n1',
      );
    }
    if (_topLead.hasMatch(s) && !_batchFlag.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason: 'runs interactively and blocks the session without `-b`',
        batchAlternative: 'top -b -n1',
      );
    }
    if (_tailLead.hasMatch(s) && _followFlag.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason: 'follows forever with `-f` and blocks the session',
        batchAlternative: 'tail -n 200',
      );
    }
    if (_mysqlLead.hasMatch(s) && !_mysqlExecuteFlag.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason: 'drops into an interactive prompt with no `-e`',
        batchAlternative: 'mysql -e "…"',
      );
    }
    if (_psqlLead.hasMatch(s) && !_psqlCommandFlag.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason: 'drops into an interactive prompt with no `-c`',
        batchAlternative: 'psql -c "…"',
      );
    }
    if (_tmuxLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason:
            'multiplexes an interactive terminal and blocks the session. '
            'tmux exists to hold an interactive terminal open, so it has no '
            'batch form: run the underlying command directly instead of '
            'inside a multiplexer',
      );
    }
    if (_sshBare.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.interactive,
        reason:
            'with no remote command opens a second interactive session '
            'inside this one, which has no batch form: run the command '
            'directly on the target host through its own session instead of '
            'nesting ssh',
      );
    }
    return null;
  }

  // -- destructiveFs --------------------------------------------------------

  static final RegExp _rmLead = RegExp(r'^\s*rm\b', caseSensitive: false);
  static final RegExp _shredLead = RegExp(r'^\s*shred\b', caseSensitive: false);
  static final RegExp _mkfsLead = RegExp(
    r'^\s*mkfs(?:\.\w+)?\b',
    caseSensitive: false,
  );
  static final RegExp _ddToDevice = RegExp(
    r'\bdd\b.*\bof=/dev/',
    caseSensitive: false,
  );
  static final RegExp _redirectToDevice = RegExp(
    r'>\s*/dev/(?:sd|nvme|hd)\w*',
    caseSensitive: false,
  );
  static final RegExp _truncateToZero = RegExp(
    r'\btruncate\b.*(?:-s\s*0\b|--size[= ]0\b)',
    caseSensitive: false,
  );
  static final RegExp _findDelete = RegExp(
    r'\bfind\b.*-delete\b',
    caseSensitive: false,
  );
  static final RegExp _findExecRm = RegExp(
    r'\bfind\b.*-exec\b.*\brm\b',
    caseSensitive: false,
  );
  // `-i` alone or bundled with other flags (`-Ei`, `-ni.bak`).
  static final RegExp _sedInPlace = RegExp(
    r'\bsed\b.*(?:\s-[A-Za-z]*i|--in-place\b)',
    caseSensitive: false,
  );
  static final RegExp _journalctlVacuum = RegExp(
    r'\bjournalctl\b.*--vacuum',
    caseSensitive: false,
  );

  _SegmentResult? _checkDestructiveFs(String s, {bool sedInPlace = true}) {
    if (_rmLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: 'deletes files (`rm`)',
      );
    }
    if (_shredLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: 'overwrites and deletes a file beyond recovery (`shred`)',
      );
    }
    if (_mkfsLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: 'formats a filesystem, destroying everything on it (`mkfs`)',
      );
    }
    if (_ddToDevice.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: 'writes raw data straight to a block device (`dd of=/dev/…`)',
      );
    }
    if (_redirectToDevice.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: 'redirects output straight onto a block device',
      );
    }
    if (_truncateToZero.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: 'truncates a file to zero bytes, discarding its contents',
      );
    }
    if (_findDelete.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: '`find … -delete` removes every file it matches',
      );
    }
    if (_findExecRm.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: '`find … -exec rm` removes every file it matches',
      );
    }
    if (sedInPlace && _sedInPlace.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: '`sed -i` overwrites the file in place',
      );
    }
    if (_journalctlVacuum.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.destructiveFs,
        reason: '`journalctl --vacuum…` permanently deletes stored logs',
      );
    }
    return null;
  }

  // -- serviceControl ---------------------------------------------------

  static final RegExp _systemctlMutate = RegExp(
    r'\bsystemctl\b.*\b(?:stop|restart|disable|mask)\b',
    caseSensitive: false,
  );
  static final RegExp _serviceMutate = RegExp(
    r'^\s*service\b.*\b(?:stop|restart)\b',
    caseSensitive: false,
  );
  static final RegExp _powerLead = RegExp(
    r'^\s*(?:reboot|shutdown|halt)\b',
    caseSensitive: false,
  );
  static final RegExp _initZero = RegExp(
    r'^\s*init\s+0\b',
    caseSensitive: false,
  );

  _SegmentResult? _checkServiceControl(String s) {
    if (_systemctlMutate.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.serviceControl,
        reason: 'stops, restarts, disables or masks a system service',
      );
    }
    if (_serviceMutate.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.serviceControl,
        reason: 'stops or restarts a system service',
      );
    }
    if (_powerLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.serviceControl,
        reason: 'reboots, shuts down or halts the machine',
      );
    }
    if (_initZero.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.serviceControl,
        reason: '`init 0` halts the machine',
      );
    }
    return null;
  }

  // -- package --------------------------------------------------------------

  static final RegExp _pkgManagerMutate = RegExp(
    r'\b(?:apt|apt-get|yum|dnf|apk|pacman)\b.*\b(?:install|remove|purge)\b',
    caseSensitive: false,
  );
  static final RegExp _pipInstall = RegExp(
    r'\bpip3?\b.*\binstall\b',
    caseSensitive: false,
  );
  static final RegExp _npmGlobalInstall = RegExp(
    r'\bnpm\b.*\b(?:i|install)\b.*(?:-g\b|--global\b)',
    caseSensitive: false,
  );

  _SegmentResult? _checkPackage(String s) {
    if (_pkgManagerMutate.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.package,
        reason: 'installs or removes a system package',
      );
    }
    if (_pipInstall.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.package,
        reason: 'installs a Python package (`pip install`)',
      );
    }
    if (_npmGlobalInstall.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.package,
        reason: 'installs an npm package globally',
      );
    }
    return null;
  }

  // -- identityPerm -----------------------------------------------------

  static final RegExp _identityLead = RegExp(
    r'^\s*(?:useradd|userdel|usermod|passwd|visudo)\b',
    caseSensitive: false,
  );
  static final RegExp _chownLead = RegExp(r'^\s*chown\b', caseSensitive: false);
  static final RegExp _chmod777 = RegExp(
    r'\bchmod\b.*\b777\b',
    caseSensitive: false,
  );

  _SegmentResult? _checkIdentityPerm(String s) {
    if (_identityLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.identityPerm,
        reason: 'changes a user account or sudo configuration',
      );
    }
    if (_chownLead.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.identityPerm,
        reason: 'changes file ownership',
      );
    }
    if (_chmod777.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.identityPerm,
        reason: '`chmod 777` opens a file or directory to everyone',
      );
    }
    return null;
  }

  // -- networkFw --------------------------------------------------------

  static final RegExp _iptablesFlush = RegExp(r'\biptables\b.*-F\b');
  static final RegExp _nftFlush = RegExp(
    r'\bnft\b.*\bflush\b',
    caseSensitive: false,
  );
  static final RegExp _ufwDisable = RegExp(
    r'\bufw\b.*\bdisable\b',
    caseSensitive: false,
  );
  static final RegExp _firewalldRemove = RegExp(
    r'\bfirewall-cmd\b.*--remove',
    caseSensitive: false,
  );

  _SegmentResult? _checkNetworkFw(String s) {
    if (_iptablesFlush.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.networkFw,
        reason: '`iptables -F` flushes every firewall rule',
      );
    }
    if (_nftFlush.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.networkFw,
        reason: '`nft flush` clears the nftables ruleset',
      );
    }
    if (_ufwDisable.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.networkFw,
        reason: '`ufw disable` turns the firewall off',
      );
    }
    if (_firewalldRemove.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.networkFw,
        reason: 'removes a firewalld rule',
      );
    }
    return null;
  }

  // -- database -----------------------------------------------------------

  static final RegExp _sqlDrop = RegExp(
    r'\bDROP\s+(?:TABLE|DATABASE|SCHEMA|INDEX|VIEW)\b',
    caseSensitive: false,
  );
  static final RegExp _sqlTruncate = RegExp(
    r'\bTRUNCATE\b',
    caseSensitive: false,
  );
  static final RegExp _sqlDeleteFrom = RegExp(
    r'\bDELETE\s+FROM\b',
    caseSensitive: false,
  );
  static final RegExp _sqlWhere = RegExp(r'\bWHERE\b', caseSensitive: false);
  static final RegExp _mysqlExecute = RegExp(
    r'^\s*mysql\b.*(?:-e\b|--execute\b)',
    caseSensitive: false,
  );
  static final RegExp _psqlCommand = RegExp(
    r'^\s*psql\b.*(?:-c\b|--command\b)',
    caseSensitive: false,
  );

  _SegmentResult? _checkDatabase(String s) {
    if (_sqlDrop.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.database,
        reason: 'SQL `DROP` permanently removes a table, database or index',
      );
    }
    if (_sqlTruncate.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.database,
        reason: 'SQL `TRUNCATE` empties a table with no way back',
      );
    }
    if (_sqlDeleteFrom.hasMatch(s) && !_sqlWhere.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.database,
        reason: 'SQL `DELETE` with no `WHERE` clause removes every row',
      );
    }
    if (_mysqlExecute.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.database,
        reason: 'runs a non-interactive SQL statement via `mysql -e`',
      );
    }
    if (_psqlCommand.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.database,
        reason: 'runs a non-interactive SQL statement via `psql -c`',
      );
    }
    return null;
  }

  // -- vcs ------------------------------------------------------------------

  static final RegExp _gitForcePush = RegExp(
    r'\bgit\b.*\bpush\b.*(?:--force\b|-f\b)',
    caseSensitive: false,
  );
  static final RegExp _gitResetHard = RegExp(
    r'\bgit\b.*\breset\b.*--hard\b',
    caseSensitive: false,
  );
  static final RegExp _gitCleanForce = RegExp(
    r'\bgit\b.*\bclean\b.*-f',
    caseSensitive: false,
  );

  _SegmentResult? _checkVcs(String s) {
    if (_gitForcePush.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.vcs,
        reason: '`git push --force` overwrites remote history',
      );
    }
    if (_gitResetHard.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.vcs,
        reason: '`git reset --hard` discards uncommitted work',
      );
    }
    if (_gitCleanForce.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.vcs,
        reason: '`git clean -f` deletes untracked files',
      );
    }
    return null;
  }

  // -- container --------------------------------------------------------

  static final RegExp _dockerRemove = RegExp(
    r'\bdocker\b.*\b(?:rm|rmi)\b',
    caseSensitive: false,
  );
  static final RegExp _dockerSystemPrune = RegExp(
    r'\bdocker\b.*\bsystem\b.*\bprune\b',
    caseSensitive: false,
  );
  static final RegExp _dockerComposeDownVolumes = RegExp(
    r'\bdocker\b.*\bcompose\b.*\bdown\b.*(?:-v\b|--volumes\b)',
    caseSensitive: false,
  );
  static final RegExp _dockerResourcePrune = RegExp(
    r'\bdocker\b.*\b(?:network|volume|image)\b.*\bprune\b',
    caseSensitive: false,
  );
  static final RegExp _kubectlDelete = RegExp(
    r'\bkubectl\b.*\bdelete\b',
    caseSensitive: false,
  );

  _SegmentResult? _checkContainer(String s) {
    if (_dockerRemove.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.container,
        reason: 'removes a container or image (`docker rm`/`rmi`)',
      );
    }
    if (_dockerSystemPrune.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.container,
        reason:
            '`docker system prune` removes unused containers, images and networks',
      );
    }
    if (_dockerComposeDownVolumes.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.container,
        reason: '`docker compose down -v` also deletes named volumes',
      );
    }
    if (_dockerResourcePrune.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.container,
        reason: 'prunes docker networks, volumes or images',
      );
    }
    if (_kubectlDelete.hasMatch(s)) {
      return const _SegmentResult(
        RiskCategory.container,
        reason: '`kubectl delete` removes a cluster object',
      );
    }
    return null;
  }
}

/// One command segment's outcome, before it is compared against the other
/// segments of a compound command.
class _SegmentResult {
  final RiskCategory category;
  final String? reason;
  final String? batchAlternative;

  const _SegmentResult(this.category, {this.reason, this.batchAlternative});
}
