import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/api/api_client.dart';
import 'package:shellvibe/features/cloud_backup/data/account_key_api.dart';

import '../../../support/fake_api_transport.dart';

void main() {
  // A `Future<void>` that is really a `Future<ApiResponse>` turns a
  // `catchError((_) {})` into "The error handler of Future.catchError must
  // return a value of the future's type", an unhandled error.
  test('a failed close can be swallowed with catchError', () async {
    final transport = FakeApiTransport()..enqueue(status: 404);
    final api = HandoffApi(
      client: ApiClient(transport: transport, tokenProvider: () async => 't'),
    );

    await api.close('gone').catchError((_) {});
  });
}
