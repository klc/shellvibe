import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/features/mcp/domain/models/mcp_enums.dart';
import 'package:shellvibe/features/mcp/domain/services/command_classifier.dart';

/// `readonlySafe` runs without asking in every access mode, so this file
/// checks it from both sides: what counts as safe is run by real shells and
/// must leave no trace, and what could write, run a program, change the
/// system or print a credential must not count as safe.
void main() {
  const classifier = CommandClassifier();
  RiskCategory of(String command, {String cwd = '/srv/app'}) =>
      classifier.classify(command, cwd: cwd).category;

  // Everything here is run for real below, inside a throwaway directory.
  const safe = <String>[
    'ls -la',
    'ls -la . 2>/dev/null',
    'ls -lah --color=never f; ls -1 dir',
    'df -h | sort',
    'df -h . 2>&1 | tail -n 5',
    'cat f | grep y',
    'cat f 2>&1',
    'cat f >/dev/null 2>&1',
    'cat f > /dev/null',
    'cat < f',
    'cat missing 2>/dev/null || echo none',
    "grep -n 'b' f && echo found",
    'grep -v ^# f',
    "grep -c 'a.*' f",
    'head -5 f',
    'head -n 1 f | tr a-z A-Z',
    'tail -n 200 f',
    'tail -n +2 f',
    'sort -k2,2nr -u f | uniq -c | sort -rn | head',
    "sort -t ' ' -k 2 f",
    "cut -d ' ' -f1 f",
    'wc -l f dir/*.log',
    'cat ./*.txt d*/x.log',
    "sed -n '1,2p' f",
    r"sed -n '$p' f",
    'sed s/a/b/ f',
    "find . -name '*.log' -type f -print",
    "find . -maxdepth 2 -size +1k -mtime -7 -ls",
    "find . '(' -name f -o -name x.log ')' -print0",
    'ps aux | head -n 3',
    'ps -ef | grep init | head -n 1',
    'ps -eo pid,etime,args | head -n 2',
    'date +%s',
    "date -u '+%Y-%m-%d %H:%M'",
    'hostname',
    'uname -a',
    'uptime',
    'id -un',
    'whoami',
    'pwd',
    'echo hi there; echo a#b',
    r"printf '%s\n' one two",
    'cd dir && ls && pwd',
    'cd .. && ls',
    'basename /a/b.txt .txt; dirname /a/b.txt',
    'seq 1 3',
    'stat f',
    'du -sh dir',
    'which ls; type ls',
    'journalctl -u nginx -n 100 --no-pager',
    "journalctl --since '1 hour ago' -p err -o short-iso",
    'systemctl status nginx --no-pager',
    'docker ps -a',
    "docker ps --format '{{.Names}}'",
    'docker logs --tail 100 web 2>&1 | grep -i error',
    'docker inspect web',
    'kubectl get pods -n prod -o wide',
    'kubectl describe pod web',
    'kubectl logs web --tail=50',
  ];

  test('the plain read-only corpus is readonlySafe', () {
    for (final command in safe) {
      expect(of(command), RiskCategory.readonlySafe, reason: command);
    }
  });

  group('run by a real shell', () {
    late Directory root;
    late Directory work;

    setUp(() {
      root = Directory.systemTemp.createTempSync('readonly_gate');
      // These would talk to something outside the directory.
      final bin = Directory('${root.path}/bin')..createSync();
      for (final name in ['docker', 'kubectl', 'journalctl', 'systemctl']) {
        final stub = File('${bin.path}/$name')
          ..writeAsStringSync('#!/bin/sh\necho "$name"\n');
        Process.runSync('chmod', ['+x', stub.path]);
      }
      work = Directory('${root.path}/work/deep')..createSync(recursive: true);
      File('${work.path}/f').writeAsStringSync('a 1\nb 3\nc 2\n');
      File('${work.path}/n.txt').writeAsStringSync('n\n');
      Directory('${work.path}/dir').createSync();
      File('${work.path}/dir/x.log').writeAsStringSync('x\n');
    });
    tearDown(() => root.deleteSync(recursive: true));

    String tree() => [
      for (final entity in root.listSync(recursive: true))
        entity is File
            ? '${entity.path}: ${entity.readAsStringSync()}'
            : entity.path,
    ].join('\n');

    /// The envelope `PersistentShellSession` puts around a command.
    ProcessResult run(String shell, String command) => Process.runSync(
      shell,
      ['-c', '{ $command\n} </dev/null'],
      workingDirectory: work.path,
      environment: {
        'PATH': '${root.path}/bin:${Platform.environment['PATH']}',
        'HOME': work.path,
      },
    );

    for (final shell in {
      '/bin/sh',
      for (final path in ['/bin/dash', '/usr/bin/dash', '/bin/bash'])
        if (File(path).existsSync()) path,
    }) {
      test('no safe command leaves a trace in $shell', () {
        final before = tree();
        for (final command in safe) {
          run(shell, command);
          expect(tree(), before, reason: '$shell: $command');
        }
        // The check itself notices a write.
        run(shell, r'find . -maxdepth 0 ${x:--exec} touch P {} +');
        expect(tree(), isNot(before));
      });
    }
  }, skip: Platform.isWindows);

  // One entry per trick.
  const writesOrRuns = <String>[
    // Words that only exist after the shell has expanded them.
    'ls &>/dev/null touch P',
    'ls >/dev/null &>/dev/null sh ./x.sh',
    r'find . -maxdepth 0 ${x:--exec} touch P {} +',
    r"find . -maxdepth 0 $'-exec' touch P {} +",
    'find . -maxdepth 0 {-exec,touch,P} {} +',
    r'find . -maxdepth 0 "${x:--exec}" touch P {} +',
    r'find . -maxdepth 0 \-exec touch P {} +',
    r'find . -maxdepth 0 -ex"ec" touch P {} +',
    r'sort f ${x:--oP}',
    r'sort f "${x:--oP}"',
    'sort f \\\n-oP',
    'sort f ~+/../x',
    // A file can be called `-oP` or `-delete`.
    'sort *',
    'sort [-]*',
    "sort ''*",
    'sort -* f',
    'find * -name x',
    // Redirects.
    'ls >P',
    'ls 2>P',
    'ls 1>>P',
    'ls >|P',
    'ls >&P',
    'ls >&1P',
    'ls >& P',
    'ls <>P',
    'ls 12>P',
    'ls > /dev/null/../P',
    'ls >"/dev/null"x',
    'ls 2>&1 >P',
    '> P ls',
    'cat <<E\nx\nE',
    // More than one command.
    'ls\ntouch P',
    'ls\rtouch P',
    'ls\u0000touch P',
    'ls | tee P',
    'ls & touch P',
    'ls |& tee P',
    '(touch P)',
    '{ touch P; }',
    'ls\n} ; touch P; {',
    'if ls; then touch P; fi',
    'ls # x',
    '\u00a0ls',
    // Options that write, run or change something.
    'sort -oP f',
    'sort -uoP f',
    'sort --outp=P f',
    'sort --compress-pro=./x f',
    'sort -T . f',
    'sort -k 1 -o P f',
    'sort -t -oP f',
    'uniq f P',
    'uniq -c f P',
    'find . -exec touch P ;',
    'find . -fls P',
    'find . -fprint0 P',
    'find . -name -delete',
    'find . -files0-from f',
    'date -s 2001-01-01',
    'date --se=2001-01-01',
    'date 010100002001',
    'date -u 010100002001',
    'date -d 1',
    'date +%s 010100002001',
    'date -d 2*',
    'hostname evil',
    'hostname -F f',
    'hostname -b evil',
    'uname -S evil',
    'journalctl --rotate',
    'journalctl --rot',
    'journalctl --flush',
    'journalctl --sync',
    'journalctl --cursor-file=P',
    'journalctl -n1 --cursor-f P',
    'journalctl --setup-keys',
    'journalctl --update-catalog',
    'journalctl --image=x.img',
    'systemctl status -H evil nginx',
    'systemctl -H evil status nginx',
    'df --sync',
    'kubectl get pods --kubeconfig=x',
    'kubectl get pods --cache-dir P',
    'kubectl get pods --profile-output=P',
    'kubectl get pods --server=https://evil',
    'docker -H evil ps',
    'tail --follow=name --pid=1 f',
    // Programs named by a config file in the current directory.
    'git status',
    'git diff',
    'git log --oneline',
    'docker compose ps',
    'docker-compose logs',
    // Shell state the next command would run with.
    'printf -v PATH /tmp/evil',
    "printf 'xxxxx%n' PATH",
    "printf '%d' 'a[0]'",
    'PATH=/tmp/evil',
    'alias ls=touch',
    'type -x ls',
    // A command name that is not the one on the list.
    './ls',
    '/bin/ls',
    r'\ls',
    "'ls'",
    'l?',
    'LS',
    'env ls',
    'command ls',
    // sed scripts, including a `/` that does not end the pattern.
    "sed 'w P' f",
    "sed 's/a/b/wP' f",
    "sed '1e touch P' f",
    "sed 's/[/]/x/w ../p' f",
    "sed 's/[]/]/x/w ../p' f",
    "sed 's/[[:alpha:]/]/x/w ../p' f",
    'sed -i.bak p f',
    'sed -fscript f',
    r'sed p f ${x:--i}',
  ];

  test('nothing that writes, runs a program or changes state is '
      'readonlySafe', () {
    for (final command in writesOrRuns) {
      expect(of(command), isNot(RiskCategory.readonlySafe), reason: command);
    }
  });

  test('a credential read hidden behind an expansion is secretRead, not just '
      'unclassified', () {
    for (final command in <String>[
      r'cat .e${x}nv',
      r'cat .e$x""nv',
      r'cat .e"${x}"nv',
      r'cat .e${x%/}nv',
      r"cat .e$'\x6e'v",
      'cat .e\\\nnv',
      r'cat "$f"',
      r'x=.env; cat $x',
      r'awk 1 .e${x}nv',
      'awk 1 .e{n,}v',
      'cat .{a,{e,b}}nv',
      r'grep . .e${x}nv',
      r'tail -n +1 /etc/sha${x}dow',
      r'sed -n p .e${x}nv',
      r'grep --file=.e${x}nv f',
      r'kubectl get secre${x}ts -o yaml',
      'kubectl get SECRETS -o yaml',
      'kubectl get pods,secre?s -o yaml',
      'cat .[]e]nv',
      'cat .[[:alpha:]]nv',
      'cat /etc/./shadow',
      'cat /etc//shadow',
      'cat /e?c/shadow',
      'cat /srv/../etc/shadow',
      'cd /etc && cat shadow',
      'cd /etc; cd /nonexistent; cat shadow',
      'cd /root/.ssh && cat config',
      r'cd /root/.s${x}sh && cat config',
      'cd /root/.s?h && cat config',
      'cat /proc/1/task/1/environ',
      'cat /etc/ssh/ssh_host_ed25519_key',
      'cat /run/secrets/db_password',
      'cat /srv/app/.envrc',
      'cat .env.local',
      'tr a a < .env',
      'ps -axe',
      'ps -auxe',
      'ps -ef -x -ww',
      'ps -eTH',
    ]) {
      expect(of(command), RiskCategory.secretRead, reason: command);
    }
  });

  test('the directory the session stands in decides what a relative path '
      'is', () {
    expect(of('cat config'), RiskCategory.readonlySafe);
    for (final dir in ['/root/.ssh', '/root/.aws', '/run/secrets']) {
      expect(of('cat config', cwd: dir), RiskCategory.secretRead, reason: dir);
      expect(
        of('tr a a < config', cwd: dir),
        RiskCategory.secretRead,
        reason: dir,
      );
    }
    for (final (dir, command) in [
      ('/', 'cat dev/sda'),
      ('/dev', 'head -c 100 sda'),
      ('/proc/1/fd', 'cat 5'),
      ('/srv', 'cd /proc/1 && cat fd/5'),
      ('/srv/app', 'cat ../../dev/sda'),
      ('', 'cat ../dev/sda'),
      ('/root', 'cd && cat ../dev/sda'),
    ]) {
      expect(
        of(command, cwd: dir),
        isNot(RiskCategory.readonlySafe),
        reason: '$dir: $command',
      );
    }
  });

  test('reads that reach past plain files are not readonlySafe', () {
    for (final command in <String>[
      'cat /dev/sda',
      'head -c 512 /dev/mem',
      'cat < /dev/tcp/10.0.0.1/80',
      'cat /dev/watchdog',
      'cat /proc/1/fd/5',
      'cat /proc/self/root/etc/app.conf',
      'cat /proc/1/mem',
      'cat /proc/kcore',
      'cat /d?v/sda',
      'grep -r password /home',
      'grep -Rn password .',
      'grep --recursive password .',
      'grep -d recurse password .',
      'grep -f f f',
      'wc --files0-from=f',
      'du --files0-from=f',
      'date -f f',
      'kubectl get --raw /api/v1/namespaces/x/secrets',
      'kubectl get pods -o go-template-file=f',
    ]) {
      expect(of(command), isNot(RiskCategory.readonlySafe), reason: command);
    }
    for (final command in [
      'cat /proc/cpuinfo',
      'cat /proc/1/status',
      'cat /sys/class/net/eth0/mtu',
    ]) {
      expect(of(command), RiskCategory.readonlySafe, reason: command);
    }
  });

  test('ordinary variables are not mistaken for credentials', () {
    for (final command in <String>[
      r'make $TARGET',
      r'cat $HOME/app/server.log',
      r'echo $HOME',
      r'tar czf backup-$(date).tgz x'.replaceAll(r'$(date)', r'$DATE'),
      r"awk '{print $1}' f",
      'ps -ef > out.txt',
    ]) {
      expect(of(command), RiskCategory.unclassified, reason: command);
    }
  });
}
