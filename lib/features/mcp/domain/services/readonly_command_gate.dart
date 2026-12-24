import '../models/mcp_enums.dart';
import '../models/mcp_models.dart';

/// Decides whether a command is [RiskCategory.readonlySafe], the one category
/// that runs without asking in every access mode.
///
/// It fails closed. The command is split into words the way a POSIX shell
/// does, and anything the lexer does not read exactly (an expansion, an
/// escape, a brace, a subshell, a here-document, `&>`, …) is refused, because
/// dash, bash and friends disagree on it or only build the real words at run
/// time. What is left has to be on the tables below: a command that is known
/// to only read, with options that are each known to only read. An unknown
/// option is a refusal, which also covers GNU's abbreviated long options
/// (`--outp`) and a dangerous letter bundled into a short cluster.
///
/// To add an option, check it on GNU, BSD and busybox: it must not write a
/// file, run a program, change system state, or print a file it is handed.
///
/// [cwd] is the directory the command starts in, empty when unknown.
/// [isSecretPath] tells whether a path names credential material.
CommandClassification classifyReadonly(
  String command, {
  required String cwd,
  required bool Function(String path) isSecretPath,
}) {
  final lexer = _Lexer(command);
  final problem = lexer.run();
  if (problem != null) return _refuse(problem);

  // Every directory a relative path may be resolved against: a `cd` can fail,
  // or sit in a pipeline, so the directories before it stay candidates.
  final dirs = <String>{cwd};
  var secret = false;
  String? reason;
  for (final cmd in lexer.commands) {
    final (error, read) = _checkCommand(cmd);
    reason ??= error;
    for (final path in [...read, ...cmd.inputs.map((w) => w.text)]) {
      for (final dir in dirs) {
        final full = _resolve(dir, path);
        if (full == null) {
          reason ??= 'reads a path relative to an unknown directory';
        } else if (isSecretPath(path) || isSecretPath(full)) {
          secret = true;
        } else if (_specialFile(full)) {
          reason ??= 'reads a device or another process\'s files';
        }
      }
    }
    if (cmd.name == 'cd') {
      final target = cmd.words.length > 1 ? cmd.words[1].text : null;
      dirs.addAll([
        for (final dir in dirs.toList())
          target == null ? '' : _resolve(dir, target) ?? '',
      ]);
      if (dirs.length > 16) reason ??= 'changes directory too many times';
    }
  }
  if (secret) {
    return const CommandClassification(
      RiskCategory.secretRead,
      reason: 'reads a path that typically holds credential material',
    );
  }
  return reason == null
      ? const CommandClassification(RiskCategory.readonlySafe)
      : _refuse(reason);
}

CommandClassification _refuse(String reason) => CommandClassification(
  RiskCategory.unclassified,
  reason: '$reason; treated as risky by default',
);

// ---------------------------------------------------------------------
// Lexer
// ---------------------------------------------------------------------

class _Word {
  /// The word with its quotes removed.
  final String text;
  final bool quoted;

  /// Holds an unquoted `*`, `?` or `[`. Never the first character.
  final bool glob;

  const _Word(this.text, {required this.quoted, required this.glob});
}

class _Command {
  final List<_Word> words;

  /// Targets of `<`.
  final List<_Word> inputs;

  /// The source text, for the rules that read a whole command.
  final String raw;

  const _Command(this.words, this.inputs, this.raw);

  String get name => words.first.text;
}

class _Lexer {
  final String src;
  final List<_Command> commands = [];

  _Lexer(this.src);

  List<_Word> _words = [];
  List<_Word> _inputs = [];
  int _start = 0;

  StringBuffer? _text;
  bool _quoted = false;
  bool _glob = false;

  /// `<` or `>` while its target word is still to come.
  String? _redirect;

  static const _syntax = 'uses shell syntax the classifier does not read';
  static final RegExp _digits = RegExp(r'^\d+$');
  static final RegExp _alnum = RegExp(r'[A-Za-z0-9]');

