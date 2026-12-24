import 'package:flutter_test/flutter_test.dart';

import 'package:shellvibe/features/hosts/domain/models/ssh_config_models.dart';
import 'package:shellvibe/features/hosts/domain/services/ssh_config_resolver.dart';

/// In-memory resolver harness: a fake file system for loader/lister plus a
/// ready resolver bound to `~/home` with a few environment variables.
class Harness {
  final Map<String, String> files = {};
  final List<String> touchedPaths = [];

  late final SshConfigResolver resolver = SshConfigResolver(
    loader: (path) async {
      touchedPaths.add(path);
      // The resolver joins glob matches with the platform separator, which is
      // `\` on Windows; these fake files are keyed with `/`.
      return files[path.replaceAll(r'\', '/')];
    },
    lister: (dir) async {
      final prefix = dir == '.' ? '' : '${dir.replaceAll(r'\', '/')}/';
      return files.keys
          .where((p) => p.startsWith(prefix))
          .map((p) => p.substring(prefix.length).split('/').first)
          .toSet()
          .toList()
        ..sort();
    },
    homePath: '/home/user',
    environment: const {'TERLY_DEPLOY': 'prod'},
  );

  Future<SshConfigResolution> resolve(
    String content, {
    String path = 'config',
  }) {
    return resolver.resolveContent(path, content);
  }
}

void main() {
  group('SshConfigResolver', () {
    test('resolves a plain concrete host', () async {
      final h = Harness();
      final res = await h.resolve(
        'Host web\n'
        '  HostName web.example.com\n'
        '  User deploy\n'
        '  Port 2222\n',
      );

      expect(res.hosts, hasLength(1));
      final host = res.hosts.single;
      expect(host.alias, 'web');
      expect(host.hostname, 'web.example.com');
      expect(host.username, 'deploy');
      expect(host.port, 2222);
      expect(res.warnings, isEmpty);
    });

    test('HostName defaults to the alias', () async {
      final res = await Harness().resolve('Host web\nUser root\n');
      expect(res.hosts.single.hostname, 'web');
    });

    test('first obtained value wins across stanzas', () async {
      final res = await Harness().resolve(
        'Host web\n  User first\n  Port 22\n'
        'Host web\n  User second\n  Port 99\n'
        'Host *\n  User global\n',
      );
      final host = res.hosts.single;
      expect(host.username, 'first');
      expect(host.port, 22);
    });

    test('global defaults apply through Host *', () async {
      final res = await Harness().resolve(
        'Host web\n  HostName web.example.com\n'
        'Host db\n  HostName db.example.com\n'
        '  Port 5432\n'
        'Host *\n  User root\n  Port 2200\n',
      );
      expect(res.hosts, hasLength(2));
      final web = res.hosts.firstWhere((h) => h.alias == 'web');
      final db = res.hosts.firstWhere((h) => h.alias == 'db');
      expect(web.username, 'root');
      expect(web.port, 2200);
      expect(db.username, 'root');
      expect(db.port, 5432, reason: 'host-specific value beats the default');
    });

    test('wildcard stanzas are not imported as hosts', () async {
      final res = await Harness().resolve(
        'Host *.example.com\n  User root\n'
        'Host *\n  Port 22\n',
      );
      expect(res.hosts, isEmpty);
    });

    test(
      'Host pattern matching: wildcards, negation, alternation, case',
      () async {
        final res = await Harness().resolve(
          'Host web1|web3\n  User alt\n'
          'Host web*\n  User wild\n'
          'Host WEB1\n  User upper\n'
          'Host !web2\n  User negated\n'
          'Host web2\n',
        );

        String userOf(String alias) =>
            res.hosts.firstWhere((h) => h.alias == alias).username!;

        expect(userOf('web1'), 'alt', reason: '| alternation matches');
        expect(
          userOf('web2'),
          'wild',
          reason:
              'negated pattern vetoes the '
              'negated stanza, wildcard remains',
        );
        expect(userOf('web3'), 'alt');
        expect(
          userOf('WEB1'),
          'upper',
          reason:
              'patterns are case-sensitive '
              'in both directions',
        );
      },
    );

    test('negated-only patterns do not declare a host', () async {
      final res = await Harness().resolve(
        'Host *\n  User all\n'
        'Host * !skipme\n  User notme\n',
      );
      expect(res.hosts, isEmpty);
    });

    test('negation vetoes a stanza regardless of other patterns', () async {
      final res = await Harness().resolve(
        'Host web* !webx\n  User team\n'
        'Host webx\n  User special\n'
        'Host web1\n  User one\n',
      );
      expect(
        res.hosts.firstWhere((h) => h.alias == 'webx').username,
        'special',
      );
      expect(
        res.hosts.firstWhere((h) => h.alias == 'web1').username,
        'team',
        reason: 'web1 is not vetoed, so the first stanza applies',
      );
    });

    test('only-negated Host pattern matches nothing (OpenSSH)', () async {
      // ssh_config(5): a negated match never produces a positive result by
      // itself, so `Host !web` applies to no host at all.
      final res = await Harness().resolve(
        'Host !web\n  User leaked\n  Port 2200\n'
        'Host web\n  User me\n'
        'Host db\n  User dbu\n',
      );
      expect(res.hosts.firstWhere((h) => h.alias == 'web').username, 'me');
      final db = res.hosts.firstWhere((h) => h.alias == 'db');
      expect(db.username, 'dbu');
      expect(db.port, 22);
    });

    test('Match host with only negated patterns matches nothing', () async {
      final res = await Harness().resolve(
        'Host web\n  HostName web.example.com\n'
        'Match host !bastion\n  User leaked\n',
      );
      expect(res.hosts.single.username, isNull);
    });

    test('Match criteria keywords are case-insensitive', () async {
      final res = await Harness().resolve(
        'Host web\n  HostName web.example.com\n'
        'Match Host web.example.com\n  User matched\n'
        'Match All\n  Port 2222\n',
      );
      expect(res.hosts.single.username, 'matched');
      expect(res.hosts.single.port, 2222);
      expect(res.warnings, isEmpty);
    });

    test('Match all applies unconditionally', () async {
      final res = await Harness().resolve(
        'Match all\n  User matcher\n'
        'Host web\n',
      );
      expect(res.hosts.single.username, 'matcher');
    });

    test('Match host matches the resolved hostname, not the alias', () async {
      final res = await Harness().resolve(
        'Host web\n  HostName web.example.com\n'
        'Match host web.example.com\n  User matched\n'
        'Match host web\n  User notThisOne\n',
      );
      expect(res.hosts.single.username, 'matched');
    });

    test('Match host and originalhost ignore case; Match user and Host do '
        'not', () async {
      final res = await Harness().resolve(
        'Host Web\n  HostName Web.Example.com\n  User Root\n'
        'Match host web.EXAMPLE.com\n  Port 2200\n'
        'Match originalhost wEB\n  IdentityFile /k\n'
        'Match user root\n  IdentityFile /wrong\n'
        'Host web\n  IdentityFile /other\n',
      );
      final host = res.hosts.firstWhere((h) => h.alias == 'Web');
      expect(host.port, 2200);
      expect(host.identityFiles, ['/k']);
    });

    test('Match user and negation', () async {
      final res = await Harness().resolve(
        'Host web\n  User root\n'
        'Match user root\n  Port 2222\n'
        'Match !user root\n  Port 1111\n',
      );
      expect(res.hosts.single.port, 2222);
    });

    test(
      'runtime-only Match criteria skip the stanza with a warning',
      () async {
        final res = await Harness().resolve(
          'Host web\n'
          'Match exec "test -f /tmp/x"\n  User execUser\n'
          'Match canonical\n  User canonUser\n',
        );
        final host = res.hosts.single;
        expect(host.username, isNull);
        expect(res.warnings, isNotEmpty);
        expect(res.warnings.any((w) => w.message.contains('exec')), isTrue);
      },
    );

    test('token expansion in Hostname, User and IdentityFile', () async {
      final res = await Harness().resolve(
        'Host web\n'
        '  HostName %h.internal\n'
        '  User app-%p\n'
        '  IdentityFile ~/.ssh/id_ed25519\n'
        '  IdentityFile %d/.ssh/deploy_%r\n',
      );
      final host = res.hosts.single;
      expect(host.hostname, 'web.internal');
      expect(host.username, 'app-22');
      expect(host.identityFiles, [
        '/home/user/.ssh/id_ed25519',
        '/home/user/.ssh/deploy_app-22',
      ]);
    });

    test('unresolvable tokens stay literal with a warning', () async {
      final res = await Harness().resolve(
        'Host web\n  IdentityFile %u/.ssh/key\n',
      );
      expect(res.hosts.single.identityFiles, ['%u/.ssh/key']);
      expect(res.warnings.any((w) => w.message.contains('%u')), isTrue);
    });

    test('IdentityFile accumulates and none clears it', () async {
      final res = await Harness().resolve(
        'Host web\n'
        '  IdentityFile ~/.ssh/one\n'
        '  IdentityFile ~/.ssh/two\n'
        'Host none\n'
        '  IdentityFile ~/.ssh/one\n'
        '  IdentityFile none\n',
      );
      expect(res.hosts.firstWhere((h) => h.alias == 'web').identityFiles, [
        '/home/user/.ssh/one',
        '/home/user/.ssh/two',
      ]);
      expect(
        res.hosts.firstWhere((h) => h.alias == 'none').identityFiles,
        isEmpty,
      );
    });

    test(
      'ProxyJump parses user, host and port; multi-hop keeps the order',
      () async {
        // OpenSSH dials `a,b` in order: a, then b through a, then the target
        // through b. The hop next to the target is b.
        final res = await Harness().resolve(
          'Host web\n  ProxyJump user@bastion:2222,jump2\n',
        );
        final jump = res.hosts.single.jumpHost!;
        expect(jump.host, 'jump2');
        expect(jump.port, isNull);
        final first = jump.via!;
        expect(first.username, 'user');
        expect(first.host, 'bastion');
        expect(first.port, 2222);
        expect(first.via, isNull);
        expect(res.hosts.single.warnings, isEmpty);
      },
    );

    test('ProxyJump with an out-of-range port is rejected', () async {
      final res = await Harness().resolve('Host web\n  ProxyJump b:99999\n');
      expect(res.hosts.single.jumpHost, isNull);
      expect(
        res.warnings.any((w) => w.message.contains('Unparsable ProxyJump')),
        isTrue,
      );
    });

    test('ProxyCommand ssh -W skips option values and keeps -p', () async {
      final res = await Harness().resolve(
        'Host web\n  ProxyCommand ssh -i ~/.ssh/key -W %h:%p bastion -p 2222\n'
        'Host db\n  ProxyCommand ssh -l ops -o StrictHostKeyChecking=no '
        '-W %h:%p jump.corp\n',
      );
      final web = res.hosts.firstWhere((h) => h.alias == 'web').jumpHost!;
      expect(web.host, 'bastion');
      expect(web.port, 2222);
      final db = res.hosts.firstWhere((h) => h.alias == 'db').jumpHost!;
      expect(db.host, 'jump.corp');
      expect(db.username, 'ops');
    });

    test('ProxyJump none disables jump and wins first-obtained', () async {
      final res = await Harness().resolve(
        'Host web\n  ProxyJump none\n  ProxyJump bastion\n',
      );
      expect(res.hosts.single.jumpHost, isNull);
    });

    test('of ProxyJump and ProxyCommand the first one wins, none '
        'included', () async {
      Future<SshJumpHostDraft?> jumpOf(String first, String later) async {
        final res = await Harness().resolve(
          'Host web\n  $first\nHost *\n  $later\n',
        );
        return res.hosts.single.jumpHost;
      }

      const command = 'ProxyCommand ssh -W %h:%p bastion';
      expect(await jumpOf('ProxyJump none', command), isNull);
      expect(await jumpOf('ProxyJump None', command), isNull);
      expect((await jumpOf('ProxyJump j1', command))!.host, 'j1');
      expect(await jumpOf('ProxyCommand none', 'ProxyJump bastion'), isNull);
      expect(
        await jumpOf('ProxyCommand nc %h %p', 'ProxyJump bastion'),
        isNull,
      );
      expect((await jumpOf(command, 'ProxyJump j1'))!.host, 'bastion');
    });

    test('ProxyCommand none is not a command to warn about', () async {
      final res = await Harness().resolve('Host web\n  ProxyCommand none\n');
      expect(res.warnings, isEmpty);
    });

    test('ProxyJump accepts ssh:// URIs', () async {
      final res = await Harness().resolve(
        'Host web\n  ProxyJump ssh://first@a.corp,ssh://o%40ps@[::1]:2222/\n',
      );
      final jump = res.hosts.single.jumpHost!;
      expect(jump.username, 'o@ps');
      expect(jump.host, '::1');
      expect(jump.port, 2222);
      expect(jump.via!.username, 'first');
      expect(jump.via!.host, 'a.corp');
      expect(jump.via!.port, isNull);
      expect(res.warnings, isEmpty);
    });

    test('a ProxyJump URI with a path or a bad escape is rejected', () async {
      for (final uri in ['ssh://gw/etc', 'ssh://%zz@gw', 'ssh://']) {
        final res = await Harness().resolve('Host web\n  ProxyJump $uri\n');
        expect(res.hosts.single.jumpHost, isNull, reason: uri);
        expect(res.warnings.single.message, contains('Unparsable ProxyJump'));
      }
    });

    test('a jump host is resolved through the config, as ssh dials '
        'it', () async {
      final res = await Harness().resolve(
        'Host web\n  ProxyJump ops@bastion:2201\n'
        'Host db\n  ProxyJump gw.corp\n'
        'Host bastion\n  HostName 203.0.113.5\n  User admin\n  Port 2200\n'
        'Host *.corp\n  User corp\n  Port 2022\n',
      );
      String target(String alias) => res.hosts
          .firstWhere((h) => h.alias == alias)
          .jumpHost!
          .target!
          .address;
      expect(target('web'), 'ops@203.0.113.5:2201');
      expect(target('db'), 'corp@gw.corp:2022');
    });

    test('ProxyCommand ssh -W is approximated as a jump host', () async {
      final res = await Harness().resolve(
        'Host web\n  ProxyCommand ssh -W %h:%p user@bastion\n',
      );
      final host = res.hosts.single;
      expect(host.jumpHost!.host, 'bastion');
      expect(host.jumpHost!.username, 'user');
      expect(
        host.warnings.map((w) => w.message),
        contains(contains('approximated as ProxyJump')),
      );
    });

    test('non -W ProxyCommand is reported unsupported', () async {
      final res = await Harness().resolve(
        'Host web\n  ProxyCommand nc -X connect -x proxy %h %p\n',
      );
      expect(res.hosts.single.jumpHost, isNull);
      expect(
        res.warnings.any((w) => w.message.contains('ProxyCommand')),
        isTrue,
      );
    });

    test('forwards parse with bind addresses and IPv6 brackets', () async {
      final res = await Harness().resolve(
        'Host web\n'
        '  LocalForward 8080 localhost:80\n'
        '  LocalForward 127.0.0.1:9090 db:5432\n'
        '  LocalForward [::1]:8443 [::1]:443\n'
        '  RemoteForward 3306 db:3306\n'
        '  DynamicForward 1080\n',
      );
      final forwards = res.hosts.single.forwards;
      expect(forwards, hasLength(5));
      expect(forwards[0].type, 'local');
      expect(forwards[0].localPort, 8080);
      expect(forwards[0].remoteHost, 'localhost');
      expect(forwards[0].remotePort, 80);
      expect(forwards[0].bindAddress, isNull);
      expect(forwards[1].bindAddress, '127.0.0.1');
      expect(forwards[2].bindAddress, '::1');
      expect(forwards[2].remoteHost, '::1');
      expect(forwards[3].type, 'remote');
      expect(forwards[3].remotePort, 3306);
      expect(forwards[3].remoteHost, 'db');
      expect(forwards[3].localPort, 3306);
      expect(forwards[4].type, 'dynamic');
      expect(forwards[4].remoteHost, isNull);
    });

    test(
      'RemoteForward listens on the server port, not the destination',
      () async {
        // `RemoteForward 5432 localhost:15432`: the server listens on 5432 and
        // each connection is carried to localhost:15432 on this side.
        final res = await Harness().resolve(
          'Host web\n  RemoteForward 5432 localhost:15432\n',
        );
        final forward = res.hosts.single.forwards.single;
        expect(forward.type, 'remote');
        expect(forward.remotePort, 5432);
        expect(forward.remoteHost, 'localhost');
        expect(forward.localPort, 15432);
      },
    );

    test(
      'IdentityFile tokens expand to the final hostname, port and user',
      () async {
        final res = await Harness().resolve(
          'Host web\n  IdentityFile ~/.ssh/keys/%h-%r-%p\n'
          '  HostName 10.0.0.1\n  User deploy\n  Port 2200\n',
        );
        expect(res.hosts.single.identityFiles, [
          '/home/user/.ssh/keys/10.0.0.1-deploy-2200',
        ]);
      },
    );

    test('unmappable forwards are skipped with warnings', () async {
      final res = await Harness().resolve(
        'Host web\n'
        '  LocalForward /tmp/sock localhost:80\n'
        '  RemoteForward 1080\n'
        '  LocalForward 0 localhost:80\n'
        '  LocalForward 8080\n',
      );
      expect(res.hosts.single.forwards, isEmpty);
      expect(res.warnings.length, greaterThanOrEqualTo(4));
    });

    test('unmapped options warn for the curated list only', () async {
      final res = await Harness().resolve(
        'Host web\n'
        '  ControlMaster auto\n'
        '  ForwardAgent yes\n'
        '  ServerAliveInterval 60\n',
      );
      final messages = res.warnings.map((w) => w.message).toList();
      expect(messages.any((m) => m.contains('ControlMaster')), isTrue);
      expect(messages.any((m) => m.contains('ForwardAgent')), isTrue);
      expect(messages.any((m) => m.contains('ServerAliveInterval')), isFalse);
    });

    test(
      'Include flattens files; relative paths resolve under ~/.ssh',
      () async {
        final h = Harness();
        h.files['config'] = 'Include extra.conf\nHost web\n  HostName %h.x\n';
        h.files['/home/user/.ssh/extra.conf'] = 'Host extra\n  User incl\n';
        final res = await h.resolver.resolveFile('config');

        expect(h.touchedPaths, contains('/home/user/.ssh/extra.conf'));
        expect(res.hosts, hasLength(2));
        expect(
          res.hosts.firstWhere((h) => h.alias == 'extra').username,
          'incl',
        );
        expect(res.hosts.firstWhere((h) => h.alias == 'web').hostname, 'web.x');
      },
    );

    test('Include with glob expands in lexical order', () async {
      final h = Harness();
      h.files['config'] = 'Include ~/.ssh/conf.d/*.conf\n';
      h.files['/home/user/.ssh/conf.d/b.conf'] = 'Host bee\n  User b\n';
      h.files['/home/user/.ssh/conf.d/a.conf'] = 'Host aye\n  User a\n';
      final res = await h.resolver.resolveFile('config');
      expect(res.hosts.map((x) => x.alias).toList(), ['aye', 'bee']);
    });

    test('Include env var expansion', () async {
      final h = Harness();
      h.files['config'] =
          r'Include ${TERLY_DEPLOY}.conf'
          '\n';
      h.files['/home/user/.ssh/prod.conf'] = 'Host prod\n  User p\n';
      final res = await h.resolver.resolveFile('config');
      expect(res.hosts.single.alias, 'prod');
    });

    test('Include cycle is detected', () async {
      final h = Harness();
      h.files['/home/user/.ssh/config'] = 'Include a.conf\n';
      h.files['/home/user/.ssh/a.conf'] = 'Include config\nHost a\n  User x\n';
      final res = await h.resolver.resolveFile('/home/user/.ssh/config');
      expect(res.warnings.any((w) => w.message.contains('cycle')), isTrue);
      expect(res.hosts.single.alias, 'a');
    });

    test('options after an Include are still the file\'s own', () async {
      // OpenSSH restores the including file's Host/Match state after each
      // included file, so what follows is global again.
      final h = Harness();
      h.files['/home/user/.ssh/a.conf'] = 'Host a1\n  HostName 1.1.1.1\n';
      h.files['/home/user/.ssh/b.conf'] =
          'Port 2222\nHost b1\n  HostName 2.2.2.2\n';
      final res = await h.resolve(
        'Include a.conf b.conf\n'
        'User deploy\n'
        'Host web\n  HostName 9.9.9.9\n',
      );
      for (final alias in ['a1', 'b1', 'web']) {
        final host = res.hosts.firstWhere((x) => x.alias == alias);
        expect(host.username, 'deploy', reason: alias);
        expect(host.port, 2222, reason: alias);
      }
      expect(res.warnings, isEmpty);
    });

    test('Include with a glob in a directory name', () async {
      final h = Harness();
      h.files['/home/user/.ssh/multi/p2/config'] = 'Host two\n';
      h.files['/home/user/.ssh/multi/p1/config'] = 'Host one\n';
      h.files['/home/user/.ssh/multi/p3/other'] = 'Host three\n';
      h.files['/home/user/.ssh/multi/.git/config'] = 'Host hidden\n';
      h.files['/home/user/.ssh/multi/readme'] = 'Host file\n';
      final res = await h.resolve('Include multi/*/config\n');
      expect(res.hosts.map((x) => x.alias).toList(), ['one', 'two']);
      // glob(3) returns what exists: p3 has no config, and that is no problem.
      expect(res.warnings, isEmpty);
    });

    test('an Include wildcard skips hidden files, as glob(3) does', () async {
      final h = Harness();
      h.files['/home/user/.ssh/conf.d/a'] = 'Host shown\n';
      h.files['/home/user/.ssh/conf.d/.a.swp'] = 'Host hidden\n';
      final res = await h.resolve('Include conf.d/*\n');
      expect(res.hosts.map((x) => x.alias).toList(), ['shown']);
      final dotted = await h.resolve('Include conf.d/.a*\n');
      expect(dotted.hosts.map((x) => x.alias).toList(), ['hidden']);
    });

    test('missing Include is an info warning, not an error', () async {
      final h = Harness();
      h.files['config'] = 'Include nope.conf\nHost web\n';
      final res = await h.resolver.resolveFile('config');
      expect(res.hosts.single.alias, 'web');
      expect(res.warnings.any((w) => w.message.contains('not found')), isTrue);
    });

    test('Include inside a Host block is skipped with a warning', () async {
      final h = Harness();
      h.files['config'] = 'Host web\n  Include other.conf\n  User main\n';
      h.files['/home/user/.ssh/other.conf'] = 'Host other\n  User o\n';
      final res = await h.resolver.resolveFile('config');
      expect(res.hosts, hasLength(1));
      expect(res.hosts.single.alias, 'web');
      expect(
        res.warnings.any((w) => w.message.contains('Host/Match block')),
        isTrue,
      );
    });

    test(
      'the same directive matching several aliases dedupes to one warning',
      () async {
        // One ControlMaster directive, matched by both aliases via
        // alternation — the per-alias resolution reports it twice, but it is
        // the same source+line, so it is one problem.
        final res = await Harness().resolve(
          'Host web|db\n  ControlMaster auto\n',
        );
        final messages = res.warnings
            .map((w) => w.message)
            .where((m) => m.contains('ControlMaster'))
            .toList();
        expect(messages.length, 1);
      },
    );

    test('the same message at different lines is not collapsed away', () async {
      // Two distinct ControlMaster directives that happen to produce
      // identical message text must surface as two separate problems.
      final res = await Harness().resolve(
        'Host web\n  ControlMaster auto\n'
        'Host db\n  ControlMaster auto\n',
      );
      final messages = res.warnings
          .map((w) => w.message)
          .where((m) => m.contains('ControlMaster'))
          .toList();
      expect(messages.length, 2);
    });

    test('unreadable root file yields an error warning', () async {
      final res = await Harness().resolver.resolveFile('missing');
      expect(res.hosts, isEmpty);
      expect(res.warnings.single.severity, SshConfigWarningSeverity.error);
    });

    test('invalid Port is ignored with a warning', () async {
      final res = await Harness().resolve('Host web\n  Port abc\n');
      expect(res.hosts.single.port, 22);
      expect(
        res.warnings.any((w) => w.message.contains('Invalid Port')),
        isTrue,
      );
    });
  });
}
