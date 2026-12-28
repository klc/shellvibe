import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shellvibe/core/api/api_transport.dart';
import 'package:shellvibe/features/mcp/data/jev_risk_scorer.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

class _Transport implements ApiTransport {
  Future<ApiRawResponse> Function() answer = () async =>
      const ApiRawResponse(statusCode: 500);
  final sent = <ApiRawRequest>[];

  @override
  Future<ApiRawResponse> send(ApiRawRequest request) {
    sent.add(request);
    return answer();
  }

  @override
  void close() {}
}

Future<ApiRawResponse> Function() _body(String body, [int status = 200]) =>
    () async => ApiRawResponse(statusCode: status, body: body);

String _risk(Object? score) => jsonEncode({
  'answers': {
    'risk': {'score': score},
  },
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Transport transport;
  late JevRiskScorer scorer;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    transport = _Transport()..answer = _body(_risk(1.2));
    scorer = JevRiskScorer(
      storage: SecureStorageService(),
      transport: transport,
    );
  });

  Future<double?> score([String command = 'npm ci']) =>
      scorer.score(command: command, cwd: '/srv/app');

  test('sends the command to TypeSafe with the saved key', () async {
    expect(await scorer.saveKey('k1'), isTrue);
    transport.sent.clear();

    expect(await score(), 1.2);

    final request = transport.sent.single;
    expect(request.url.toString(), 'https://api.typesafe.ai/v1/systemone');
    expect(request.headers['Authorization'], 'Bearer k1');
    final body = jsonDecode(request.body!) as Map;
    expect(body['model'], 'jev-1.16.0');
    expect(body['state'], {
      'command': 'npm ci',
      'working_directory': '/srv/app',
    });
  });

  test('a key Jev does not accept is not saved', () async {
    transport.answer = _body('{}', 401);
    expect(await scorer.saveKey('bad'), isFalse);
    expect(await scorer.hasKey(), isFalse);
  });

  test('without a key nothing is sent', () async {
    expect(await score(), isNull);
    await scorer.saveKey('k1');
    await scorer.removeKey();
    transport.sent.clear();
    expect(await score(), isNull);
    expect(transport.sent, isEmpty);
  });

  test('anything but a score from 0 to 4 is no score', () async {
    await scorer.saveKey('k1');
    for (final answer in [
      _body(_risk(1), 429),
      _body('not json'),
      _body('{}'),
      _body('[]'),
      _body(_risk(null)),
      _body(_risk('0')),
      _body(_risk(-1)),
      _body(_risk(9)),
      () async => throw StateError('offline'),
    ]) {
      transport.answer = answer;
      expect(await score(), isNull);
    }
  });

  testWidgets('no answer within 3 seconds is no score', (tester) async {
    await scorer.saveKey('k1');
    transport.answer = () => Completer<ApiRawResponse>().future;
    var done = false;
    double? result = 0;
    unawaited(
      score().then((value) {
        done = true;
        result = value;
      }),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(done, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(done, isTrue);
    expect(result, isNull);
  });

  test('a command with a secret in it never leaves the device', () async {
    await scorer.saveKey('k1');
    transport.sent.clear();
    for (final command in [
      "mysql -u root -p'hunter2' shop",
      'mysqldump -phunter2 shop > /tmp/x.sql',
      'PGPASSWORD=hunter2 psql shop',
      'MYSQL_PWD=hunter2 mysql shop',
      'export DB_PASS=hunter2',
      'curl -u admin:hunter2 https://x.test',
      'curl -s --user admin:hunter2 https://x.test',
      'curl -H "Authorization: Basic aHVudGVyMg==" https://x.test',
      'git clone https://me:hunter2@git.test/a.git',
      'vault login --token hunter2',
      'docker login --username me --password hunter2',
      "mysql -e \"CREATE USER a IDENTIFIED BY 'hunter2'\"",
      "psql -c \"ALTER USER a WITH PASSWORD 'hunter2'\"",
      'redis-cli -a hunter2 ping',
      'echo root:hunter2 | chpasswd',
    ]) {
      expect(await score(command), isNull, reason: command);
    }
    expect(transport.sent, isEmpty);
  });

  test('ordinary commands are not mistaken for secrets', () {
    for (final command in [
      'mkdir -p storage/logs',
      'mysql -u app -p shop',
      'mysql -h db -P3306 shop -e "SHOW TABLES"',
      'docker run -d -u 1000:1000 -p 8080:80 nginx',
      'curl -s http://localhost:8080/health',
      'git commit -am "fix login redirect"',
      'scp -P 22 a.txt b:/tmp',
    ]) {
      expect(JevRiskScorer.carriesSecret(command), isFalse, reason: command);
    }
  });
}