  /// Fills [commands]; returns why the text cannot be read exactly, or null.
  String? run() {
    for (var i = 0; i < src.length; i++) {
      final c = src[i];
      final next = i + 1 < src.length ? src[i + 1] : '';
      final code = src.codeUnitAt(i);
      if (code > 0x7e || (code < 0x20 && c != '\t' && c != '\n')) {
        return 'holds a control or non-ASCII character outside quotes';
      }
      switch (c) {
        case ' ' || '\t':
          if (_endWord() case final problem?) return problem;
        case '\n' || ';':
          if (_endCommand(i, i + 1) case final problem?) return problem;
        case '|' || '&':
          // `&>` is a redirect in bash and a background `&` in dash; `|&`
          // only exists in bash.
          if (next == '>' || (c == '|' && next == '&')) {
            return '$_syntax (`$c$next`)';
          }
          final width = next == c ? 2 : 1;
          if (src.startsWith('$c$c$c', i)) return '$_syntax (`$c$c$c`)';
          if (_endCommand(i, i + width) case final problem?) return problem;
          i += width - 1;
        case "'" || '"':
          final close = src.indexOf(c, i + 1);
          if (close < 0) return '$_syntax (an unclosed quote)';
          final body = src.substring(i + 1, close);
          final bad = (c == '"' ? _badInDouble : _badInSingle).stringMatch(
            body,
          );
          if (bad != null) return '$_syntax (`${bad.trim()}` in quotes)';
          (_text ??= StringBuffer()).write(body);
          _quoted = true;
          i = close;
        case '<' || '>':
          final (skip, problem) = _operator(i, c);
          if (problem != null) return problem;
          i += skip;
        case '#' when _text == null:
          return '$_syntax (a comment)';
        case '~' when i == 0 || !_alnum.hasMatch(src[i - 1]):
          return '$_syntax (`~`)';
        case r'$' || '`' || r'\' || '{' || '}' || '(' || ')':
          return '$_syntax (`$c`)';
        case '*' || '?' || '[':
          // A file can be called `-delete`, so a word that starts with a
          // glob can expand to an option.
          if (_text?.isEmpty ?? true) {
            return 'starts a word with a glob, which can expand to an option '
                '(write `./*` instead of `*`)';
          }
          _glob = true;
          _text!.write(c);
        default:
          (_text ??= StringBuffer()).write(c);
      }
    }
    return _endCommand(src.length, src.length);
  }

  // The operators are refused inside quotes too: the risk checks of
  // `CommandClassifier` split the text on them without reading quotes.
  static final RegExp _badInSingle = RegExp(r'[;|&>\x00-\x08\x0a-\x1f\x7f]');
  static final RegExp _badInDouble = RegExp(
    r'[;|&>\x00-\x08\x0a-\x1f\x7f$`\\{]',
  );

  String? _endWord() {
    final text = _text;
    if (text == null) return null;
    final word = _Word(text.toString(), quoted: _quoted, glob: _glob);
    _text = null;
    _quoted = _glob = false;
    if (word.glob && word.text.startsWith('-')) {
      return 'uses a glob in an option';
    }
    switch (_redirect) {
      case null:
        _words.add(word);
      case '<':
        if (word.glob) return '$_syntax (a glob as a redirect target)';
        _inputs.add(word);
      default:
        if (word.quoted || word.text != '/dev/null') return _writes;
    }
    _redirect = null;
    return null;
  }

  static const _writes =
      'redirects output into a file, so it writes rather than reads';

  String? _endCommand(int end, int next) {
    if (_endWord() case final problem?) return problem;
    if (_redirect != null) return '$_syntax (a redirect without a target)';
    if (_words.isNotEmpty) {
      commands.add(_Command(_words, _inputs, src.substring(_start, end)));
    } else if (_inputs.isNotEmpty) {
      return '$_syntax (a redirect without a command)';
    }
    _words = [];
    _inputs = [];
    _start = next;
    return null;
  }

