import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:wholesale_pos_app/core/backend/app_backend.dart';
import 'package:wholesale_pos_app/features/settings/shop_details_section.dart';

// Shop details that do not load say so, send nothing, and work again on retry.
void main() {
  testWidgets('a failed load says so and Try again shows the name', (
    tester,
  ) async {
    final sent = <String>[];
    var failedOnce = false;
    final api = CloudApiClient(
      url: 'http://127.0.0.1/pos-api',
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        sent.add(body['action'] as String);
        if (body['action'] == 'get_shop_profile' && !failedOnce) {
          failedOnce = true;
          return http.Response(
            jsonEncode({'ok': false, 'error': 'Server down'}),
            500,
          );
        }
        return http.Response(
          jsonEncode({
            'ok': true,
            'shop_profile': {'name': 'Aymeni', 'phone': '0911000001'},
          }),
          200,
        );
      }),
    )..token = 'session';
    final backend = _WebBackend(api);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ShopDetailsSection(backend: backend, userId: 'o'),
        ),
      ),
    );
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();

    expect(find.text('Could not load the shop details.'), findsOneWidget);
    expect(find.text('Save'), findsNothing);
    expect(sent, ['get_shop_profile']);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    expect(find.text('Could not load the shop details.'), findsNothing);
    expect(find.text('Aymeni'), findsOneWidget);
    expect(find.text('Save'), findsOneWidget);
    expect(sent, ['get_shop_profile', 'get_shop_profile']);
  });
}

class _WebBackend extends AppBackend {
  _WebBackend(this.cloudApi);

  @override
  final CloudApiClient cloudApi;
  @override
  late final ShopProfileRepository shopProfile = CloudShopProfileRepository(
    cloudApi,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
