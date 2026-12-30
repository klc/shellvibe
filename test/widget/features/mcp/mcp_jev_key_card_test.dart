import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:shellvibe/core/api/api_transport.dart';
import 'package:shellvibe/features/mcp/data/jev_risk_scorer.dart';
import 'package:shellvibe/features/mcp/presentation/widgets/mcp_jev_key_card.dart';
import 'package:shellvibe/shared/storage/secure_storage_service.dart';

/// Accepts only the key `good`.
class _Transport implements ApiTransport {
  @override
  Future<ApiRawResponse> send(ApiRawRequest request) async =>
      request.headers['Authorization'] == 'Bearer good'
      ? const ApiRawResponse(
          statusCode: 200,
          body: '{"answers":{"risk":{"score":0}}}',
        )
      : const ApiRawResponse(statusCode: 401);

  @override
  void close() {}
}

void main() {
  testWidgets('saves only a key that works, and removes it', (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    final scorer = JevRiskScorer(
      storage: SecureStorageService(),
      transport: _Transport(),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [jevRiskScorerProvider.overrideWithValue(scorer)],
        child: ShadTheme(
          data: ShadThemeData(
            colorScheme: const ShadSlateColorScheme.light(),
            brightness: Brightness.light,
          ),
          child: MaterialApp(
            builder: (context, child) => ShadToaster(child: child!),
            home: const Scaffold(body: McpJevKeyCard()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final field = find.byKey(const Key('mcp_jev_key_field'));
    final save = find.byKey(const Key('mcp_jev_key_save'));
    final remove = find.byKey(const Key('mcp_jev_key_remove'));

    await tester.enterText(field, 'bad');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.textContaining('did not answer with this key'), findsOneWidget);
    expect(await scorer.hasKey(), isFalse);

    await tester.enterText(field, ' good ');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    expect(await scorer.hasKey(), isTrue);

    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(field, findsOneWidget);
    expect(await scorer.hasKey(), isFalse);
  });
}
