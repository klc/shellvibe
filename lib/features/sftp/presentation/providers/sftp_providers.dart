import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/misc.dart' show KeepAliveLink;
import 'package:path/path.dart' as p;
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:path_provider/path_provider.dart';

import '../../data/sftp_service.dart';
import '../../data/sftp_transfer_queue_worker.dart';
import '../../domain/models/sftp_file_item.dart';
import '../../domain/models/transfer_item.dart';

part 'sftp_providers.g.dart';

/// Returns whether [name] is a single safe remote filename segment.
///
/// Remote paths always use POSIX separators, even when ShellVibe itself runs on
/// Windows. Rejecting separators, dot segments, NUL and absolute paths keeps
/// create/rename/upload operations inside the selected remote directory.
@visibleForTesting
bool isSafeRemoteName(String name) {
  return name.isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.contains('/') &&
      !name.contains('\\') &&
      !name.contains('\u0000') &&
      !p.posix.isAbsolute(name);
}

/// Joins a validated filename to a remote POSIX directory.
@visibleForTesting
String buildSafeRemoteChildPath(String directory, String name) {
  if (!isSafeRemoteName(name)) {
    throw const FormatException(
      'Remote name must be a single safe path segment',
    );
  }
  return p.posix.join(directory, name);
}

/// Provider for [SftpService]
@riverpod
SftpService sftpService(Ref ref) {
  return SftpService();
}

/// Provider for [SftpTransferQueueWorker].
///
/// keepAlive: the transfer queue must survive screen navigation — an
/// autoDispose worker would be torn down (closing the queue controller) while
/// transfers are in flight, failing them mid-write and wiping the queue.
@Riverpod(keepAlive: true)
SftpTransferQueueWorker sftpTransferQueueWorker(Ref ref) {
  final worker = SftpTransferQueueWorker();
  ref.onDispose(() {
    worker.dispose();
  });
  return worker;
}

/// Provider watching the active transfer queue list
@riverpod
Stream<List<TransferItem>> transferQueueStream(Ref ref) {
  final worker = ref.watch(sftpTransferQueueWorkerProvider);
  return worker.watchQueue();
}

/// The remote pane of one terminal tab's session.
class SftpState {
  final SftpClient? remoteClient;

  /// The SSH connection [remoteClient] was opened on. It lives here, not in
  /// the screen, so re-entering the screen sees the channel is already open
  /// instead of opening a new one and closing the old under its transfers.
  final SSHClient? remoteSshClient;

  /// Name of the server [remoteClient] talks to; stamped on transfers.
  final String? remoteHostLabel;
  final String remotePath;
  final List<SftpFileItem> remoteFiles;
  final bool isLoadingRemote;
  final String? remoteError;

  const SftpState({
    this.remoteClient,
    this.remoteSshClient,
    this.remoteHostLabel,
    this.remotePath = '/',
    this.remoteFiles = const [],
    this.isLoadingRemote = false,
    this.remoteError,
  });

  /// [remoteError] is not carried over: leaving it out clears it.
  SftpState copyWith({
    String? remotePath,
    List<SftpFileItem>? remoteFiles,
    bool? isLoadingRemote,
    String? remoteError,
  }) {
    return SftpState(
      remoteClient: remoteClient,
      remoteSshClient: remoteSshClient,
      remoteHostLabel: remoteHostLabel,
      remotePath: remotePath ?? this.remotePath,
      remoteFiles: remoteFiles ?? this.remoteFiles,
      isLoadingRemote: isLoadingRemote ?? this.isLoadingRemote,
      remoteError: remoteError,
    );
  }
}

/// The remote side of the file transfer screen, one per terminal tab.
///
/// Keyed by the tab because every operation here runs on whatever client the
/// state holds: with one shared state, a screen opened for tab B while B was
/// still connecting listed, and deleted, tab A's files under B's name.
///
/// Kept alive while a client is attached, so transfers and the folder the
/// user was in survive leaving the screen; dropped once that client is gone.
@riverpod
class SftpNotifier extends _$SftpNotifier {
  KeepAliveLink? _attached;

