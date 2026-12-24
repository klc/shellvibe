import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/crypto/encryption_engine.dart';
import 'package:shellvibe/features/vault/data/vault_key_service.dart';
import 'package:shellvibe/shared/storage/recoverable_secret_file.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

/// What flutter_secure_storage_windows 4.2.2 does with its file
/// (`DpapiJsonFileMapStorage`), with a stand-in for DPAPI: a file it cannot
/// open is deleted and the error rethrown, one it cannot read is an empty map,
/// and a save truncates and rewrites in place.
class _WindowsPlugin implements FlutterSecureStorage {
  _WindowsPlugin(this.file);

  final File file;

  /// How many more times "DPAPI" refuses a file that is perfectly good.
  int refusals = 0;

  /// How many more loads find the file held open by somebody else.
  int unreadable = 0;

  /// Loads to let through before [unreadable] starts counting.
  int unreadableAfter = 0;

  /// The next save stops half way, as a power cut would.
  bool cutNextSave = false;

  int saves = 0;

  static Uint8List seal(Map<String, String> map) => Uint8List.fromList([
    ...utf8.encode('SEALED'),
    for (final b in utf8.encode('${jsonEncode(map)}#')) b ^ 0x5a,
  ]);

  Map<String, String> _load() {
    if (!file.existsSync()) return {};
    if (unreadable > 0 && unreadableAfter-- <= 0) {
      unreadable--;
      return {};
    }
    final bytes = file.readAsBytesSync();
    try {
      if (refusals > 0) {
        refusals--;
        throw const FormatException('CryptUnprotectData');
      }
      if (bytes.length < 6 || utf8.decode(bytes.sublist(0, 6)) != 'SEALED') {
        throw const FormatException('CryptUnprotectData');
      }
      final text = utf8.decode([for (final b in bytes.skip(6)) b ^ 0x5a]);
      if (!text.endsWith('#')) throw const FormatException('truncated');
      return (jsonDecode(text.substring(0, text.length - 1)) as Map)
          .cast<String, String>();
    } on FormatException {
      file.deleteSync();
      rethrow;
    }
  }

