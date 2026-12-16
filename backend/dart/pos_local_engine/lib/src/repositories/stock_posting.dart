import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';

/// Shared stock-posting primitive: the ONLY way local code may change
/// `store_inventory` balances and write `stock_movements` rows.
///
/// Every method takes the caller's [DatabaseExecutor] — normally the
/// [Transaction] of the business write — so the balance update, the
/// immutable movement row, the audit entry and the outbox enqueue commit
/// or roll back together. Callers own the operation header and the
/// outbox payload; this primitive owns the ledger mechanics:
///
///  * deterministic movement ids (`{operationId}:mv:{seq}`) so replays
///    converge instead of duplicating;
///  * the conditional `on_hand + delta >= 0` UPDATE as the oversell guard;
///  * destination `store_inventory` row creation for inbound-only flows
///    (transfers, purchase receipts) that legitimately stock a new pair.
class StockPosting {
  StockPosting([Uuid? uuid]) : _uuid = uuid ?? const Uuid();

  final Uuid _uuid;

  /// Movement kinds that subtract from on-hand. Everything else adds.
  /// Keep in sync with [StockMovementEntry]-side sign logic and the
  /// cloud apply path.
  static const outKinds = {
    'SALE_DEDUCTION',
    'ADJUSTMENT_OUT',
    'TRANSFER_OUT',
    'STOCKTAKE_OUT',
  };

