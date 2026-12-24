import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/features/snippets/domain/services/snippet_variable_parser.dart';

const _p = r'${SV:HOST_LABEL}';

String _fill(String code, String label) =>
    SnippetVariableParser.substituteBuiltins(code, {'HOST_LABEL': label});

/// The shells a snippet meets that this machine has: a runbook's `/bin/sh`
/// (dash on Debian, bash on macOS) and a terminal's login shell.
final _shells = [
  for (final path in ['/bin/sh', '/bin/dash', '/bin/bash', '/bin/zsh'])
    if (File(path).existsSync()) path,
];

/// macOS still ships bash 3.2, which misreads braces, `case` and apostrophes
/// inside a quoted substitution even in code with no placeholder in it.
final _oldBash = {
  for (final shell in _shells)
    if (_bashVersion(shell).startsWith('3.')) shell,
};

String _bashVersion(String shell) =>
    _run(shell, r'echo $BASH_VERSION').$1.trim();

(String, String, int) _run(String shell, String script) {
  final r = Process.runSync(shell, ['-c', script]);
  return ('${r.stdout}', '${r.stderr}', r.exitCode);
}

/// Labels that do something when any one kind of quoting is wrong. `INJECTED`
/// is only ever the output of a command inside the label.
const _labels = [
  'AWS Production Web',
  r'x $(printf INJECT; printf ED) y',
  'x `printf INJECT; printf ED` y',
  "Ali's box",
  "a'; printf INJECT; printf ED; '",
  'a"; printf INJECT; printf ED; "',
  'a; printf INJECT; printf ED #',
  r'back\slash \\ \$HOME \',
  r'${HOME} } $HOME * ? [a] {1,2}',
];

final _expected = <(String, String), String>{};

/// [code] with [label] prints what it does with a harmless word, that word
/// replaced by [label]: the label was data, and nothing around it changed.
void _expectData(String shell, String code, String label) {
  const safe = 'SAFEWORD';
  final expected = _expected.putIfAbsent((shell, code), () {
    final (out, err, exit) = _run(shell, _fill(code, safe));
    expect(exit, 0, reason: 'the test command itself, $shell: $code\n$err');
    return out;
  });
  final filled = _fill(code, label);
  final (actual, errors, _) = _run(shell, filled);
  expect(
    actual,
    expected.replaceAll(safe, label),
    reason: '$shell\n$code\n$filled\n$errors',
  );
}

bool _isDash(String shell) =>
    File(shell).resolveSymbolicLinksSync().endsWith('dash');

const _beyondOldBash = {
  'substitution in double quotes',
  'default in double quotes',
  'here-document in a substitution',
};