  void _save(Map<String, String> map) {
    saves++;
    final bytes = seal(map);
    if (cutNextSave) {
      cutNextSave = false;
      file.writeAsBytesSync(bytes.sublist(0, bytes.length ~/ 2));
      throw const _PowerCut();
    }
    file.writeAsBytesSync(bytes);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final args = invocation.namedArguments;
    switch (invocation.memberName) {
      case #readAll:
        return Future.sync(_load);
      case #read:
        return Future<String?>.sync(() => _load()[args[#key]]);
      case #containsKey:
        return Future.sync(() => _load().containsKey(args[#key]));
      case #write:
        return Future.sync(
          () => _save(_load()..[args[#key] as String] = args[#value] as String),
        );
      case #delete:
        return Future.sync(() {
          final map = _load();
          if (map.remove(args[#key]) != null) _save(map);
        });
    }
    return super.noSuchMethod(invocation);
  }
}

class _PowerCut implements Exception {
  const _PowerCut();
}

void main() {
  late Directory dir;
  late File file;
  late File backup;
  late _WindowsPlugin plugin;

  /// A launch: nothing in memory, whatever is on disk.
  SecureStorageService launch() {
    plugin = _WindowsPlugin(file);
    return SecureStorageService(
      storage: plugin,
      secretFile: RecoverableSecretFile(
        storage: plugin,
        locate: () async => file,
        retryDelay: Duration.zero,
      ),
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('secret_file');
    file = File('${dir.path}/flutter_secure_storage.dat');
    backup = File('${file.path}.bak');
  });

  tearDown(() => dir.delete(recursive: true));

  Future<SecureStorageService> seeded() async {
    final storage = launch();
    await storage.write(key: 'vault', value: 'KEY');
    await storage.write(key: 'token', value: 'TOKEN');
    return storage;
  }

  test('a file cut short by a crash comes back from the backup', () async {
    await seeded();
    final whole = await file.readAsBytes();
    for (final broken in [
      Uint8List(0),
      whole.sublist(0, 20),
      Uint8List.fromList(utf8.encode('garbage')),
    ]) {
      await file.writeAsBytes(broken);

      final storage = launch();

      expect(await storage.read(key: 'vault'), 'KEY');
      expect(await storage.read(key: 'token'), 'TOKEN');
      expect(await file.readAsBytes(), whole);
    }
  });

  test('a file deleted before the restore ran still comes back', () async {
    await seeded();
    await file.delete();

    expect(await launch().read(key: 'vault'), 'KEY');
  });

  test('a passing refusal costs nothing, even with no backup yet', () async {
    // The first launch of the build that starts keeping one.
    await file.writeAsBytes(_WindowsPlugin.seal({'vault': 'KEY'}));
    final storage = launch();
    plugin.refusals = 1;

    expect(await storage.read(key: 'vault'), 'KEY');
    expect(await file.exists(), isTrue);
  });

  test('a passing refusal does not go back to an older backup', () async {
    await seeded();
    await file.writeAsBytes(
      _WindowsPlugin.seal({'vault': 'KEY', 'token': 'NEWER'}),
    );
    final storage = launch();
    plugin.refusals = 1;

    expect(await storage.read(key: 'token'), 'NEWER');
  });

  test('a refusal that lasts keeps both files and says so', () async {
    await seeded();
    final whole = await file.readAsBytes();
    final storage = launch();
    plugin.refusals = 100;

    for (var i = 0; i < 3; i++) {
      await expectLater(
        storage.read(key: 'vault'),
        throwsA(isA<SecretStoreUnreadableException>()),
      );
      await expectLater(
        storage.write(key: 'token', value: 'x'),
        throwsA(isA<SecretStoreUnreadableException>()),
      );
    }
    expect(await file.readAsBytes(), whole);
    expect(await backup.readAsBytes(), whole);

    // DPAPI answers again.
    plugin.refusals = 0;
    expect(await storage.read(key: 'vault'), 'KEY');
  });

  test('a file that cannot be read is not reported as empty', () async {
    await seeded();
    final storage = launch();
    plugin.unreadable = 1;
    expect(await storage.read(key: 'vault'), 'KEY');

    plugin.unreadable = 100;
    await expectLater(
      storage.read(key: 'vault'),
      throwsA(isA<SecretStoreUnreadableException>()),
    );
    expect(await file.exists(), isTrue);
  });

  test('a write that read the file as empty does not wipe the rest', () async {
    final storage = await seeded();
    // Our read succeeds; the plugin's own, inside the write, does not.
    plugin
      ..unreadableAfter = 1
      ..unreadable = 1;

    await storage.write(key: 'token', value: 'NEW');

    expect(await storage.read(key: 'vault'), 'KEY');
    expect(await storage.read(key: 'token'), 'NEW');
  });

  test('a write that fails half way leaves the old secrets', () async {
    final storage = await seeded();
    plugin.cutNextSave = true;

    // The second try lands.
    await storage.write(key: 'token', value: 'NEW');

    expect(await storage.read(key: 'vault'), 'KEY');
    expect(await storage.read(key: 'token'), 'NEW');
  });

  test('a bad file never replaces a good backup', () async {
    await seeded();
    final whole = await backup.readAsBytes();
    await file.writeAsBytes(utf8.encode('garbage'));
    final storage = launch();
    plugin.refusals = 100;

    await expectLater(storage.read(key: 'vault'), throwsException);

    expect(await backup.readAsBytes(), whole);
  });

  test('a deleted secret does not come back with the backup', () async {
    final storage = await seeded();
    await storage.delete(key: 'vault');

    expect(await backup.readAsBytes(), await file.readAsBytes());
    await file.writeAsBytes(Uint8List(0));

    final next = launch();
    expect(await next.read(key: 'vault'), isNull);
    expect(await next.read(key: 'token'), 'TOKEN');
  });

  test('deleting the last secret takes the backup with it', () async {
    final storage = await seeded();
    await storage.delete(key: 'vault');
    await storage.delete(key: 'token');

    expect(await backup.exists(), isFalse);
    expect(await storage.read(key: 'token'), isNull);
    await storage.write(key: 'token', value: 'AGAIN');
    expect(await launch().read(key: 'token'), 'AGAIN');
  });

  test('nothing readable is written beside the file', () async {
    await seeded();

    for (final entry in dir.listSync().whereType<File>()) {
      final text = latin1.decode(entry.readAsBytesSync());
      expect(text, isNot(contains('TOKEN')), reason: entry.path);
    }
    expect(dir.listSync(), hasLength(2));
  });

  test('writing the value already stored does not touch the file', () async {
    final storage = await seeded();
    final saves = plugin.saves;

    await storage.write(key: 'token', value: 'TOKEN');

    expect(plugin.saves, saves);
  });

  test('a full disk fails the write before the file is emptied', () async {
    final storage = await seeded();
    final whole = await file.readAsBytes();
    // Stands in for a full disk: the scratch copy cannot be written.
    await Directory('${file.path}.tmp').create();

    await expectLater(
      storage.write(key: 'token', value: 'NEW'),
      throwsA(isA<FileSystemException>()),
    );

    expect(await file.readAsBytes(), whole);
  });

  group('the vault', () {
    VaultKeyService vault(SecureStorageService storage) => VaultKeyService(
      encryptionEngine: EncryptionEngine(),
      secureStorageService: storage,
      hasEncryptedData: () async => true,
    );

    test('keeps its key through a broken file', () async {
      final storage = launch();
      await storage.saveMasterKey(List.filled(32, 7));
      await file.writeAsBytes(Uint8List(0));

      final next = vault(launch());

      expect(await next.isKeyLost(), isFalse);
      expect(await (await next.getDek()).extractBytes(), List.filled(32, 7));
    });

    test('a reset removes the key from the backup too', () async {
      final storage = await seeded();
      await storage.saveMasterKey(List.filled(32, 7));

      await vault(storage).reset();
      await file.writeAsBytes(Uint8List(0));

      final next = launch();
      expect(await next.getMasterKey(), isNull);
      expect(await next.read(key: 'token'), 'TOKEN');
    });

    test('a store that never opens can be reset', () async {
      await seeded();
      await file.writeAsBytes(utf8.encode('garbage'));
      await backup.writeAsBytes(utf8.encode('garbage'));
      final storage = launch();
      final keys = vault(storage);
      expect(await keys.isKeyLost(), isTrue);

      await keys.reset();

      await storage.write(key: 'token', value: 'NEW');
      expect(await launch().read(key: 'token'), 'NEW');
    });
  });
}
