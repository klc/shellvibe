/// Replaces every match of [placeholder] in the shell code [code] with the
/// value [valueOf] gives for it, written so that the shell reads it as data
/// wherever it stands: bare, inside `'...'`, `"..."` or `$'...'`, in a command
/// substitution, a parameter expansion or a here-document.
///
/// One quoting cannot serve them all: `'x'` inside double quotes is two literal
/// quotes around a value whose `$(...)` still runs. So the code is walked with
/// a stack of the constructs that are open. A match with no value stays as
/// written.
///
/// "Data" is for the shell that runs [code]. A command that hands its argument
/// to another shell (`sh -c "..."`, `ssh host "..."`) has it parsed again
/// there, as with any shell variable.
String substituteShellWords(
  String code,
  Pattern placeholder,
  String? Function(Match match) valueOf,
) => _ShellWriter(code, placeholder, valueOf).run();

final _shellSafe = RegExp(r'^[A-Za-z0-9_@%+=:,./-]*$');

/// The body of [value] between single quotes.
String _singleQuoted(String value) => value.replaceAll("'", r"'\''");

enum _In {
  /// Commands: the top level, or inside `$( )`, `( )` or backticks.
  command,
  backtick,
  parens,
  comment,
  singleQuote,

  /// `$'...'`, where a backslash escapes.
  ansiQuote,
  doubleQuote,

  /// `${...}` outside and inside double quotes.
  parameter,
  quotedParameter,

  /// `$((...))` or `((...))`.
  arithmetic,

  /// A here-document body; [rawHeredoc] is one with a quoted delimiter.
  heredoc,
  rawHeredoc,
}

class _Open {
  final _In kind;

  /// The line that ends a here-document, and whether tabs before it are cut.
  final String delimiter;
  final bool stripTabs;

  /// `case` blocks open here, whose patterns end in a `)` of their own.
  int cases = 0;

  /// Parentheses open inside an [_In.arithmetic].
  int depth = 0;

  _Open(this.kind, {this.delimiter = '', this.stripTabs = false});
}

class _ShellWriter {
  final String code;
  final Pattern placeholder;
  final String? Function(Match match) valueOf;

  _ShellWriter(this.code, this.placeholder, this.valueOf);

  final _out = StringBuffer();
  final _stack = [_Open(_In.command)];

  /// Here-documents announced on this line; their bodies start on the next.
  final _pending = <_Open>[];
  int _i = 0;

  /// The next character starts a word, where `#` is a comment.
  bool _wordStart = true;

  static final _case = RegExp(r'case\s(?:[^\n;()]|\([^()\n]*\))*?\sin(?=\s)');
  static final _esac = RegExp(r'esac(?![\w-])');
  static final _heredoc = RegExp(
    r'''<<(-?)[ \t]*((?:\\.|'[^'\n]*'|"[^"\n]*"|[^\s\\'"<>|&;()])+)''',
  );

  void _take(int length) {
    _out.write(code.substring(_i, _i + length));
    _i += length;
  }

  void _push(_In kind, int length) {
    _take(length);
    _stack.add(_Open(kind));
    _wordStart = true;
  }

  void _pop([int length = 1]) {
    _take(length);
    _stack.removeLast();
    _wordStart = false;
  }

  String run() {
    while (_i < code.length) {
      final match = placeholder.matchAsPrefix(code, _i);
      if (match != null) {
        final value = valueOf(match);
        _out.write(value == null ? match[0] : _write(value));
        _i = match.end;
        _wordStart = false;
        continue;
      }
      _step();
    }
    return _out.toString();
  }

  void _step() {
    final open = _stack.last;
    final c = code[_i];

    if (open.kind == _In.heredoc || open.kind == _In.rawHeredoc) {
      if ((_i == 0 || code[_i - 1] == '\n') && _endHeredoc(open)) return;
    }

    // The shell finds the closing backtick before it reads what is between.
    final backtick = _stack.lastIndexWhere((o) => o.kind == _In.backtick);
    if (c == '`' && backtick >= 0) {
      _stack.length = backtick;
      _take(1);
      _wordStart = false;
      return;
    }

    switch (open.kind) {
      case _In.singleQuote:
        c == "'" ? _pop() : _take(1);
      case _In.rawHeredoc:
        _take(1);
      case _In.comment:
        // The newline is left for the command it ends.
        c == '\n' ? _stack.removeLast() : _take(1);
      case _In.ansiQuote:
        if (c == r'\') {
          _takeEscape();
        } else {
          c == "'" ? _pop() : _take(1);
        }
      case _In.doubleQuote:
        if (c == '"') {
          _pop();
        } else if (!_expansion(quoted: true)) {
          _take(1);
        }
      case _In.heredoc:
        if (!_expansion(quoted: true)) _take(1);
      case _In.parameter:
      case _In.quotedParameter:
        final quoted = open.kind == _In.quotedParameter;
        if (c == '}') {
          _pop();
        } else if (c == '"') {
          _push(_In.doubleQuote, 1);
        } else if (c == "'" && !quoted) {
          _push(_In.singleQuote, 1);
        } else if (!_expansion(quoted: quoted)) {
          _take(1);
        }
      case _In.arithmetic:
        _arithmetic(open, c);
      case _In.command:
      case _In.backtick:
      case _In.parens:
        _command(open, c);
    }
  }

