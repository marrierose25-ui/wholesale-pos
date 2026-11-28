import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';

void main() {
  test(
    'cloud POS lookup calls narrow actions and hydrates safe matches',
    () async {
      final calls = <Map<String, dynamic>>[];
      final client = MockClient((request) async {
        calls.add(jsonDecode(request.body) as Map<String, dynamic>);
        final action = calls.last['action'];
        if (action == 'list_sellable_stores') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'stores': [
                {'id': 'store-1', 'name': 'Direct'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(
          jsonEncode({
            'ok': true,
            'matches': [
              {
                'product': {
                  'id': 'product-1',
                  'name': 'Sugar',
                  'code': 'SUGAR',
                  'category': null,
                  'unit': 'Kg',
                  'selling_price_minor_units': 11000,
                  'is_active': 1,
                  'created_at': '2026-11-28T00:00:00Z',
                  'updated_at': '2026-11-28T00:00:00Z',
                },
                'store_id': 'store-1',
                'store_name': 'Direct',
                'on_hand_milliunits': 12500,
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final repository = CloudInventoryRepository(
        CloudApiClient(url: 'https://example.test/pos-api', client: client),
      );

      final stores = await repository.getSellableStores();
      final matches = await repository.searchProducts(
        storeId: 'store-1',
        query: 'sug',
        limit: 5,
      );

      expect(stores.single.id, 'store-1');
      expect(matches.single.product.id, 'product-1');
      expect(matches.single.product.boughtPriceMinorUnits, 0);
      expect(matches.single.storeId, 'store-1');
      expect(matches.single.onHandMilliunits, 12500);
      expect(calls[0]['action'], 'list_sellable_stores');
      expect(calls[1]['action'], 'search_pos_products');
      expect(calls[1]['store_id'], 'store-1');
      expect(calls[1]['query'], 'sug');
      expect(calls[1]['limit'], 5);
    },
  );
}
