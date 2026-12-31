import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

/// Cloud [StockOperationsRepository] for the browser build (owner decision
/// 2026-12-13: the web does what the app does). Native tills post stock
/// operations locally and sync them; the browser calls pos-api, which builds
/// the same aggregate and posts it through `pos_apply_stock_operation` in
/// one server transaction (`stock_adjust`, `stock_transfer`,
/// `stocktake_start`, `stocktake_confirm`, `stocktake_cancel`). The acting
/// user comes from the signed session, so the `userId` arguments are not
/// sent.
class CloudStockOperationsRepository implements StockOperationsRepository {
  CloudStockOperationsRepository(this._api);

  final CloudApiClient _api;

  @override
  Future<StockOperation> postAdjustment({
    required String storeId,
    required String productId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (deltaMilliunits == 0) {
      throw Exception('Adjustment quantity cannot be zero.');
    }
    final res = await _api.call('stock_adjust', stockAdjustBody(
      storeId: storeId,
      productId: productId,
      deltaMilliunits: deltaMilliunits,
      reason: reason,
    ));
    return _operation(res['operation']);
  }

  @override
  Future<StockOperation> transfer({
    required String fromStoreId,
    required String toStoreId,
    required String productId,
    required int quantityMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (quantityMilliunits <= 0) {
      throw Exception('Transfer quantity must be positive.');
    }
    if (fromStoreId == toStoreId) {
      throw Exception('Source and destination stores must differ.');
    }
    final res = await _api.call('stock_transfer', {
      'from_store_id': fromStoreId,
      'to_store_id': toStoreId,
      'product_id': productId,
      'quantity_milliunits': quantityMilliunits,
      'reason': ?reason,
    });
    return _operation(res['operation']);
  }

  @override
  Future<StockOperation> startStocktake({
    required String storeId,
    required Map<String, int> countedMilliunits,
    String? notes,
    required String userId,
  }) async {
    if (countedMilliunits.isEmpty) {
      throw Exception('A stocktake needs at least one counted product.');
    }
    if (countedMilliunits.values.any((qty) => qty < 0)) {
      throw Exception('Counted quantities cannot be negative.');
    }
    final res = await _api.call('stocktake_start', {
      'store_id': storeId,
      'counted_milliunits': countedMilliunits,
      'notes': ?notes,
    });
    return _operation(res['operation']);
  }

  @override
  Future<StockOperation> confirmStocktake({
    required String operationId,
    required String userId,
  }) async {
    final res = await _api.call('stocktake_confirm', {
      'operation_id': operationId,
    });
    return _operation(res['operation']);
  }

  @override
  Future<void> cancelStocktake({
    required String operationId,
    required String userId,
  }) async {
    await _api.call('stocktake_cancel', {'operation_id': operationId});
  }

  @override
  Future<List<StockMovementEntry>> getMovements({
    String? storeId,
    String? productId,
    String? kind,
    DateTime? from,
    DateTime? to,
    int offset = 0,
    int limit = 200,
  }) async {
    // Same inclusive day range as the native read: `to` covers its whole day.
    final end = to == null ? null : DateTime(to.year, to.month, to.day + 1);
    final res = await _api.call('list_stock_movements', {
      'store_id': ?storeId,
      'product_id': ?productId,
      'kind': ?kind,
      if (from != null) 'from': from.toUtc().toIso8601String(),
      if (end != null) 'to': end.toUtc().toIso8601String(),
      'offset': offset < 0 ? 0 : offset,
      'limit': limit,
    });
    return [
      for (final row in (res['movements'] as List? ?? const []))
        StockMovementEntry.fromMap(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<List<StockOperation>> getOperations({int limit = 100}) async {
    final res = await _api.call('list_stock_operations', {'limit': limit});
    return [
      for (final op in (res['operations'] as List? ?? const []))
        _operation(op),
    ];
  }

  @override
  Future<List<InventoryItem>> getLowStock({String? storeId}) async {
    final res = await _api.call('list_low_stock', {'store_id': ?storeId});
    return [
      for (final item in (res['items'] as List? ?? const []))
        InventoryItem(
          product: Product.fromMap(
            Map<String, dynamic>.from((item as Map)['product'] as Map),
          ),
          stocks: [
            for (final stock in (item['stocks'] as List? ?? const []))
              StoreStock(
                storeId: (stock as Map)['store_id'] as String,
                storeName: stock['store_name'] as String? ?? '',
                onHandMilliunits:
                    (stock['on_hand_milliunits'] as num?)?.toInt() ?? 0,
                reorderMilliunits:
                    (stock['reorder_milliunits'] as num?)?.toInt() ?? 0,
              ),
          ],
        ),
    ];
  }

  /// Parses the `{stock_operation, stocktake_lines, stock_movements}`
  /// aggregate pos-api returns (the same shape the sync outbox carries).
  static StockOperation _operation(Object? raw) {
    if (raw is! Map) {
      throw Exception('The server did not return the stock operation.');
    }
    final op = Map<String, dynamic>.from(raw['stock_operation'] as Map);
    return StockOperation(
      id: op['id'] as String,
      kind: StockOperationKind.values.byName(
        (op['kind'] as String).toLowerCase(),
      ),
      status: StockOperationStatus.values.byName(
        (op['status'] as String).toLowerCase(),
      ),
      storeId: op['store_id'] as String,
      toStoreId: op['to_store_id'] as String?,
      notes: op['notes'] as String?,
      createdBy: op['created_by'] as String? ?? '',
      createdAt: DateTime.parse(op['created_at'] as String),
      postedAt: op['posted_at'] == null
          ? null
          : DateTime.parse(op['posted_at'] as String),
      lines: [
        for (final line in (raw['stocktake_lines'] as List? ?? const []))
          StockOperationLine(
            productId: (line as Map)['product_id'] as String,
            countedMilliunits: (line['counted_milliunits'] as num).toInt(),
            systemMilliunits: (line['system_milliunits'] as num).toInt(),
          ),
      ],
      movements: [
        for (final m in (raw['stock_movements'] as List? ?? const []))
          StockMovementEntry.fromMap(Map<String, dynamic>.from(m as Map)),
      ],
    );
  }
}
