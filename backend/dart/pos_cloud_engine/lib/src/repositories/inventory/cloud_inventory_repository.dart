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
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {
    await _api.call('set_store_pos_deduction', {'id': id, 'enabled': enabled});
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
    final res = await _api.call('list_inventory', {'store_id': ?storeId});
    return [
      for (final item in (res['items'] as List? ?? const []))
        InventoryItem(
          product: Product.fromMap(
            Map<String, dynamic>.from((item as Map)['product'] as Map),
          ),
          stocks: [
            for (final s in ((item)['stocks'] as List? ?? const []))
              StoreStock(
                storeId: (s as Map)['store_id'] as String,
                storeName: (s)['store_name'] as String? ?? '',
                onHandMilliunits:
                    ((s)['on_hand_milliunits'] as num?)?.toInt() ?? 0,
                reorderMilliunits:
                    ((s)['reorder_milliunits'] as num?)?.toInt() ?? 0,
              ),
          ],
        ),
    ];
  }

  /// Fetches a page of inventory with cursor-based pagination.
  /// Returns a tuple of (items, nextCursor).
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
    final items = [
      for (final item in (res['items'] as List? ?? const []))
        InventoryItem(
          product: Product.fromMap(
            Map<String, dynamic>.from((item as Map)['product'] as Map),
          ),
          stocks: [
            for (final s in ((item)['stocks'] as List? ?? const []))
              StoreStock(
                storeId: (s as Map)['store_id'] as String,
                storeName: (s)['store_name'] as String? ?? '',
                onHandMilliunits:
                    ((s)['on_hand_milliunits'] as num?)?.toInt() ?? 0,
                reorderMilliunits:
                    ((s)['reorder_milliunits'] as num?)?.toInt() ?? 0,
              ),
          ],
        ),
    ];
    final nextCursor = res['next_cursor'] as String?;
    return (items, nextCursor);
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
      'user_id': userId,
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
    // First read the current on-hand to compute the delta
    final current = await getInventory();
    final currentStock = current
        .firstWhere(
          (item) => item.stocks.any((s) => s.storeId == storeId),
          orElse: () => throw Exception('Store inventory row not found.'),
        )
        .stocks
        .firstWhere((s) => s.storeId == storeId);

    final currentOnHand = currentStock.onHandMilliunits;
    final delta = newOnHandMilliunits - currentOnHand;

    // Reuse setOnHandThroughLedger logic with the computed delta
    return await setOnHandThroughLedger(
      productId: productId,
      storeId: storeId,
      deltaMilliunits: delta,
      reason: reason,
      userId: userId,
    );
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
