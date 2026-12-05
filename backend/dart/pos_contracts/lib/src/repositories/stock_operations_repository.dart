import 'package:pos_core/inventory.dart';

/// Non-sale inventory operations: adjustments, transfers, stocktakes, and
/// the movement ledger behind them.
///
/// Every posting method is offline-first and atomic: the operation row, its
/// stocktake lines, the immutable movement rows and the `store_inventory`
/// balance updates commit in ONE local transaction together with the sync
/// outbox entry. A failure anywhere rolls the whole operation back — a
/// receipt/adjustment can never be marked posted while stock did not move.
abstract class StockOperationsRepository {
  /// Posts a signed correction at [storeId]. [deltaMilliunits] > 0 adds
  /// stock, < 0 removes it; the resulting balance may never go negative.
  /// Returns the posted operation (with its movement).
  Future<StockOperation> postAdjustment({
    required String storeId,
    required String productId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  });

  /// Moves [quantityMilliunits] of [productId] from [fromStoreId] to
  /// [toStoreId] atomically: two movements, two balance updates, one
  /// operation. Fails entirely when the source cannot cover the quantity.
  Future<StockOperation> transfer({
    required String fromStoreId,
    required String toStoreId,
    required String productId,
    required int quantityMilliunits,
    String? reason,
    required String userId,
  });

  /// Opens a DRAFT stocktake for [storeId]. [countedMilliunits] maps
  /// productId → physically counted quantity; every stocked product in the
  /// store should appear. Each line snapshots the system on-hand at count
  /// time so [confirmStocktake] can detect intervening movements.
  Future<StockOperation> startStocktake({
    required String storeId,
    required Map<String, int> countedMilliunits,
    String? notes,
    required String userId,
  });

  /// Confirms a DRAFT stocktake: re-reads every line's live balance and
  /// refuses when it no longer matches the snapshot (a sale or another
  /// operation moved stock after the count — recount instead of silently
  /// overwriting). On success posts STOCKTAKE_IN/OUT movements for every
  /// non-zero delta and marks the operation POSTED.
  Future<StockOperation> confirmStocktake({
    required String operationId,
    required String userId,
  });

  /// Abandons a DRAFT stocktake. Posted operations cannot be cancelled —
  /// corrections go through new operations so the ledger stays append-only.
  Future<void> cancelStocktake({
    required String operationId,
    required String userId,
  });

  /// Movement ledger, newest first. [storeId]/[productId]/[kind] filter;
  /// [from]/[to] bound `occurred_at` (inclusive day range); [offset] pages
  /// backwards through history so a capped page is never mistaken for the
  /// complete ledger. [limit] caps each page (default 200).
  Future<List<StockMovementEntry>> getMovements({
    String? storeId,
    String? productId,
    String? kind,
    DateTime? from,
    DateTime? to,
    int offset = 0,
    int limit = 200,
  });

  /// Stock operations, newest first.
  Future<List<StockOperation>> getOperations({int limit = 100});

  /// Products at or below their reorder threshold, across live stores.
  /// [storeId] narrows to one store when non-null.
  Future<List<InventoryItem>> getLowStock({String? storeId});
}