  /// Reads the redirect operator at [i]. Returns how many characters after
  /// it were consumed, or why it is refused. Only `<`, `>`, `>>` and
  /// `>&1` / `>&2` are read.
  (int, String?) _operator(int i, String c) {
    // `2>`: a single digit glued to the operator is a descriptor. dash and
    // bash disagree on a longer one.
    if (!_quoted && _digits.hasMatch(_text?.toString() ?? '')) {
      if (_text!.length > 1) return (0, '$_syntax (a long descriptor)');
      _text = null;
    }
    // A redirect in front of the command (`>P ls`) or glued to its name.
    if (_words.isEmpty ||
        (_text != null &&
            _words.length == 1 &&
            _withSubcommand.contains(_words.first.text))) {
      return (0, '$_syntax (a redirect before the end of the command name)');
    }
    if (_endWord() case final problem?) return (0, problem);
    if (_redirect != null) return (0, '$_syntax (two redirects in a row)');

    final rest = src.substring(i + 1);
    if (c == '>') {
      if (_toDescriptor.hasMatch(rest)) return (2, null);
      if (rest.startsWith('&') || rest.startsWith('|')) return (0, _writes);
    } else if (rest.startsWith(RegExp('[<&>]'))) {
      return (0, '$_syntax (`<${rest[0]}`)');
    }
    _redirect = c;
    return (c == '>' && rest.startsWith('>') ? 1 : 0, null);
  }

  static final RegExp _toDescriptor = RegExp(r'^&[12](?=[\s;|&<>]|$)');
}

// ---------------------------------------------------------------------
// Paths
// ---------------------------------------------------------------------

/// [path] seen from [dir], with `.`, `..` and doubled slashes removed, or
/// null when that needs a directory that is not known.
String? _resolve(String dir, String path) {
  final absolute = path.startsWith('/') || dir.startsWith('/');
  final parts = <String>[];
  for (final part in (path.startsWith('/') ? path : '$dir/$path').split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part != '..') {
      parts.add(part);
    } else if (parts.isNotEmpty) {
      parts.removeLast();
    } else if (!absolute) {
      return null;
    }
  }
  return '${absolute ? '/' : ''}${parts.join('/')}';
}

final RegExp _globChar = RegExp(r'[*?[]');
final RegExp _kernelStreams = RegExp(
  r'^/sys/(?:kernel|[^/]*[*?[][^/]*)/(?:debug|tracing|[^/]*[*?[])',
);
final RegExp _processDir = RegExp(r'^(?:\d+|self|thread-self|.*[*?[].*)$');
const _processFiles = {
  'cgroup', 'cmdline', 'comm', 'io', 'limits', 'loginuid', 'mountinfo', //
  'mounts', 'oom_score', 'oom_score_adj', 'sched', 'schedstat', 'smaps',
  'smaps_rollup', 'stat', 'statm', 'status', 'wchan',
};

/// Whether reading [path] is more than reading a file: a raw disk or a
/// watchdog under `/dev`, another process's memory or open files under
/// `/proc`, a kernel stream that is consumed by reading it.
bool _specialFile(String path) {
  if (!path.startsWith('/') || path == '/dev/null') return false;
  final parts = path.substring(1).split('/');
  if (parts.first.contains(_globChar) || parts.first == 'dev') return true;
  if (_kernelStreams.hasMatch(path)) return true;
  if (parts.first != 'proc' || parts.length < 2) return false;
  if (_processDir.hasMatch(parts[1])) {
    return parts.length != 3 || !_processFiles.contains(parts[2]);
  }
  return parts[1] == 'kcore' || parts[1] == 'kmsg';
}

// ---------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------

/// The options and operands of one command that are known to only read.
class _Spec {
  /// Short options without an argument.
  final String flags;

  /// Short options that take the rest of the cluster or the next word.
  final String valued;

  /// Short options whose argument is optional, so only ever attached.
  final String attached;

  /// Long options, space separated: `name`, `name=` (needs a value) or
  /// `name?` (takes one after `=` only).
  final String long;

  /// Whether words that are not options are accepted.
  final bool operands;

  /// Whether the operands are files whose contents are printed.
  final bool reads;

  const _Spec({
    this.flags = '',
    this.valued = '',
    this.attached = '',
    this.long = '',
    this.operands = true,
    this.reads = false,
  });
}

const _grep = _Spec(
  // No `-r`/`-R`/`-d`: a recursive read opens files the command never names.
  // No `-f`: it takes a file.
  flags: 'abcEFGHhiLlnoPqsvwxz0123456789',
  valued: 'eABCm',
  long:
      'after-context= basic-regexp before-context= byte-offset color? colour? '
      'context= count extended-regexp files-with-matches files-without-match '
      'fixed-strings ignore-case invert-match line-number line-regexp '
      'max-count= no-filename no-messages null null-data only-matching '
      'perl-regexp quiet regexp= silent text with-filename word-regexp',
  reads: true,
);