  Future<Map<String, Object?>> stockRow(
    DatabaseExecutor txn,
    String storeId,
    String productId,
  ) async {
    final rows = await txn.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [storeId, productId],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw Exception('Product is not stocked in the selected store.');
    }
    return rows.first;
  }

  Future<Map<String, Object?>?> stockRowOrNull(
    DatabaseExecutor txn,
    String storeId,
    String productId,
  ) async {
    final rows = await txn.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [storeId, productId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Returns the live stock row for [productId] at [storeId], creating a
  /// zero-balance row (inheriting the product's default reorder threshold
  /// when known) when none exists. Used by inbound flows — transfers and
  /// purchase receipts — that legitimately stock a previously unstocked
  /// pair. Throws for products that do not exist.
  Future<Map<String, Object?>> stockRowOrCreate(
    DatabaseExecutor txn,
    String storeId,
    String productId,
  ) async {
    final existing = await stockRowOrNull(txn, storeId, productId);
    if (existing != null) return existing;
    final productRows = await txn.query(
      'products',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    if (productRows.isEmpty) {
      throw Exception('Product not found.');
    }
    final now = DateTime.now().toIso8601String();
    final id = _uuid.v4();
    // Reorder thresholds live on store_inventory rows, not products; a
    // freshly stocked pair starts at zero until configured.
    const reorder = 0;
    await txn.insert('store_inventory', {
      'id': id,
      'store_id': storeId,
      'product_id': productId,
      'on_hand_milliunits': 0,
      'cloud_on_hand_milliunits': 0,
      'reorder_milliunits': reorder,
      'movement_sync_seq': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
    return {
      'id': id,
      'store_id': storeId,
      'product_id': productId,
      'on_hand_milliunits': 0,
      'reorder_milliunits': reorder,
    };
  }

  Future<void> requireLiveStore(
    DatabaseExecutor txn,
    String storeId,
  ) async {
    // INV-02: a deleted (tombstoned) store is not live: stock must never be
    // posted into a store the owner removed.
    final rows = await txn.query(
      'stores',
      columns: ['id'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [storeId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('The selected store no longer exists.');
  }

  /// Applies one signed balance change plus its immutable movement row.
  /// The conditional UPDATE is the oversell/negative guard; the movement
  /// insert is the durable identity (`{operationId}:mv:{seq}`).
  Future<void> applyBalanceDelta(
    DatabaseExecutor txn, {
    required Map<String, Object?> stock,
    required int deltaMilliunits,
    required String kind,
    required int quantityMilliunits,
    required String operationId,
    required int seq,
    required String userId,
    required DateTime occurredAt,
    String? saleId,
    String? saleItemId,

    /// Cost per smallest unit (CostMath cost_mm scale) of stock arriving
    /// through this delta. Passing a value marks the movement as
    /// average-cost-changing: the product's `avg_cost_mm` is recomputed
    /// with [CostMath.newAverage] over the product's total on-hand BEFORE
    /// this delta posts, and the movement is stamped with the inbound
    /// cost. Omitting it stamps the movement with the current average and
    /// leaves the average untouched — the rule for adjustments, transfers,
    /// stocktakes and every outbound kind.
    int? inboundUnitCostMm,
  }) async {
    final stockId = stock['id'] as String;
    final productId = stock['product_id'] as String;
    final now = DateTime.now().toIso8601String();
    final isOut = outKinds.contains(kind) || deltaMilliunits < 0;

    // Cost foundation: every movement carries the per-smallest-unit cost
    // it moved at. The reads happen BEFORE the balance UPDATE so the
    // on-hand sum still describes the pre-movement position.
    final productRows = await txn.query(
      'products',
      columns: ['avg_cost_mm'],
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    final avgBefore = productRows.isEmpty
        ? null
        : (productRows.first['avg_cost_mm'] as num?)?.toInt();
    int? movementCostMm = avgBefore;
    int? newAvgCostMm;
    if (inboundUnitCostMm != null && deltaMilliunits > 0) {
      final onHandRows = await txn.rawQuery(
        'SELECT COALESCE(SUM(on_hand_milliunits), 0) AS total '
        'FROM store_inventory '
        'WHERE product_id = ? AND deleted_at IS NULL',
        [productId],
      );
      final onHandBefore = (onHandRows.first['total'] as num).toInt();
      newAvgCostMm = CostMath.newAverage(
        onHandBefore,
        avgBefore,
        deltaMilliunits,
        inboundUnitCostMm,
      );
      movementCostMm = inboundUnitCostMm;
    }

    final updated = await txn.rawUpdate(
      '''
      UPDATE store_inventory
      SET on_hand_milliunits = on_hand_milliunits + ?, updated_at = ?
      WHERE id = ? AND deleted_at IS NULL
        AND on_hand_milliunits + ? >= 0
      ''',
      [deltaMilliunits, now, stockId, deltaMilliunits],
    );
    if (updated != 1) {
      throw Exception('Insufficient stock for this operation.');
    }
    if (newAvgCostMm != null) {
      await txn.update(
        'products',
        {'avg_cost_mm': newAvgCostMm},
        where: 'id = ?',
        whereArgs: [productId],
      );
    }
    await txn.insert('stock_movements', {
      'id': '$operationId:mv:$seq',
      'sale_id': saleId,
      'sale_item_id': saleItemId,
      'operation_id': operationId,
      'kind': isOut && deltaMilliunits < 0 ? inKindFor(kind) : kind,
      'store_id': stock['store_id'],
      'product_id': stock['product_id'],
      'quantity_milliunits': quantityMilliunits,
      'unit_cost_mm': movementCostMm,
      'occurred_at': occurredAt.toIso8601String(),
      'created_at': now,
      'created_by': userId,
      'cloud_seq': null,
      'status': 'PENDING',
    });
  }

  /// Maps a caller-chosen kind to its ledger spelling when the sign flips
  /// it (e.g. a negative adjustment posts ADJUSTMENT_OUT, never a negative
  /// ADJUSTMENT_IN).
  static String inKindFor(String kind) => switch (kind) {
        'ADJUSTMENT_IN' => 'ADJUSTMENT_OUT',
        'TRANSFER_IN' => 'TRANSFER_OUT',
        'STOCKTAKE_IN' => 'STOCKTAKE_OUT',
        _ => kind,
      };

  /// The sync payload for a posted stock operation: the operation header,
  /// its stocktake lines and its movement rows — the shape
  /// `pos_sync_apply`/`pos_apply_stock_operation` expect.
  Future<Map<String, Object?>> operationPayload(
    DatabaseExecutor txn,
    String operationId,
  ) async {
    final opRows = await txn.query(
      'stock_operations',
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    if (opRows.isEmpty) {
      throw Exception('Stock operation not found.');
    }
    final lines = await txn.query(
      'stocktake_lines',
      where: 'operation_id = ?',
      whereArgs: [operationId],
    );
    final movements = await txn.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [operationId],
      orderBy: 'rowid ASC',
    );
    return {
      'stock_operation': opRows.first,
      'stocktake_lines': lines,
      'stock_movements': movements,
    };
  }

  /// Queues a stock operation with its stocktake lines and movements for
  /// sync, in the shape SqfliteStockOperationsRepository uses.
  Future<void> enqueueOperation(
    DatabaseExecutor txn,
    String operationId,
  ) async {
    Map<String, Object?> payload;
    try {
      payload = await operationPayload(txn, operationId);
    } on Exception {
      return; // no operation row: nothing to enqueue (unchanged behaviour)
    }
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.stockOperation,
      entityId: operationId,
      payload: payload,
    );
  }

  Future<void> audit(
    DatabaseExecutor txn,
    String userId,
    String action,
    String details,
  ) async {
    await txn.insert('audit_logs', {
      'id': _uuid.v4(),
      'user_id': userId,
      'action': action,
      'details': details,
      'created_at': DateTime.now().toIso8601String(),
    });
  }
}
