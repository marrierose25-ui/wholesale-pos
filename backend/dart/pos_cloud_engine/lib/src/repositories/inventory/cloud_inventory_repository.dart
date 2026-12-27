import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

/// Cloud [InventoryRepository] over the `pos-api` Edge Function. Mirrors the
/// native contract: stores, per-store stock, and the atomic
/// product+opening-stock create (one server RPC, since the browser has no
/// local transaction).
class CloudInventoryRepository
    implements
        InventoryRepository,
        PosInventoryRepository,
        StorePosConfigurationRepository,
        InventoryConflictRepository {
  final CloudApiClient _api;

  CloudInventoryRepository(this._api);

  @override
  Future<List<Store>> getStores() async {
    final res = await _api.call('list_stores', const {});
    return [
      for (final row in (res['stores'] as List? ?? const []))
        Store.fromMap(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<List<PosSellableStore>> getSellableStores() async {
    final res = await _api.call('list_sellable_stores', const {});
    return [
      for (final row in (res['stores'] as List? ?? const []))
        PosSellableStore(
          id: (row as Map)['id'] as String,
          name: row['name'] as String,
          autoPicklist: row['auto_picklist'] == true,
        ),
    ];
  }

  @override
  Future<List<PosInventoryProductMatch>> searchProducts({
    required String storeId,
    required String query,
    int limit = 20,
  }) async {
    final res = await _api.call('search_pos_products', {
      'store_id': storeId,
      'query': query,
      'limit': limit.clamp(1, 50),
    });
    return [
      for (final row in (res['matches'] as List? ?? const []))
        PosInventoryProductMatch(
          product: Product.fromMap(
            Map<String, dynamic>.from((row as Map)['product'] as Map),
          ),
          storeId: row['store_id'] as String,
          storeName: row['store_name'] as String,
          onHandMilliunits: ((row)['on_hand_milliunits'] as num?)?.toInt() ?? 0,
        ),
    ];
  }

  @override
  Future<void> createStore(String name) async {
    await _api.call('create_store', {'name': name});
  }

  @override
  Future<void> renameStore(String id, String name) async {
    await _api.call('rename_store', {'id': id, 'name': name});
  }

  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {
    await _api.call('set_store_pos_deduction', {'id': id, 'enabled': enabled});
  }

  @override
  Future<void> setStoreAutoPicklist(String id, bool enabled) async {
    await _api.call('set_store_auto_picklist', {'id': id, 'enabled': enabled});
  }

  @override
  Future<void> setStorePosDirectDeductionAsOwner(
    String id,
    bool enabled, {
    required String userId,
  }) async {
    await setStorePosDirectDeduction(id, enabled);
  }

  @override
  Future<void> setStoreAutoPicklistAsOwner(
    String id,
    bool enabled, {
    required String userId,
  }) async {
    await setStoreAutoPicklist(id, enabled);
  }

  @override
  bool get requiresOwnerAuthentication => !_api.isSignedIn;

  @override
  Future<void> authenticateOwner({
    required String username,
    required String password,
  }) async {
    if (_api.isSignedIn) return;
    final result = await _api.call('login', {
      'activation_code': _api.activationCode,
      'username': PhoneNumber.loginIdentifier(username),
      'password': password,
    });
    final token = result['token'];
    if (token is! String || token.isEmpty) {
      throw CloudApiException('Cloud owner sign-in did not return a session.');
    }
    _api.token = token;
  }

  @override
  Future<List<InventorySyncConflict>> listConflicts({
    String status = 'OPEN',
  }) async {
    final result = await _api.call('list_inventory_conflicts', {
      'status': status,
      'limit': 200,
    });
    return [
      for (final row in (result['conflicts'] as List? ?? const []))
        InventorySyncConflict.fromMap(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<void> resolveConflict({
    required String conflictId,
    required int countedOnHandMilliunits,
    required String note,
  }) async {
    await _api.call('resolve_inventory_conflict', {
      'conflict_id': conflictId,
      'counted_on_hand_milliunits': countedOnHandMilliunits,
      'note': note,
    });
  }

  @override
  Future<void> deleteStore(String id) async {
    await _api.call('delete_store', {'id': id});
  }

  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async {
    final all = <InventoryItem>[];
    String? cursor;
    do {
      final page = await getInventoryPage(
        storeId: storeId,
        limit: 200,
        cursor: cursor,
      );
      all.addAll(page.$1.where((item) => item.product.isActive));
      cursor = page.$2;
    } while (cursor != null);
    return all;
  }

  List<InventoryItem> _parseInventoryItems(dynamic raw) {
    final rows = raw is List ? raw : const [];
    return [
      for (final item in rows)
        InventoryItem(
          product: Product.fromMap(
            Map<String, dynamic>.from((item as Map)['product'] as Map),
          ),
          stocks: [
            for (final stock in ((item)['stocks'] as List? ?? const []))
              StoreStock(
                storeId: (stock as Map)['store_id'] as String,
                storeName: (stock)['store_name'] as String? ?? '',
                onHandMilliunits:
                    ((stock)['on_hand_milliunits'] as num?)?.toInt() ?? 0,
                reorderMilliunits:
                    ((stock)['reorder_milliunits'] as num?)?.toInt() ?? 0,
              ),
            // The order of the native app: capitals do not count.
          ]..sort((a, b) =>
              a.storeName.toLowerCase().compareTo(b.storeName.toLowerCase())),
        ),
    ];
  }

  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async {
    final res = await _api.call('list_inventory', {
      'store_id': ?storeId,
      'limit': limit,
      'cursor': ?cursor,
    });
    return (
      _parseInventoryItems(res['items']),
      res['next_cursor'] as String?,
    );
  }

  @override
  Future<void> createProductWithStock({
    required Product product,
    required String storeId,
    required int onHandMilliunits,
    required int reorderMilliunits,
  }) async {
    final productMap = product.toMap();
    if (product.imageData != null) {
      productMap['image_data'] = product.imageData;
    }
    await _api.call('create_inventory_product', {
      'product': productMap,
      'store_id': storeId,
      'on_hand_milliunits': onHandMilliunits,
      'reorder_milliunits': reorderMilliunits,
    });
  }

  @override
  Future<void> createProductWithStockMulti({
    required Product product,
    required List<MultiStoreStock> storeStocks,
  }) async {
    // Call the new atomic server RPC that creates product + all store stocks in one transaction
    final productMap = product.toMap();
    if (product.imageData != null) {
      productMap['image_data'] = product.imageData;
    }
    await _api.call('create_inventory_product_multi', {
      'product': productMap,
      'store_stocks': [
        for (final stock in storeStocks)
          {
            'store_id': stock.storeId,
            'on_hand_milliunits': stock.onHandMilliunits,
            'reorder_milliunits': stock.reorderMilliunits,
          },
      ],
    });
  }

  @override
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async {
    // Call the server RPC that applies the stock operation through the ledger
    final result = await _api.call('apply_stock_through_ledger', {
      'product_id': productId,
      'store_id': storeId,
      'delta_milliunits': deltaMilliunits,
      'reason': reason,
    });

    // Return the updated inventory item (server returns the current state)
    return InventoryItem(
      product: Product.fromMap(
        Map<String, dynamic>.from((result['product'] as Map)),
      ),
      stocks: [
        for (final s in ((result['stocks'] as List? ?? const [])))
          StoreStock(
            storeId: (s as Map)['store_id'] as String,
            storeName: (s)['store_name'] as String? ?? '',
            onHandMilliunits: ((s)['on_hand_milliunits'] as num?)?.toInt() ?? 0,
            reorderMilliunits:
                ((s)['reorder_milliunits'] as num?)?.toInt() ?? 0,
          ),
      ],
    );
  }

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (newOnHandMilliunits < 0) {
      throw ArgumentError('On-hand quantity cannot be negative.');
    }
    final result = await _api.call('reorder_inventory_stock', {
      'product_id': productId,
      'store_id': storeId,
      'new_on_hand_milliunits': newOnHandMilliunits,
      'reason': reason,
    });
    final items = _parseInventoryItems([
      {'product': result['product'], 'stocks': result['stocks']},
    ]);
    if (items.isEmpty) {
      throw CloudApiException('Server returned no updated inventory item.');
    }
    return items.single;
  }
}

/// POS-facing compatibility name for the finalized cloud implementation.
///
/// The cashier UI was published against this constructor name while the
/// backend repository was still being integrated. This subclass keeps that
/// wiring on the real POS-authorized lookup instead of a temporary empty stub.
class CloudPosInventoryRepository extends CloudInventoryRepository {
  CloudPosInventoryRepository(CloudApiClient api) : super(api);
}