/// `git` is not here on purpose: `git status`, `diff` and `log` run programs
/// named in the config of the repository they stand in (`core.fsmonitor`,
/// `diff.external`, `gpg.program`). Neither is `docker compose`, which runs
/// `git` to fetch a remote `include:` from the compose file, nor
/// `kubectl --kubeconfig`, which runs credential plugins.
const _specs = <String, _Spec>{
  'basename': _Spec(flags: 'az', valued: 's', long: 'multiple suffix= zero'),
  'cat': _Spec(
    flags: 'AbeEnstTuv',
    long:
        'number number-nonblank show-all show-ends show-nonprinting '
        'show-tabs squeeze-blank',
    reads: true,
  ),
  'cut': _Spec(
    flags: 'nsz',
    valued: 'bcdf',
    long:
        'bytes= characters= complement delimiter= fields= only-delimited '
        'output-delimiter= zero-terminated',
    reads: true,
  ),
  'date': _Spec(
    flags: 'uR',
    valued: 'dr',
    attached: 'I',
    long: 'date= iso-8601? reference= rfc-3339= rfc-email universal utc',
  ),
  'df': _Spec(
    flags: 'aghHiklmPT',
    valued: 'Btx',
    long:
        'all block-size= exclude-type= human-readable inodes local output? '
        'portability print-type si total type=',
  ),
  'dirname': _Spec(flags: 'z', long: 'zero'),
  'docker inspect': _Spec(flags: 's', valued: 'f', long: 'format= size type='),
  'docker logs': _Spec(
    flags: 't',
    valued: 'n',
    long: 'details since= tail= timestamps until=',
  ),
  'docker ps': _Spec(
    flags: 'alqs',
    valued: 'fn',
    long: 'all filter= format= last= latest no-trunc quiet size',
    operands: false,
  ),
  'du': _Spec(
    flags: '0abcDhHkLlmPSsx',
    valued: 'Bdt',
    long:
        'all apparent-size block-size= bytes dereference exclude= '
        'human-readable max-depth= null one-file-system separate-dirs si '
        'summarize threshold= total',
  ),
  'egrep': _grep,
  'fgrep': _grep,
  'free': _Spec(
    flags: 'bghklmtvw',
    long: 'bytes giga human kilo lohi mega si total wide',
    operands: false,
  ),
  'grep': _grep,
  'head': _Spec(
    flags: 'qvz0123456789',
    valued: 'cn',
    long: 'bytes= lines= quiet silent verbose zero-terminated',
    reads: true,
  ),
  'hostname': _Spec(
    flags: 'aAdfiIs',
    long: 'alias all-fqdns all-ip-addresses domain fqdn ip-address long short',
    operands: false,
  ),
  'id': _Spec(flags: 'Ggnruz', long: 'group groups name real user zero'),
  'journalctl': _Spec(
    flags: 'aekNqrx0123456789',
    valued: 'FgopStuU',
    attached: 'bn',
    long:
        'all boot? case-sensitive? catalog disk-usage dmesg facility= field= '
        'fields full grep= identifier= lines? list-boots no-full no-hostname '
        'no-pager no-tail output= output-fields= pager-end priority= quiet '
        'reverse since= system unit= until= user user-unit= utc',
  ),
  'kubectl describe': _kubectl,
  'kubectl get': _kubectl,
  'kubectl logs': _kubectl,
  'ls': _Spec(
    flags: '1aAbBcCdfFgGhHiklLmnNopqQrRsStuUvxXZ',
    long:
        'all almost-all block-size= classify? color? dereference directory '
        'file-type format= full-time group-directories-first human-readable '
        'inode no-group numeric-uid-gid recursive reverse si size sort= '
        'time= time-style=',
  ),
  'nl': _Spec(flags: 'p', valued: 'bdfhilnsvw', reads: true),
  'pwd': _Spec(flags: 'LP', operands: false),
  'realpath': _Spec(
    flags: 'eLmPqsz',
    long:
        'canonicalize-existing canonicalize-missing logical no-symlinks '
        'physical quiet relative-base= relative-to= strip zero',
  ),
  'seq': _Spec(
    flags: 'w0123456789',
    valued: 's',
    long: 'equal-width separator=',
  ),
  'sort': _Spec(
    // No `-o`, `--output`, `--compress-program`, `-T` or `--files0-from`.
    flags: 'bcCdfghimMnrRsuVz',
    valued: 'kt',
    long:
        'dictionary-order field-separator= general-numeric-sort '
        'human-numeric-sort ignore-case ignore-leading-blanks key= merge '
        'month-sort numeric-sort reverse stable unique version-sort '
        'zero-terminated',
    reads: true,
  ),
  'stat': _Spec(
    flags: 'fLtx',
    valued: 'c',
    long: 'dereference file-system format= printf= terse',
  ),
  'systemctl status': _Spec(
    flags: 'alq',
    valued: 'no',
    long: 'all full lines= no-legend no-pager output= plain quiet system user',
  ),
  'tac': _Spec(
    flags: 'br',
    valued: 's',
    long: 'before regex separator=',
    reads: true,
  ),
  'tail': _Spec(
    flags: 'qrvz0123456789',
    valued: 'cn',
    long: 'bytes= lines= quiet silent verbose zero-terminated',
    reads: true,
  ),
  // procps 4 creates an empty `~/.config/procps` here; nothing else is
  // written, and `top -b` is what a refused `top` is told to use instead.
  'top': _Spec(flags: '1bciHS', valued: 'dnopuUw', operands: false),
  'tr': _Spec(
    flags: 'cCdst',
    long: 'complement delete squeeze-repeats truncate-set1',
  ),
  'type': _Spec(),
  'uname': _Spec(
    flags: 'aimnoprsv',
    long:
        'all hardware-platform kernel-name kernel-release kernel-version '
        'machine nodename operating-system processor',
    operands: false,
  ),
  // Flags only: `uniq IN OUT` writes OUT.
  'uniq': _Spec(flags: 'cdDiuz', operands: false),
  'uptime': _Spec(flags: 'ps', long: 'pretty since', operands: false),
  'wc': _Spec(
    flags: 'cLlmw',
    long: 'bytes chars lines max-line-length words',
    reads: true,
  ),
  'which': _Spec(flags: 'a', long: 'all'),
  'whoami': _Spec(operands: false),
};