void main() {
  test('what a value looks like in each kind of quoting', () {
    const label = r"Ali's $(id)";
    expect(_fill('echo $_p', label), r"echo 'Ali'\''s $(id)'");
    expect(_fill("echo '$_p'", label), r"echo 'Ali'\''s $(id)'");
    expect(_fill('echo "to $_p."', label), r'''echo "to Ali's \$(id)."''');
    // Nothing to protect: the code reads as it was written.
    expect(_fill('echo "$_p"', 'web-1.lan'), 'echo "web-1.lan"');
  });

  test('an unknown name stays as written in any quoting', () {
    const code = r'''echo ${SV:NOPE} "${SV:NOPE}" '${SV:NOPE}' ''';
    expect(_fill(code, 'x y'), code);
  });

  group('in a real shell a value is data', skip: _shells.isEmpty, () {
    const cases = {
      'bare': "printf '%s|' $_p",
      'inside a word': "printf '%s|' a/${_p}_b",
      'double quotes': 'printf "%s|" "Deploying to $_p now"',
      'single quotes': "printf '%s|' 'Deploying to $_p now'",
      'after an escaped quote': 'printf "%s|" "a \\" $_p"',
      'after a quote in the other kind': 'printf "%s|" "it\'s $_p"',
      'after a comment with an apostrophe':
          "# don't stop\nprintf '%s|' $_p # it's \"$_p",
      'a hash inside a word': "printf '%s|' a#b'c' $_p",
      'substitution in double quotes':
          'printf "%s|" "\$(printf "%s" "$_p") $_p"',
      'bare in a substitution in double quotes':
          'printf "%s|" "\$(printf %s $_p)$_p"',
      'backticks': 'printf "%s|" "`printf %s $_p`" $_p',
      'double quotes in backticks': 'x=`printf %s "$_p"`; printf "%s|" "\$x"',
      'subshell and group': "(printf '%s|' $_p); { printf '%s|' \"$_p\"; }",
      'default in double quotes': 'printf "%s|" "\${NONE:-$_p}"',
      'quoted default in double quotes': 'printf "%s|" "\${NONE:-"$_p"}"',
      'bare default': "x=\${NONE:-$_p}; printf '%s|' \"\$x\"",
      'case pattern in a substitution':
          'printf "%s|" "\$(case a in b) :;; a) printf %s "$_p";; esac)" "$_p"',
      'the word case as an argument': 'printf "%s|" "\$(printf %s case)" "$_p"',
      'arithmetic before it':
          "x=\$((1 << 2)); printf '%s|' \"\$x\" $_p\nprintf '%s|' \"$_p\"",
      'subshell first in a substitution':
          'printf "%s|" "\$((printf a; printf b) | cat)" "$_p"',
      'here-document': "cat <<EOF\nit's $_p\n  EOF\nEOF\nprintf '%s|' $_p",
      'here-document with a quoted delimiter':
          "cat <<'EOF'\nit's \$x $_p\nEOF\nprintf '%s|' \"$_p\"",
      'indented here-document': "cat <<-EOF | cat\n\t$_p\n\tEOF\nprintf %s $_p",
      'two here-documents':
          "cat <<A; cat <<'B'\n\"$_p\nA\n\"$_p\nB\nprintf %s $_p",
      'here-document in a substitution':
          'printf "%s|" "\$(cat <<EOF\n\\"$_p\nEOF\n)" "$_p"',
      'line continuation': "printf '%s|' \\\n $_p",
    };
    for (final MapEntry(key: name, value: code) in cases.entries) {
      test(name, () {
        for (final shell in _shells) {
          // `$((` is only ever arithmetic there.
          if (code.contains(r'$((printf') && _isDash(shell)) continue;
          // Ends the substitution at the first pattern: broken as written.
          if (code.contains(r'$(case') && _oldBash.contains(shell)) continue;
          for (final label in _labels) {
            // bash of any age expands the braces of a label in this one.
            final loose =
                name == 'quoted default in double quotes' &&
                _bashVersion(shell).isNotEmpty;
            if (loose ||
                _oldBash.contains(shell) && _beyondOldBash.contains(name)) {
              final (out, _, _) = _run(shell, _fill(code, label));
              expect(out, isNot(contains('INJECTED')), reason: '$shell $code');
            } else {
              _expectData(shell, code, label);
            }
          }
        }
      });
    }

    test(r"$'...'", () {
      // Not in dash, where it is a `$` and a plain quote.
      for (final shell in ['/bin/bash', '/bin/zsh']) {
        if (!_shells.contains(shell)) continue;
        for (final label in _labels) {
          _expectData(shell, "printf '%s|' \$'it\\'s $_p' $_p", label);
        }
      }
    });

    test('where it cannot be data, it still runs nothing', () {
      for (final shell in _shells) {
        for (final label in _labels) {
          for (final code in [
            'printf %s \$(($_p + 1))',
            'printf %s "\$((1 + $_p))"',
          ]) {
            final (out, _, _) = _run(shell, _fill(code, label));
            expect(out, isNot(contains('INJECTED')), reason: '$shell $code');
          }
        }
      }
    });

    test('a line break in a label cannot end a comment or a '
        'here-document', () {
      const label = 'a\nEOF\nprintf INJECT; printf ED';
      for (final shell in _shells) {
        for (final code in [
          ': # $_p',
          'cat <<EOF\n$_p\nEOF',
          "cat <<'EOF'\n$_p\nEOF",
          "printf '%s' $_p",
          'printf "%s" "$_p"',
        ]) {
          final (out, _, _) = _run(shell, _fill(code, label));
          expect(out, isNot(contains('INJECTED')), reason: '$shell $code');
        }
      }
    });

    test('random nesting', () {
      final rnd = Random(7);
      String pick(List<String Function()> of) => of[rnd.nextInt(of.length)]();
      // A word, bare or in double quotes; a command that prints words.
      late String Function(int depth) command;
      String quoted(int depth) => [
        for (var i = 0; i <= rnd.nextInt(3); i++)
          pick([
            () => _p,
            () => " it's #",
            () => r'\"',
            () => r'\$',
            () => ' ) ',
            // Not `$((`, which is arithmetic.
            if (depth > 0) () => '\$( ${command(depth - 1)}\n)',
            if (depth > 0) () => '\${NONE:-$_p}',
          ]),
      ].join();
      String word(int depth) => pick([
        () => _p,
        () => "'a \" # \$( $_p'",
        () => '"${quoted(depth)}"',
        () => 'a#${_p}b',
        () => r"\'",
      ]);
      command = (depth) => pick([
        () => "printf '%s|' ${word(depth)}",
        () => 'printf "%s|" ${word(depth)} ${word(depth)}',
        () => "printf '%s|' ${word(depth)} # it's $_p\n",
        if (depth > 0) () => '( ${command(depth - 1)}\n)',
        if (depth > 0) () => '${command(depth - 1)}\n${command(depth - 1)}',
        if (depth > 0)
          () => 'case a in b) : ;; a) ${command(depth - 1)}\n;; esac',
        () => "cat <<EOF\nit's \" $_p\nEOF\n",
      ]);
      final shells = [
        for (final shell in _shells)
          if (!_oldBash.contains(shell)) shell,
      ];
      for (var i = 0; i < 120; i++) {
        final code = command(3);
        _expectData(
          shells[i % shells.length],
          code,
          _labels[rnd.nextInt(_labels.length)],
        );
      }
    });
  });
}
