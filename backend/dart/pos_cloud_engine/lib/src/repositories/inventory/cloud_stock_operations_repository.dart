import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

/// Cloud [StockOperationsRepository]. Stock operations are offline-first:
/// the native engine posts them locally and the sync gateway applies the
/// staged aggregate through `pos_apply_stock_operation`. There is no
/// direct pos-api action for them, so every method reports unsupported
/// rather than pretending a cloud write succeeded.
class CloudStockOperationsRepository implements StockOperationsRepository {
  CloudStockOperationsRepository(CloudApiClient api);

  Never _unsupported() => throw UnsupportedError(
    'Stock operations sync through the offline outbox; '
    'direct cloud access is not supported.',
  );

  @override
  Future<StockOperation> postAdjustment({
    required String storeId,
    required String productId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) => _unsupported();

  @override
  Future<StockOperation> transfer({
    required String fromStoreId,
    required String toStoreId,
    required String productId,
    required int quantityMilliunits,
    String? reason,
    required String userId,
  }) => _unsupported();

  @override
  Future<StockOperation> startStocktake({
    required String storeId,
    required Map<String, int> countedMilliunits,
    String? notes,
    required String userId,
  }) => _unsupported();

  @override
  Future<StockOperation> confirmStocktake({
    required String operationId,
    required String userId,
  }) => _unsupported();

  @override
  Future<void> cancelStocktake({
    required String operationId,
    required String userId,
  }) => _unsupported();

  @override
  Future<List<StockMovementEntry>> getMovements({
    String? storeId,
    String? productId,
    String? kind,
    DateTime? from,
    DateTime? to,
    int offset = 0,
    int limit = 200,
  }) => _unsupported();

  @override
  Future<List<StockOperation>> getOperations({int limit = 100}) =>
      _unsupported();

  @override
  Future<List<InventoryItem>> getLowStock({String? storeId}) => _unsupported();
}