  /// Counts listings, so only the latest one started may write the state.
  int _listing = 0;

  /// Folder being listed right now; what a plain refresh reloads, so it does
  /// not undo a move that is still in flight.
  String? _loadingPath;

  @override
  SftpState build(String? sessionId) =>
      // Until the screen has attached a client or said why it cannot.
      const SftpState(isLoadingRemote: true);

  /// Attaches [client], or detaches with null, saying why in [error].
  Future<void> setRemoteClient(
    SftpClient? client, {
    SSHClient? sshClient,
    String? hostLabel,
    String error = 'SFTP connection not established',
  }) async {
    final old = state.remoteClient;
    if (client != null && identical(old, client)) return;
    if (client == null && old == null && state.remoteError == error) return;

    // Whatever is being listed belongs to the old client.
    _listing++;
    _loadingPath = null;

    if (old != null) {
      // A replaced or cleared client must not leak its socket. The worker
      // holds it open until the transfers running on it are done.
      ref.read(sftpTransferQueueWorkerProvider).releaseClient(old);
    }

    if (client == null) {
      state = SftpState(remotePath: state.remotePath, remoteError: error);
      _attached?.close();
      _attached = null;
      return;
    }

    _attached ??= ref.keepAlive();
    state = SftpState(
      remoteClient: client,
      remoteSshClient: sshClient,
      remoteHostLabel: hostLabel,
      remotePath: state.remotePath,
    );
    if (sshClient != null) {
      // The screen may be closed by then, so it cannot be the one to notice.
      void detach() {
        if (ref.mounted && identical(state.remoteClient, client)) {
          unawaited(setRemoteClient(null));
        }
      }

      unawaited(
        sshClient.done.then((_) => detach(), onError: (Object _) => detach()),
      );
    }
    await loadRemoteDirectory();
  }

  /// Whether the remote pane already runs over [sshClient].
  bool isAttachedTo(SSHClient sshClient) =>
      state.remoteClient != null && identical(state.remoteSshClient, sshClient);

  /// The attached client, for an operation that cannot run without one.
  SftpClient _requireClient() =>
      state.remoteClient ??
      (throw StateError('SFTP connection not established'));

  Future<void> loadRemoteDirectory([String? path]) async {
    // The notifier may have been disposed while awaiting; writing state then
    // would throw.
    if (!ref.mounted) return;
    final client = state.remoteClient;
    if (client == null) return;

    final listing = ++_listing;
    final targetPath = _loadingPath = path ?? _loadingPath ?? state.remotePath;
    state = state.copyWith(isLoadingRemote: true);

    try {
      final sftpService = ref.read(sftpServiceProvider);
      final files = await sftpService.listDirectory(client, targetPath);
      if (!ref.mounted || listing != _listing) return;
      _loadingPath = null;
      state = state.copyWith(
        remotePath: targetPath,
        remoteFiles: files,
        isLoadingRemote: false,
      );
    } catch (e) {
      if (!ref.mounted || listing != _listing) return;
      _loadingPath = null;
      state = state.copyWith(
        remoteError: 'Failed to list directory $targetPath: $e',
        isLoadingRemote: false,
      );
    }
  }

  void navigateRemoteUp() {
    if (state.remotePath == '/') return;
    final parent = p.posix.dirname(state.remotePath);
    loadRemoteDirectory(parent);
  }

  // The file operations below throw on failure and leave the listing alone:
  // one failed operation is the caller's to report, not a reason to replace
  // the whole pane with an error.

  Future<void> createRemoteFolder(String directory, String name) async {
    final client = _requireClient();
    final fullPath = buildSafeRemoteChildPath(directory, name);
    await ref.read(sftpServiceProvider).createDirectory(client, fullPath);
    await loadRemoteDirectory();
  }

  Future<void> createRemoteFile(String directory, String name) async {
    final client = _requireClient();
    final fullPath = buildSafeRemoteChildPath(directory, name);
    await ref.read(sftpServiceProvider).createFile(client, fullPath);
    await loadRemoteDirectory();
  }