const _kubectl = _Spec(
  flags: 'Ap',
  valued: 'clno',
  long:
      'all-containers all-namespaces container= context= field-selector= '
      'namespace= no-headers output= prefix previous selector= show-labels '
      'since= sort-by= tail= timestamps',
);

/// Listed in [_specs] together with their first argument.
const _withSubcommand = {'docker', 'kubectl', 'systemctl'};

final RegExp _number = RegExp(r'^-\d+$');

/// Why [args] go beyond [spec], or null, and the operands.
(String?, List<_Word>) _parse(_Spec spec, List<_Word> args) {
  final operands = <_Word>[];
  final long = ' ${spec.long} ';
  for (var i = 0; i < args.length; i++) {
    final word = args[i];
    final text = word.text;

    // The value of the option at [i]. One that looks like an option is
    // refused: a platform where the option takes no value would run it.
    String? takeValue() {
      if (++i >= args.length) return 'is missing the value of `$text`';
      final value = args[i];
      return value.glob ||
              (value.text.startsWith('-') && !_number.hasMatch(value.text))
          ? 'has an unclear value for `$text`'
          : null;
    }

    if (text == '--') {
      operands.addAll(args.skip(i + 1));
      if (operands.any((w) => w.text.startsWith('-'))) {
        return ('has a file name that looks like an option', operands);
      }
      break;
    }
    String? problem;
    if (!text.startsWith('-') || text == '-') {
      operands.add(word);
    } else if (text.startsWith('--')) {
      final equals = text.indexOf('=');
      final name = text.substring(2, equals < 0 ? null : equals);
      if (name.contains(RegExp('[^a-z0-9-]'))) {
        problem = _unknown(text);
      } else if (long.contains(' $name= ')) {
        if (equals < 0) problem = takeValue();
      } else if (!long.contains(' $name? ') &&
          (equals >= 0 || !long.contains(' $name '))) {
        problem = _unknown(text);
      }
    } else {
      for (var j = 1; j < text.length; j++) {
        if (spec.flags.contains(text[j])) continue;
        if (spec.valued.contains(text[j])) {
          if (j == text.length - 1) problem = takeValue();
        } else if (!spec.attached.contains(text[j])) {
          problem = _unknown(text);
        }
        break;
      }
    }
    if (problem != null) return (problem, operands);
  }
  if (!spec.operands && operands.isNotEmpty) {
    return ('is given `${operands.first.text}`, which may change', operands);
  }
  return (null, operands);
}

