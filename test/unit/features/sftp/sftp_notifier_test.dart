import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/features/sftp/domain/models/sftp_file_item.dart';
import 'package:shellvibe/features/sftp/presentation/providers/sftp_providers.dart';

import '../../../support/fake_sftp.dart';

void main() {
  late ProviderContainer container;

  setUp(() => container = ProviderContainer());
  tearDown(() => container.dispose());

  SftpNotifier notifier(String tab) =>
      container.read(sftpProvider(tab).notifier);
  SftpState state(String tab) => container.read(sftpProvider(tab));
  Iterable<String> names(String tab) =>
      state(tab).remoteFiles.map((file) => file.name);

  test('each session has its own client and files', () async {
    final a = FakeSftp({
      '/': ['prod.conf'],
    });
    final b = FakeSftp({
      '/': ['staging.conf'],
    });
    await notifier('a').setRemoteClient(a, hostLabel: 'A');
    await notifier('b').setRemoteClient(null);

    expect(state('b').remoteClient, isNull);
    expect(names('b'), isEmpty);

    await notifier('b').setRemoteClient(b, hostLabel: 'B');
    await notifier('b').deleteRemoteItem(state('b').remoteFiles.single);
    notifier('b').uploadLocalItem('/missing/x', '/');

    expect(names('a'), ['prod.conf']);
    expect(a.ops, isEmpty);
    expect(a.closed, isFalse);
    expect(b.ops, ['remove /staging.conf']);
    final queued = container.read(sftpTransferQueueWorkerProvider).queueList;
    expect(queued.single.sessionId, 'b');
    expect(queued.single.hostLabel, 'B');
  });

  test('an operation without a connection fails instead of doing nothing', () {
    expect(notifier('a').createRemoteFolder('/', 'x'), throwsStateError);
  });

  test('a session whose connection ends lets its client go', () async {
    final ssh = FakeSsh();
    final client = FakeSftp({
      '/': ['x'],
    });
    await notifier('a').setRemoteClient(client, sshClient: ssh);
    expect(names('a'), ['x']);

    ssh.gone.complete();
    await pumpEventQueue();

    expect(client.closed, isTrue);
    expect(state('a').remoteClient, isNull);
    expect(names('a'), isEmpty);
  });

  test('a slow listing does not replace the folder opened after it', () async {
    final client = FakeSftp({
      '/': [],
      '/slow': ['old'],
      '/fast': ['new'],
    });
    final gate = client.gates['/slow'] = Completer<void>();
    await notifier('a').setRemoteClient(client);

    final slow = notifier('a').loadRemoteDirectory('/slow');
    await notifier('a').loadRemoteDirectory('/fast');
    gate.complete();
    await slow;

    expect(state('a').remotePath, '/fast');
    expect(names('a'), ['new']);
  });

  test('the failure of an abandoned listing is not reported', () async {
    final client = FakeSftp({'/': [], '/fast': []});
    final gate = client.gates['/gone'] = Completer<void>();
    await notifier('a').setRemoteClient(client);

    final slow = notifier('a').loadRemoteDirectory('/gone');
    await notifier('a').loadRemoteDirectory('/fast');
    gate.complete();
    await slow;

    expect(state('a').remoteError, isNull);
  });

  test('a refresh does not undo a move still in flight', () async {
    final client = FakeSftp({
      '/': ['root'],
      '/next': ['inner'],
    });
    final gate = client.gates['/next'] = Completer<void>();
    await notifier('a').setRemoteClient(client);

    final move = notifier('a').loadRemoteDirectory('/next');
    final refresh = notifier('a').loadRemoteDirectory();
    gate.complete();
    await Future.wait([move, refresh]);

    expect(state('a').remotePath, '/next');
    expect(names('a'), ['inner']);
  });

  test('a slow local listing does not replace a later one', () async {
    final root = await Directory.systemTemp.createTemp('sftp_local');
    addTearDown(() => root.delete(recursive: true));
    final big = await Directory('${root.path}/big').create();
    for (var i = 0; i < 300; i++) {
      File('${big.path}/$i').writeAsStringSync('');
    }
    final small = await Directory('${root.path}/small').create();
    final local = container.read(localFilesProvider.notifier);
    await pumpEventQueue();

    final slow = local.loadLocalDirectory(big.path);
    await local.loadLocalDirectory(small.path);
    await slow;

    expect(container.read(localFilesProvider).path, small.path);
    expect(container.read(localFilesProvider).files, isEmpty);
  });

  test('only the server saying so counts as "nothing there"', () async {
    final client = FakeSftp({
      '/': ['taken'],
    });
    await notifier('a').setRemoteClient(client);

    expect(await notifier('a').uploadWouldOverwrite('/l/taken', '/'), isTrue);
    expect(await notifier('a').uploadWouldOverwrite('/l/free', '/'), isFalse);
    client.statError = StateError('link gone');
    expect(
      notifier('a').uploadWouldOverwrite('/l/taken', '/'),
      throwsStateError,
    );
  });

  test('a rename looks at the name itself, not at what it links to', () async {
    final client = FakeSftp({
      '/srv': ['a', 'b'],
    });
    await notifier('a').setRemoteClient(client);
    const item = SftpFileItem(
      name: 'a',
      path: '/srv/a',
      size: 1,
      permissions: '-rw-r--r--',
      isDirectory: false,
    );

    expect(await notifier('a').renameWouldOverwrite(item, 'b'), isTrue);
    expect(await notifier('a').renameWouldOverwrite(item, 'c'), isFalse);
    expect(client.ops, ['lstat /srv/b', 'lstat /srv/c']);
  });
}