  Future<void> deleteRemoteItem(SftpFileItem item) async {
    final client = _requireClient();
    // A symlink is unlinked, never rmdir'd: its target is left alone.
    await ref
        .read(sftpServiceProvider)
        .deleteItem(
          client,
          item.path,
          isDirectory: item.isDirectory && !item.isSymlink,
        );
    await loadRemoteDirectory();
  }

  /// Whether renaming [item] to [newName] would replace something. Links are
  /// not followed: a dangling one would be replaced just the same.
  Future<bool> renameWouldOverwrite(SftpFileItem item, String newName) =>
      _remoteExists(
        buildSafeRemoteChildPath(p.posix.dirname(item.path), newName),
        followLink: false,
      );

  /// Replaces an existing [newName] on most servers (`posix-rename`), so the
  /// caller asks first; see [renameWouldOverwrite].
  Future<void> renameRemoteItem(SftpFileItem item, String newName) async {
    final client = _requireClient();
    final newPath = buildSafeRemoteChildPath(
      p.posix.dirname(item.path),
      newName,
    );
    await ref.read(sftpServiceProvider).renameItem(client, item.path, newPath);
    await loadRemoteDirectory();
  }

  Future<void> changeRemotePermissions(
    SftpFileItem item,
    int permissions,
  ) async {
    final client = _requireClient();
    await ref
        .read(sftpServiceProvider)
        .changePermissions(client, item.path, permissions);
    await loadRemoteDirectory();
  }

  Future<void> changeRemoteOwner(
    SftpFileItem item, {
    int? uid,
    int? gid,
  }) async {
    final client = _requireClient();
    await ref
        .read(sftpServiceProvider)
        .changeOwner(client, item.path, uid: uid, gid: gid);
    await loadRemoteDirectory();
  }

  Future<String> readRemoteFileContent(String path) async {
    final client = _requireClient();
    final bytes = await ref.read(sftpServiceProvider).readFile(client, path);
    return utf8.decode(bytes);
  }

  Future<void> saveRemoteFileContent(String path, String content) async {
    final client = _requireClient();
    final bytes = Uint8List.fromList(utf8.encode(content));
    await ref.read(sftpServiceProvider).writeFile(client, path, bytes);
    if (!ref.mounted) return;
    await loadRemoteDirectory();
  }

  /// Whether something is at [path]. Only an answer from the server counts as
  /// "no": a failed connection throws, or the caller would skip its question.
  Future<bool> _remoteExists(String path, {bool followLink = true}) async {
    try {
      await _requireClient().stat(path, followLink: followLink);
      return true;
    } on SftpStatusError {
      return false;
    }
  }

  // The transfers take the folder they go to instead of reading it off the
  // state: they are preceded by awaits (a stat, a question), and the user can
  // open another folder meanwhile.

  /// Whether downloading [item] into [localDirectory] would replace a file.
  Future<bool> downloadWouldOverwrite(
    SftpFileItem item,
    String localDirectory,
  ) async =>
      await FileSystemEntity.type(p.join(localDirectory, item.name)) !=
      FileSystemEntityType.notFound;

  /// Whether uploading [localPath] into [remoteDirectory] would replace a
  /// file. Throws [FormatException] for a name that is not one safe segment.
  Future<bool> uploadWouldOverwrite(String localPath, String remoteDirectory) =>
      _remoteExists(
        buildSafeRemoteChildPath(remoteDirectory, p.basename(localPath)),
      );

  void downloadItem(SftpFileItem item, String localDirectory) {
    ref
        .read(sftpTransferQueueWorkerProvider)
        .enqueueDownload(
          client: _requireClient(),
          remotePath: item.path,
          localPath: p.join(localDirectory, item.name),
          size: item.size,
          sessionId: sessionId,
          hostLabel: state.remoteHostLabel,
        );
  }

  /// Throws [FormatException] for a file name that is not one safe segment.
  void uploadLocalItem(String localPath, String remoteDirectory) {
    ref
        .read(sftpTransferQueueWorkerProvider)
        .enqueueUpload(
          client: _requireClient(),
          localPath: localPath,
          remotePath: buildSafeRemoteChildPath(
            remoteDirectory,
            p.basename(localPath),
          ),
          sessionId: sessionId,
          hostLabel: state.remoteHostLabel,
        );
  }
}