String _unknown(String option) =>
    'has `$option`, which is not known to only read';

/// Why [cmd] is not known to only read, or null, and the paths whose
/// contents it prints.
(String?, Iterable<String>) _checkCommand(_Command cmd) {
  var name = cmd.name;
  var args = cmd.words.sublist(1);
  if (cmd.words.first.quoted || cmd.words.first.glob) {
    return ('hides its command name behind quotes or a glob', const []);
  }
  if (_withSubcommand.contains(name) && args.isNotEmpty && !args.first.quoted) {
    name = '$name ${args.first.text}';
    args = args.sublist(1);
  }

  var reads = false;
  List<_Word> operands = args;
  String? problem;
  switch (name) {
    case 'echo':
      break;
    case 'printf':
      // `-v` and `%n` assign a shell variable (`PATH`), and some shells
      // evaluate the argument of a numeric conversion.
      if (args.isEmpty ||
          args.any((w) => w.glob) ||
          args.first.text.startsWith('-') ||
          args.first.text.replaceAll(_plainConversion, '').contains('%')) {
        problem = 'is only read with plain `%s` conversions';
      }
    case 'cd':
      if (args.length > 1 ||
          args.any((w) => w.glob || w.text.startsWith('-'))) {
        problem = 'is only read with one plain directory';
      }
    case 'find':
      problem = _checkFind(args);
    case 'ps':
      if (!psOnlyLists(cmd.words.map((w) => w.text).join(' '))) {
        problem = 'has options that can print process environments';
      }
    case 'sed':
      reads = true;
      if (!_sedPlain.hasMatch(cmd.raw) || _sedBracket.hasMatch(cmd.raw)) {
        problem = 'has a script that is not known to only print';
      }
    default:
      final spec = _specs[name];
      if (spec == null) {
        return ('runs `$name`, which is not on the read-only list', const []);
      }
      reads = spec.reads;
      (problem, operands) = _parse(spec, args);
      problem ??= switch (name) {
        // `date 0101…` sets the clock, and so does BSD `-d NUMBER`.
        'date'
            when operands.length > 1 ||
                operands.any((w) => w.glob || !w.text.startsWith('+')) ||
                args.any((w) => _dateNumber.hasMatch(w.text)) =>
          'may set the clock',
        // A glob can name `secrets`; `-o go-template-file=F` prints F.
        'kubectl get' || 'kubectl describe' || 'kubectl logs'
            when args.any((w) => w.glob || w.text.contains('-file')) =>
          'may read more than it names',
        'uniq'
            when args.any((w) => w.quoted || w.text == '--') ||
                cmd.raw.contains(RegExp('[<>]')) =>
          'is only read with plain flags, inside a pipe',
        'sort' when args.any((w) => _sortOutput.hasMatch(w.text)) =>
          'may write a file (`-o`)',
        _ => null,
      };
  }
  return (
    problem == null ? null : '`$name` $problem',
    reads ? operands.map((w) => w.text) : const [],
  );
}

final RegExp _plainConversion = RegExp(r'%%|%-?\d*(?:\.\d+)?[sb]');
final RegExp _dateNumber = RegExp(r'^(?:-\w*d|--date=)?\s*[+-]?\d+\s*$');
final RegExp _sortOutput = RegExp(r'^-[A-Za-z]*o');

// -- ps -----------------------------------------------------------------

const _psRest = r'|-[fFl]?p \d[\d,]*|--sort[= ][-+\w%,]+|--no-headers?';
const _psFormat = r'(?!\S*env)[\w%,:=.-]+';

/// `-e` with nothing next to it that makes procps give up on the SysV
/// reading and start over with BSD options, where `e` means "print the
/// environment": `ps -ef -x`, `ps -eTH`, `ps -auxe`.
final RegExp _psEvery = RegExp(
  '^ps(?:(?: (?:-[aAdefFjlwcM]+|--forest$_psRest))*'
  '|(?: (?:-[aAdew]+|-[aAdew]*o $_psFormat$_psRest))*'
  '| -e(?:H|jH|Lf|ly)w*)\$',
);