  /// `\x`, backticks and the `$` forms, which most constructs share. False
  /// when none of them starts here.
  bool _expansion({required bool quoted}) {
    if (code[_i] == r'\') {
      _takeEscape();
    } else if (code[_i] == '`') {
      _push(_In.backtick, 1);
    } else if (code.startsWith(r'$((', _i)) {
      _push(_In.arithmetic, 3);
    } else if (code.startsWith(r'$(', _i)) {
      _push(_In.parens, 2);
    } else if (code.startsWith(r'${', _i)) {
      _push(quoted ? _In.quotedParameter : _In.parameter, 2);
    } else if (code.startsWith(r"$'", _i) && !quoted) {
      _push(_In.ansiQuote, 2);
    } else {
      return false;
    }
    return true;
  }

  void _takeEscape() {
    _take(_i + 1 < code.length ? 2 : 1);
    _wordStart = false;
  }

  void _arithmetic(_Open open, String c) {
    if (c == '(') {
      open.depth++;
      _take(1);
    } else if (c == ')' && open.depth > 0) {
      open.depth--;
      _take(1);
    } else if (code.startsWith('))', _i)) {
      _pop(2);
    } else if (c == ')') {
      // `$((a) | b)`: a subshell inside a substitution after all.
      _pop();
      _stack.add(_Open(_In.parens));
    } else if (c == '"') {
      _push(_In.doubleQuote, 1);
    } else if (c == "'") {
      _push(_In.singleQuote, 1);
    } else if (!_expansion(quoted: true)) {
      _take(1);
    }
  }

  void _command(_Open open, String c) {
    if (_wordStart) {
      if (c == '#') return _push(_In.comment, 1);
      if (_case.matchAsPrefix(code, _i) != null) {
        open.cases++;
        return _takeWord(4);
      }
      if (open.cases > 0 && _esac.matchAsPrefix(code, _i) != null) {
        open.cases--;
        return _takeWord(4);
      }
      if (code.startsWith('((', _i)) return _push(_In.arithmetic, 2);
    }
    if (c == "'") return _push(_In.singleQuote, 1);
    if (c == '"') return _push(_In.doubleQuote, 1);
    if (c == '(') return _push(_In.parens, 1);
    if (c == ')' && open.kind == _In.parens && open.cases == 0) return _pop();
    if (code.startsWith('<<<', _i)) return _take(3);
    if (_heredoc.matchAsPrefix(code, _i) case final match?) {
      final word = match[2]!;
      final raw = word.contains(RegExp(r'''[\\'"]'''));
      _pending.add(
        _Open(
          raw ? _In.rawHeredoc : _In.heredoc,
          delimiter: word.replaceAll(RegExp(r'''[\\'"]'''), ''),
          stripTabs: match[1]!.isNotEmpty,
        ),
      );
      _take(match[0]!.length);
      _wordStart = false;
      return;
    }
    if (c == '\n' && _pending.isNotEmpty) {
      _take(1);
      _stack.addAll(_pending.reversed);
      _pending.clear();
      _wordStart = true;
      return;
    }
    if (_expansion(quoted: false)) return;
    _take(1);
    _wordStart = ' \t\n;&|()<>'.contains(c);
  }

  void _takeWord(int length) {
    _take(length);
    _wordStart = false;
  }

  /// Closes [open] when the line starting here is its delimiter.
  bool _endHeredoc(_Open open) {
    final newline = code.indexOf('\n', _i);
    final end = newline < 0 ? code.length : newline;
    var line = code.substring(_i, end);
    if (open.stripTabs) line = line.replaceFirst(RegExp(r'^\t+'), '');
    if (line != open.delimiter) return false;
    _out.write(code.substring(_i, end));
    _stack.removeLast();
    _i = end;
    // With another here-document to follow, its body starts on the next line.
    if (newline >= 0) _take(1);
    _wordStart = true;
    return true;
  }

  String _write(String value) {
    if (_shellSafe.hasMatch(value)) return value;
    // A line of its own could end a comment or be a here-document's delimiter.
    final oneLine = value.replaceAll(RegExp(r'[\r\n]+'), ' ');
    String escaped(String value, String special) =>
        value.splitMapJoin(RegExp('[$special]'), onMatch: (m) => '\\${m[0]}');
    var text = switch (_stack.last.kind) {
      _In.command ||
      _In.backtick ||
      _In.parens ||
      _In.parameter => "'${_singleQuoted(value)}'",
      _In.comment => "'${_singleQuoted(oneLine)}'",
      _In.singleQuote => _singleQuoted(value),
      _In.ansiQuote => "''${_singleQuoted(value)}'\$'",
      _In.doubleQuote => escaped(value, r'\\$`"'),
      // bash looks for the end of a `'` here, though it keeps it as text.
      _In.quotedParameter => escaped(value, r'\\$`"}').replaceAll("'", '"\'"'),
      _In.heredoc => escaped(oneLine, r'\\$`'),
      _In.rawHeredoc => oneLine,
      // Never a number, so an error either way; escaped whole because it may
      // turn out to be a command (see [_arithmetic]).
      _In.arithmetic => escaped(oneLine, r'^A-Za-z0-9_'),
    };
    // Backticks take one level of backslashes off before the rest is read.
    for (final open in _stack) {
      if (open.kind == _In.backtick) text = escaped(text, r'\\$`');
    }
    return text;
  }
}
