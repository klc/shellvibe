import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Thrown when neither the secret file nor its backup can be opened.
///
/// Both are left on disk as they were: a refusal that passes (DPAPI not ready
/// right after sign-in) opens them on a later read. One that does not is left
/// to the user, who gives them up with a vault reset.
class SecretStoreUnreadableException implements Exception {
  final Object? cause;

  const SecretStoreUnreadableException(this.cause);

  @override
  String toString() =>
      'SecretStoreUnreadableException: the stored secrets could not be '
      'opened: $cause';
}

/// The one file `flutter_secure_storage_windows` keeps every secret in, with
/// a backup beside it.
///
/// The plugin (4.2.2) loses the whole file, the vault key included, in three
/// ways. It **deletes** a file it cannot decrypt, decode or parse, even when
/// the refusal is a passing one. It **overwrites** the file in place, so a
/// crash or a full disk half way leaves one it will delete on the next read.
/// And it reads a file it cannot open as **empty**, so a write that hits that
/// moment stores its one value over all the others.
///
/// The backup is a byte copy, so it is sealed by the same DPAPI protection
/// and nothing is ever written in the clear. It is taken only from bytes that
/// were just opened, and used only once the file itself is gone. Every write
/// and delete refreshes it, or a deleted secret would come back with it.
///
/// Not safe for overlapping calls: `SecureStorageService` queues them.
class RecoverableSecretFile {
  final FlutterSecureStorage _storage;
  final Future<File> Function() _locate;

  /// How long to wait before asking again after a refusal.
  final Duration retryDelay;

  RecoverableSecretFile({
    required this._storage,
    required this._locate,
    this.retryDelay = const Duration(milliseconds: 250),
  });

  /// The bytes the last successful [_open] read, or null when they changed
  /// underneath it and prove nothing.
  Uint8List? _opened;

  /// What the backup holds, once written by this process.
  Uint8List? _backedUp;

  /// The last [_open] failed, so the next one does not wait again: a launch
  /// reads dozens of keys.
  bool _failing = false;

  static File _backupOf(File file) => File('${file.path}.bak');

  Future<Map<String, String>> readAll() async {
    final secrets = await _open();
    await _backUp(secrets);
    return secrets;
  }

  Future<void> write(String key, String value) => _change(key, value);

  Future<void> delete(String key) => _change(key, null);

  /// Gives up a store that cannot be opened, so a new one can be started.
  /// Leaves one that opens alone.
  Future<void> discardUnreadable() async {
    try {
      await _open();
    } on SecretStoreUnreadableException {
      final file = await _locate();
      await _dropBackup(file);
      if (await file.exists()) await file.delete();
      _failing = false;
    }
  }

  Future<Map<String, String>> _open() async {
    final file = await _locate();
    final backup = _backupOf(file);
    final original = await _bytesOf(file);
    Object? error;

    Future<Map<String, String>?> attempt() async {
      try {
        final before = await _bytesOf(file);
        final secrets = await _storage.readAll();
        // The plugin answers "no secrets" for a file it could not read. A
        // store that is really empty has no backup; see [_change].
        if (secrets.isEmpty && await backup.exists()) {
          error = FileSystemException('Read back empty', file.path);
          return null;
        }
        _opened = listEquals(before, await _bytesOf(file)) ? before : null;
        _failing = false;
        return secrets;
      } catch (e) {
        error = e;
        return null;
      }
    }

    if (original == null && !await file.exists() && !await backup.exists()) {
      _opened = null;
      return {};
    }

    if (await file.exists()) {
      final first = await attempt();
      if (first != null) return first;
      if (!_failing) {
        await Future<void>.delayed(retryDelay);
        if (original != null && !await file.exists()) {
          await _replace(file, original);
        }
        if (await file.exists()) {
          final second = await attempt();
          if (second != null) return second;
        }
      }
    }

    // Only over a file that is gone: one still there may be good and merely
    // held open by a virus scanner.
    if (!await file.exists()) {
      final copy = await _bytesOf(backup);
      if (copy != null) {
        await _replace(file, copy);
        final restored = await attempt();
        if (restored != null) {
          debugPrint('[SecureStorage] secrets restored from the backup');
          return restored;
        }
      }
    }

    if (original != null && !await file.exists()) {
      await _replace(file, original);
    }
    _failing = true;
    throw SecretStoreUnreadableException(error);
  }

  Future<void> _change(String key, String? value) async {
    final before = await readAll();
    if (before[key] == value) return;
    final intact = _opened;
    final expected = {...before}..remove(key);
    if (value != null) expected[key] = value;

    final file = await _locate();
    await _requireRoom(file, expected);
    // An empty store keeps no backup, which is how [_open] tells one from a
    // file the plugin failed to read.
    if (expected.isEmpty) await _dropBackup(file);

    (Object, StackTrace)? failure;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        value == null
            ? await _storage.delete(key: key)
            : await _storage.write(key: key, value: value);
        final after = await _open();
        if (after[key] == value &&
            expected.entries.every((e) => after[e.key] == e.value)) {
          await _backUp(after);
          return;
        }
        throw FileSystemException('The change was not stored', file.path);
      } catch (e, st) {
        failure = (e, st);
      }
      // Back to what was there, whatever the failed change left behind.
      if (intact != null) await _replace(file, intact);
    }
    Error.throwWithStackTrace(failure!.$1, failure.$2);
  }

  /// The plugin retries a failed write without pause and without end, having
  /// emptied the file first. With no room for the new contents, fail before
  /// it starts, while the old ones are intact.
  Future<void> _requireRoom(File file, Map<String, String> contents) async {
    // DPAPI adds a few hundred bytes.
    final size = utf8.encode(jsonEncode(contents)).length + 1024;
    final scratch = File('${file.path}.tmp');
    try {
      await scratch.parent.create(recursive: true);
      await scratch.writeAsBytes(Uint8List(size), flush: true);
    } finally {
      if (await scratch.exists()) await scratch.delete();
    }
  }

  /// Best effort: the secrets were just read, and a backup that could not be
  /// written is tried again on the next read.
  Future<void> _backUp(Map<String, String> secrets) async {
    final opened = _opened;
    if (opened == null || secrets.isEmpty) return;
    if (listEquals(opened, _backedUp)) return;
    try {
      await _replace(_backupOf(await _locate()), opened);
      _backedUp = opened;
    } on FileSystemException catch (e) {
      debugPrint('[SecureStorage] backup not written: $e');
    }
  }

  Future<void> _dropBackup(File file) async {
    _backedUp = null;
    final backup = _backupOf(file);
    if (await backup.exists()) await backup.delete();
  }

  static Future<Uint8List?> _bytesOf(File file) async {
    try {
      return await file.readAsBytes();
    } on FileSystemException {
      return null;
    }
  }

  /// Written beside [target] and moved over it, so [target] is never half
  /// written.
  static Future<void> _replace(File target, Uint8List bytes) async {
    final next = File('${target.path}.tmp');
    await next.writeAsBytes(bytes, flush: true);
    await next.rename(target.path);
  }
}