/// No `e` anywhere but in a column name, so no reading prints it.
final RegExp _psNoEnvironment = RegExp(
  '^ps(?: (?:-?[aAcdfFHjlLMrTuvwxy]+|-?[aAcdfFHjlLMrTvwxy]*o $_psFormat|'
  '\\d+|--forest|-[CgGtuU] [^-eE\\s][^eE\\s]*$_psRest))*\$',
);

/// Whether [ps], a `ps` command line with its quotes removed, lists
/// processes without ever printing their environment.
bool psOnlyLists(String ps) {
  final line = ps.trim().replaceAll(RegExp(r'\s+'), ' ');
  return _psEvery.hasMatch(line) || _psNoEnvironment.hasMatch(line);
}

// -- find ---------------------------------------------------------------

/// Tests and actions that only filter or print. `-exec`, `-ok`, `-delete`,
/// `-fprint…`, `-fls` and `-files0-from` are left out.
const _findPlain = {
  '!', '(', ')', '-a', '-and', '-d', '-daystart', '-depth', '-empty', //
  '-executable', '-false', '-H', '-L', '-ls', '-mount', '-nogroup',
  '-noleaf', '-not', '-nouser', '-o', '-or', '-P', '-print', '-print0',
  '-prune', '-quit', '-readable', '-true', '-writable', '-xdev',
};
const _findValued = {
  '-amin', '-anewer', '-atime', '-cmin', '-cnewer', '-ctime', '-fstype', //
  '-gid', '-group', '-ilname', '-iname', '-inum', '-ipath', '-iregex',
  '-iwholename', '-links', '-lname', '-maxdepth', '-mindepth', '-mmin',
  '-mtime', '-name', '-newer', '-newermt', '-path', '-perm', '-printf',
  '-regex', '-regextype', '-samefile', '-size', '-type', '-uid', '-user',
  '-wholename', '-xtype',
};
final RegExp _findNumber = RegExp(r'^-\d+[A-Za-z]?$');

String? _checkFind(List<_Word> args) {
  for (var i = 0; i < args.length; i++) {
    final text = args[i].text;
    if (_findPlain.contains(text)) continue;
    if (_findValued.contains(text)) {
      final value = ++i < args.length ? args[i].text : '-';
      if (value.startsWith('-') && !_findNumber.hasMatch(value)) {
        return 'has an unclear value for `$text`';
      }
    } else if (text.startsWith('-')) {
      return _unknown(text);
    }
  }
  return null;
}

// -- sed ----------------------------------------------------------------

/// `sed` with a script that is plainly harmless: line and regex addresses,
/// `s/…/…/` with no `e`/`w` flag, and commands that print, delete or move
/// text. Anything else (`e`, `w`, `r`, a script from `-f`, another
/// delimiter) is refused.
final RegExp _sedPlain = () {
  String script(String body, String safe) =>
      '(?:s/$body/$body/[iImM]*|/$body/[IM]*|[$safe])+';
  const commands = '0-9,+pdqQnNPDGhHgxlzF=';
  final word =
      "(?:'${script(r"(?:[^/\\']|\\[^'])*", '$commands\$!{}\\s~')}'"
      '|"${script(r'[^/\\"$`]*', '$commands!{}\\s~')}"'
      '|${script(r'[\w.,:=+^%@-]*', commands)})';
  const opt =
      r'-[nErsuz]+|--(?:quiet|silent|regexp-extended|posix|separate|'
      r'unbuffered|null-data|debug|sandbox)';
  return RegExp(
    '^\\s*sed(?:\\s+(?:$opt))*'
    '(?:(?:\\s+-[nErsuz]*e\\s*$word)+|\\s+$word)'
    '(?:\\s+[^\\s-]\\S*)*\\s*\$',
  );
}();

/// A `/` inside `[…]` does not end the pattern, which [_sedPlain] does not
/// know: `s/[/]/x/w ../p` writes `../p`. Any bracket too odd to tell is
/// refused with it.
final RegExp _sedBracket = RegExp(r'\[(?:\^?\]|[^\]]*[/\[])');
