import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/api/api_exception.dart';
import 'package:shellvibe/core/sync/device_handoff.dart';
import 'package:shellvibe/features/cloud_backup/data/account_key_api.dart';
import 'package:shellvibe/features/cloud_backup/domain/device_handoff_service.dart';

/// How long two devices wait for each other, and what ends it.
void main() {
  late _Mailbox mailbox;
  final key = Uint8List.fromList(List<int>.filled(32, 7));

  setUp(() => mailbox = _Mailbox());

  DeviceHandoffService service({
    Duration lifetime = const Duration(seconds: 20),
  }) => DeviceHandoffService(
    api: mailbox,
    userId: 'user-1',
    pollInterval: const Duration(milliseconds: 1),
    lifetime: lifetime,
  );

  test(
    'a device whose clock is ahead of the server\'s still transfers',
    () async {
      // To it, the code ran out before it was shown.
      mailbox.expiresAt = DateTime.now().toUtc().subtract(
        const Duration(minutes: 5),
      );

      final shown = await service().show(gives: true);
      final giving = shown.complete(accountKey: key);

      expect(await service().scan(shown.code), key);
      expect(await giving, isNull);
    },
  );

  test('requests that do not get through do not end the wait', () async {
    final shown = await service().show(gives: true);
    mailbox.failures = [
      const ApiTransportException('dropped'),
      const ApiException(statusCode: 503, code: 'x', message: 'x'),
      const ApiException(statusCode: 429, code: 'rate_limited', message: 'x'),
    ];
    final giving = shown.complete(accountKey: key);

    expect(await service().scan(shown.code), key);
    expect(await giving, isNull);
    expect(mailbox.failures, isEmpty);
  });

  test('a mailbox the server closed does', () async {
    final shown = await service().show(gives: true);
    await mailbox.close('m');

    await expectLater(
      shown.complete(accountKey: key),
      throwsA(_says('This code has expired. Show a new one.')),
    );
    await expectLater(
      service().scan(shown.code),
      throwsA(_says('This code has expired. Show a new one.')),
    );
  });

  test('a code nobody scanned is not listened for past its lifetime', () async {
    // Whatever the server says: a photograph of it must not work later.
    final shown = await service(
      lifetime: const Duration(milliseconds: 30),
    ).show(gives: true);

    await expectLater(
      shown.complete(accountKey: key),
      throwsA(_says('This code has expired. Show a new one.')),
    );
  });

  test('a server that never came back is named as the reason', () async {
    final shown = await service(
      lifetime: const Duration(milliseconds: 30),
    ).show(gives: true);
    mailbox.down = true;

    await expectLater(
      shown.complete(accountKey: key),
      throwsA(_says('The server could not be reached.')),
    );
  });
}

Matcher _says(String message) =>
    isA<HandoffException>().having((e) => e.message, 'message', message);

final class _Mailbox implements HandoffTransport {
  DateTime expiresAt = DateTime.now().toUtc().add(const Duration(minutes: 3));
  List<ApiFailure> failures = [];
  bool down = false;
  bool _open = true;
  String? _offer;
  String? _answer;

  HandoffMailbox get _state => HandoffMailbox(
    id: 'm',
    offer: _offer,
    answer: _answer,
    expiresAt: expiresAt,
  );

  void _checkOpen() {
    if (_open) return;
    throw const ApiException(
      statusCode: 404,
      code: 'handoff_not_found',
      message: 'gone',
    );
  }

  @override
  Future<HandoffMailbox> open() async => _state;

  @override
  Future<HandoffMailbox> read(String id) async {
    if (down) throw const ApiTransportException('down');
    if (failures.isNotEmpty) throw failures.removeAt(0);
    _checkOpen();

    return _state;
  }

  @override
  Future<void> writeOffer(String id, String message) async {
    _checkOpen();
    _offer = message;
  }

  @override
  Future<void> writeAnswer(String id, String message) async {
    _checkOpen();
    _answer = message;
  }

  @override
  Future<void> close(String id) async => _open = false;
}