/// The local pane, shared by every session: a workstation has one set of
/// files, and the folder picked for one server is kept for the next.
class LocalFilesState {
  final String path;
  final List<SftpFileItem> files;
  final bool isLoading;
  final String? error;

  const LocalFilesState({
    this.path = '/',
    this.files = const [],
    this.isLoading = false,
    this.error,
  });

  /// [error] is not carried over: leaving it out clears it.
  LocalFilesState copyWith({
    String? path,
    List<SftpFileItem>? files,
    bool? isLoading,
    String? error,
  }) {
    return LocalFilesState(
      path: path ?? this.path,
      files: files ?? this.files,
      isLoading: isLoading ?? this.isLoading,
      error: error,
    );
  }
}

@Riverpod(keepAlive: true)
class LocalFilesNotifier extends _$LocalFilesNotifier {
  /// See [SftpNotifier._listing] and [SftpNotifier._loadingPath].
  int _listing = 0;
  String? _loadingPath;

  @override
  LocalFilesState build() {
    final defaultLocal = _getDefaultLocalPath();
    // Initial local directory load
    Future.microtask(() => loadLocalDirectory(defaultLocal));
    return LocalFilesState(path: defaultLocal);
  }

  static String _getDefaultLocalPath() {
    try {
      return Directory.current.path;
    } catch (_) {
      return '/';
    }
  }

  Future<void> loadLocalDirectory([String? path]) async {
    if (!ref.mounted) return;
    final listing = ++_listing;
    var targetPath = _loadingPath = path ?? _loadingPath ?? state.path;
    state = state.copyWith(isLoading: true);

    try {
      var dir = Directory(targetPath);

      // On mobile (Android/iOS) or when root directory '/' fails, resolve accessible app storage
      if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
        if (targetPath == '/' || !dir.existsSync()) {
          try {
            final docsDir = await getApplicationDocumentsDirectory();
            targetPath = docsDir.path;
            dir = Directory(targetPath);
          } catch (_) {}
        }
      }

      if (!ref.mounted || listing != _listing) return;
      if (!dir.existsSync()) {
        _loadingPath = null;
        state = state.copyWith(
          error: 'Directory does not exist: $targetPath',
          isLoading: false,
        );
        return;
      }

      List<FileSystemEntity> entities;
      try {
        entities = await dir.list().toList();
      } on FileSystemException catch (_) {
        // Fallback for Android Permission Denied (errno = 13) or unreadable system path
        if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
          try {
            final docsDir = await getApplicationDocumentsDirectory();
            targetPath = docsDir.path;
            dir = Directory(targetPath);
            entities = await dir.list().toList();
          } catch (_) {
            rethrow;
          }
        } else {
          rethrow;
        }
      }

      final items = <SftpFileItem>[];

      // Async stat: statSync per entry blocks the UI isolate for seconds on
      // large directories.
      for (final entity in entities) {
        try {
          final stat = await entity.stat();
          items.add(SftpFileItem.fromFileSystemEntity(entity, stat: stat));
        } catch (_) {}
      }

      items.sort((a, b) {
        if (a.isDirectory && !b.isDirectory) return -1;
        if (!a.isDirectory && b.isDirectory) return 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });

      if (!ref.mounted || listing != _listing) return;
      _loadingPath = null;
      state = state.copyWith(path: targetPath, files: items, isLoading: false);
    } catch (e) {
      if (!ref.mounted || listing != _listing) return;
      _loadingPath = null;
      state = state.copyWith(
        error: 'Failed to list local directory: $e',
        isLoading: false,
      );
    }
  }

  void navigateLocalUp() {
    final parent = p.dirname(state.path);
    if (parent == state.path) return;
    loadLocalDirectory(parent);
  }

  Future<void> deleteLocalItem(SftpFileItem item) async {
    if (item.isDirectory) {
      await Directory(item.path).delete(recursive: true);
    } else {
      await File(item.path).delete();
    }
    await loadLocalDirectory();
  }
}
