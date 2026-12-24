// dartssh2's SftpStatusError is neither an Exception nor an Error.
// ignore_for_file: only_throw_errors

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:shellvibe/core/network/ssh_session_manager.dart';

/// An in-memory server: a listing per folder, and a log of what it was asked.
class FakeSftp implements SftpClient {
  FakeSftp([this.dirs = const {'/': []}]);

  final Map<String, List<String>> dirs;

  /// Folders whose listing waits until the completer is done.
  final gates = <String, Completer<void>>{};

  /// Holds back every stat until it is done.
  Completer<void>? statGate;

  /// Thrown by every stat, as when the link is gone.
  Object? statError;

  /// What the server was asked to change or look up, listings left out.
  final ops = <String>[];
  bool closed = false;

  /// Whether the SFTP subsystem ever answers.
  bool answers = true;

  @override
  Future<SftpHandsake> get handshake => answers
      ? Future.value(SftpHandsake(3, const {}))
      : Completer<SftpHandsake>().future;

  @override
  Stream<List<SftpName>> readdir(String path) async* {
    await gates[path]?.future;
    final names = dirs[path];
    if (names == null) throw SftpStatusError(2, 'No such file');
    yield [
      for (final name in names)
        SftpName(
          filename: name,
          longname: name,
          attr: SftpFileAttrs(mode: const SftpFileMode.value(0x81A4), size: 3),
        ),
    ];
  }

  @override
  Future<SftpFileAttrs> stat(String path, {bool followLink = true}) async {
    ops.add('${followLink ? 'stat' : 'lstat'} $path');
    await statGate?.future;
    if (statError case final error?) throw error;
    final slash = path.lastIndexOf('/');
    final parent = slash == 0 ? '/' : path.substring(0, slash);
    if (dirs[parent]?.contains(path.substring(slash + 1)) ?? false) {
      return SftpFileAttrs();
    }
    throw SftpStatusError(2, 'No such file');
  }

  @override
  Future<void> remove(String filename) async => ops.add('remove $filename');

  @override
  Future<void> rename(String oldPath, String newPath) async =>
      ops.add('rename $oldPath $newPath');

  @override
  Future<void> mkdir(String path, [SftpFileAttrs? attrs]) async =>
      ops.add('mkdir $path');

  @override
  Future<void> close() async => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An SSH connection that hands out a new SFTP channel per request.
class FakeSsh implements SSHClient {
  FakeSsh([this.open = FakeSftp.new]);

  final FakeSftp Function() open;
  final channels = <FakeSftp>[];
  final gone = Completer<void>();

  @override
  bool get isClosed => gone.isCompleted;

  @override
  Future<void> get done => gone.future;

  @override
  Future<SftpClient> sftp() async {
    final channel = open();
    channels.add(channel);
    return channel;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A session over [client], or one still connecting when it is null.
class FakeSession implements SSHSessionManager {
  FakeSession(this.client);

  @override
  final SSHClient? client;

  @override
  bool get isConnected => client != null;

  @override
  Stream<SSHClient?> get clientChanges => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
