import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';

/// SQLite implementation of [StockOperationsRepository].
///
/// Invariants enforced here (and mirrored by triggers/CHECKs):
///  * every posting runs inside ONE transaction that also writes the
///    `stock_operations`/`stocktake_lines` rows, the immutable
///    `stock_movements` rows, the `store_inventory` balance updates, the
///    audit entry and the sync outbox row — any failure rolls everything
///    back, so an operation can never be marked posted without its stock
///    having moved;
///  * movement ids are deterministic per operation line
///    (`{operationId}:mv:{seq}`), so a retried local write or a cloud
///    replay converges on the same rows instead of duplicating them;
///  * balances may never go negative (repository check + DB trigger);
///  * posted operations are immutable — corrections are new operations.
class SqfliteStockOperationsRepository implements StockOperationsRepository {
  final Database _db;

  SqfliteStockOperationsRepository(this._db);

  static const _uuid = Uuid();

  /// Movement kinds that subtract from on-hand. Everything else adds.
  /// Keep in sync with [StockMovementEntry.signedDeltaMilliunits] and the
  /// cloud-side apply.
  static const _outKinds = {
    'SALE_DEDUCTION',
    'ADJUSTMENT_OUT',
    'TRANSFER_OUT',
    'STOCKTAKE_OUT',
  };

  // ------------------------------------------------------------------
  // Posting operations
  // ------------------------------------------------------------------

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
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final stock = await _stockRow(txn, storeId, productId);
      final opId = _uuid.v4();
      final now = DateTime.now();
      final kind = deltaMilliunits > 0
          ? 'ADJUSTMENT_IN'
          : 'ADJUSTMENT_OUT';
      final qty = deltaMilliunits.abs();

      await _insertOperation(txn, {
        'id': opId,
        'kind': 'ADJUSTMENT',
        'status': 'POSTED',
        'store_id': storeId,
        'to_store_id': null,
        'notes': reason,
        'created_by': userId,
        'created_at': now.toIso8601String(),
        'posted_at': now.toIso8601String(),
      });
      await _applyBalanceDelta(
        txn,
        stock: stock,
        deltaMilliunits: deltaMilliunits,
        kind: kind,
        quantityMilliunits: qty,
        operationId: opId,
        seq: 0,
        userId: userId,
        occurredAt: now,
      );
      await _audit(txn, userId, 'STOCK_ADJUSTMENT',
          '$productId @ $storeId delta=$deltaMilliunits');
      await _enqueue(txn, opId);
      return _loadOperation(txn, opId);
    });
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
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      await _requireLiveStore(txn, fromStoreId);
      await _requireLiveStore(txn, toStoreId);
      final source = await _stockRow(txn, fromStoreId, productId);
      // Destination row may not exist yet — create it with the source's
      // reorder threshold so the pair invariant stays intact.
      var dest = await _stockRowOrNull(txn, toStoreId, productId);
      final now = DateTime.now();
      final opId = _uuid.v4();

      await _insertOperation(txn, {
        'id': opId,
        'kind': 'TRANSFER',
        'status': 'POSTED',
        'store_id': fromStoreId,
        'to_store_id': toStoreId,
        'notes': reason,
        'created_by': userId,
        'created_at': now.toIso8601String(),
        'posted_at': now.toIso8601String(),
      });
      await _applyBalanceDelta(
        txn,
        stock: source,
        deltaMilliunits: -quantityMilliunits,
        kind: 'TRANSFER_OUT',
        quantityMilliunits: quantityMilliunits,
        operationId: opId,
        seq: 0,
        userId: userId,
        occurredAt: now,
      );
      if (dest == null) {
        dest = await _insertStockRow(txn, toStoreId, productId,
            reorderMilliunits: source['reorder_milliunits'] as int);
      }
      await _applyBalanceDelta(
        txn,
        stock: dest,
        deltaMilliunits: quantityMilliunits,
        kind: 'TRANSFER_IN',
        quantityMilliunits: quantityMilliunits,
        operationId: opId,
        seq: 1,
        userId: userId,
        occurredAt: now,
      );
      await _audit(txn, userId, 'STOCK_TRANSFER',
          '$productId $fromStoreId->$toStoreId qty=$quantityMilliunits');
      await _enqueue(txn, opId);
      return _loadOperation(txn, opId);
    });
  }

  // ------------------------------------------------------------------
  // Stocktakes
  // ------------------------------------------------------------------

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
    for (final qty in countedMilliunits.values) {
      if (qty < 0) {
        throw Exception('Counted quantities cannot be negative.');
      }
    }
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      await _requireLiveStore(txn, storeId);
      final opId = _uuid.v4();
      final now = DateTime.now();
      await _insertOperation(txn, {
        'id': opId,
        'kind': 'STOCKTAKE',
        'status': 'DRAFT',
        'store_id': storeId,
        'to_store_id': null,
        'notes': notes,
        'created_by': userId,
        'created_at': now.toIso8601String(),
        'posted_at': null,
      });
      for (final entry in countedMilliunits.entries) {
        final stock = await _stockRow(txn, storeId, entry.key);
        await txn.insert('stocktake_lines', {
          'operation_id': opId,
          'product_id': entry.key,
          'counted_milliunits': entry.value,
          'system_milliunits': stock['on_hand_milliunits'],
        });
      }
      await _enqueue(txn, opId);
      return _loadOperation(txn, opId);
    });
  }

  @override
  Future<StockOperation> confirmStocktake({
    required String operationId,
    required String userId,
  }) async {
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final op = await _loadOperationOrThrow(txn, operationId);
      if (op.kind != StockOperationKind.stocktake) {
        throw Exception('Only a stocktake can be confirmed this way.');
      }
      if (op.status == StockOperationStatus.posted) {
        // Idempotent retry: already applied, return as-is.
        return op;
      }
      if (op.status != StockOperationStatus.draft) {
        throw Exception('This stocktake is $op.status and cannot be confirmed.');
      }
      // Stale-count guard: every line's live balance must still equal the
      // snapshot taken at count time. A sale or another operation in between
      // means the count no longer describes reality — recount, don't post.
      final stale = <String>[];
      for (final line in op.lines) {
        final stock = await _stockRowOrNull(txn, op.storeId, line.productId);
        final live = (stock?['on_hand_milliunits'] as int?) ?? 0;
        if (live != line.systemMilliunits) stale.add(line.productId);
      }
      if (stale.isNotEmpty) {
        throw Exception(
          'Stock changed after the count for: ${stale.join(', ')}. '
          'Recount before confirming.',
        );
      }
      final now = DateTime.now();
      var seq = 0;
      for (final line in op.lines) {
        final delta = line.deltaMilliunits;
        if (delta == 0) continue;
        final stock = await _stockRow(txn, op.storeId, line.productId);
        await _applyBalanceDelta(
          txn,
          stock: stock,
          deltaMilliunits: delta,
          kind: delta > 0 ? 'STOCKTAKE_IN' : 'STOCKTAKE_OUT',
          quantityMilliunits: delta.abs(),
          operationId: operationId,
          seq: seq++,
          userId: userId,
          occurredAt: now,
        );
      }
      await txn.update(
        'stock_operations',
        {'status': 'POSTED', 'posted_at': now.toIso8601String()},
        where: 'id = ?',
        whereArgs: [operationId],
      );
      await _audit(txn, userId, 'STOCKTAKE_CONFIRMED',
          'stocktake $operationId @ ${op.storeId}');
      await _enqueue(txn, operationId);
      return _loadOperation(txn, operationId);
    });
  }

  @override
  Future<void> cancelStocktake({
    required String operationId,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final op = await _loadOperationOrThrow(txn, operationId);
      if (op.kind != StockOperationKind.stocktake) {
        throw Exception('Only a stocktake can be cancelled this way.');
      }
      if (op.status != StockOperationStatus.draft) {
        throw Exception('Only a draft stocktake can be cancelled.');
      }
      await txn.update(
        'stock_operations',
        {'status': 'CANCELLED'},
        where: 'id = ?',
        whereArgs: [operationId],
      );
      await _audit(txn, userId, 'STOCKTAKE_CANCELLED', 'stocktake $operationId');
      await _enqueue(txn, operationId);
    });
  }

  // ------------------------------------------------------------------
  // Reads
  // ------------------------------------------------------------------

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
    final where = <String>[];
    final args = <Object?>[];
    if (storeId != null) {
      where.add('store_id = ?');
      args.add(storeId);
    }
    if (productId != null) {
      where.add('product_id = ?');
      args.add(productId);
    }
    if (kind != null) {
      where.add('kind = ?');
      args.add(kind);
    }
    if (from != null) {
      where.add('occurred_at >= ?');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      where.add('occurred_at <= ?');
      args.add(
        DateTime(to.year, to.month, to.day, 23, 59, 59)
            .toIso8601String(),
      );
    }
    final rows = await _db.query(
      'stock_movements',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'occurred_at DESC, rowid DESC',
      limit: limit,
      offset: offset < 0 ? 0 : offset,
    );
    return rows.map(StockMovementEntry.fromMap).toList();
  }

  @override
  Future<List<StockOperation>> getOperations({int limit = 100}) async {
    final rows = await _db.query(
      'stock_operations',
      orderBy: 'created_at DESC, rowid DESC',
      limit: limit,
    );
    return [
      for (final row in rows) await _loadOperation(_db, row['id'] as String),
    ];
  }

  @override
  Future<List<InventoryItem>> getLowStock({String? storeId}) async {
    // Reuse the inventory read path's shape: one InventoryItem per product,
    // stocks filtered to the requested store (or all stores).
    final rows = await _db.rawQuery('''
      SELECT si.store_id, si.product_id, si.on_hand_milliunits,
             si.reorder_milliunits, s.name AS store_name
      FROM store_inventory si
      JOIN stores s ON s.id = si.store_id
      WHERE si.deleted_at IS NULL
        AND s.deleted_at IS NULL
        AND si.on_hand_milliunits <= si.reorder_milliunits
        ${storeId == null ? '' : 'AND si.store_id = ?'}
      ORDER BY si.on_hand_milliunits - si.reorder_milliunits ASC
    ''', [if (storeId != null) storeId]);
    if (rows.isEmpty) return const [];
    final productIds = rows.map((r) => r['product_id'] as String).toSet();
    final placeholders = List.filled(productIds.length, '?').join(',');
    final productRows = await _db.query(
      'products',
      where: 'id IN ($placeholders)',
      whereArgs: productIds.toList(),
    );
    final products = {
      for (final row in productRows)
        row['id'] as String: Product.fromMap(row),
    };
    final byProduct = <String, List<StoreStock>>{};
    for (final row in rows) {
      final productId = row['product_id'] as String;
      final product = products[productId];
      if (product == null) continue;
      byProduct.putIfAbsent(productId, () => []).add(
            StoreStock(
              storeId: row['store_id'] as String,
              storeName: row['store_name'] as String,
              onHandMilliunits: (row['on_hand_milliunits'] as num).toInt(),
              reorderMilliunits: (row['reorder_milliunits'] as num).toInt(),
            ),
          );
    }
    return [
      for (final entry in byProduct.entries)
        InventoryItem(product: products[entry.key]!, stocks: entry.value),
    ];
  }

  // ------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------

  Future<Map<String, Object?>> _stockRow(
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

  Future<Map<String, Object?>?> _stockRowOrNull(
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

  Future<void> _requireLiveStore(DatabaseExecutor txn, String storeId) async {
    final rows = await txn.query(
      'stores',
      columns: ['id'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [storeId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('The selected store no longer exists.');
  }

  Future<Map<String, Object?>> _insertStockRow(
    DatabaseExecutor txn,
    String storeId,
    String productId, {
    required int reorderMilliunits,
  }) async {
    final now = DateTime.now().toIso8601String();
    final id = _uuid.v4();
    await txn.insert('store_inventory', {
      'id': id,
      'store_id': storeId,
      'product_id': productId,
      'on_hand_milliunits': 0,
      'cloud_on_hand_milliunits': 0,
      'reorder_milliunits': reorderMilliunits,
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
      'reorder_milliunits': reorderMilliunits,
    };
  }

  /// Applies one signed balance change plus its immutable movement row.
  /// The conditional UPDATE is the oversell/negative guard; the movement
  /// insert is the durable identity (`{opId}:mv:{seq}`).
  Future<void> _applyBalanceDelta(
    Transaction txn, {
    required Map<String, Object?> stock,
    required int deltaMilliunits,
    required String kind,
    required int quantityMilliunits,
    required String operationId,
    required int seq,
    required String userId,
    required DateTime occurredAt,
  }) async {
    final stockId = stock['id'] as String;
    final now = DateTime.now().toIso8601String();
    final isOut = _outKinds.contains(kind) || deltaMilliunits < 0;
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
    await txn.insert('stock_movements', {
      'id': '$operationId:mv:$seq',
      'sale_id': null,
      'sale_item_id': null,
      'operation_id': operationId,
      'kind': isOut && deltaMilliunits < 0
          ? _inKindFor(kind)
          : kind,
      'store_id': stock['store_id'],
      'product_id': stock['product_id'],
      'quantity_milliunits': quantityMilliunits,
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
  static String _inKindFor(String kind) => switch (kind) {
    'ADJUSTMENT_IN' => 'ADJUSTMENT_OUT',
    'TRANSFER_IN' => 'TRANSFER_OUT',
    'STOCKTAKE_IN' => 'STOCKTAKE_OUT',
    _ => kind,
  };

  Future<void> _insertOperation(
    Transaction txn,
    Map<String, Object?> row,
  ) async {
    await txn.insert('stock_operations', row);
  }

  Future<void> _audit(
    Transaction txn,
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

  /// Queues the whole aggregate — operation row, stocktake lines and the
  /// movement rows it produced — in the caller's transaction.
  Future<void> _enqueue(DatabaseExecutor txn, String operationId) async {
    final opRows = await txn.query(
      'stock_operations',
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    if (opRows.isEmpty) return;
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
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.stockOperation,
      entityId: operationId,
      payload: {
        'stock_operation': opRows.first,
        'stocktake_lines': lines,
        'stock_movements': movements,
      },
    );
  }

  Future<StockOperation> _loadOperationOrThrow(
    DatabaseExecutor txn,
    String operationId,
  ) async {
    final rows = await txn.query(
      'stock_operations',
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Stock operation not found.');
    return _hydrate(txn, rows.first);
  }

  Future<StockOperation> _loadOperation(
    DatabaseExecutor executor,
    String operationId,
  ) async {
    final rows = await executor.query(
      'stock_operations',
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Stock operation not found.');
    return _hydrate(executor, rows.first);
  }

  Future<StockOperation> _hydrate(
    DatabaseExecutor executor,
    Map<String, Object?> row,
  ) async {
    final opId = row['id'] as String;
    final lineRows = await executor.query(
      'stocktake_lines',
      where: 'operation_id = ?',
      whereArgs: [opId],
    );
    final movementRows = await executor.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [opId],
      orderBy: 'rowid ASC',
    );
    return StockOperation(
      id: opId,
      kind: StockOperationKind.values.byName(
        (row['kind'] as String).toLowerCase(),
      ),
      status: StockOperationStatus.values.byName(
        (row['status'] as String).toLowerCase(),
      ),
      storeId: row['store_id'] as String,
      toStoreId: row['to_store_id'] as String?,
      notes: row['notes'] as String?,
      createdBy: row['created_by'] as String,
      createdAt: DateTime.parse(row['created_at'] as String),
      postedAt: row['posted_at'] == null
          ? null
          : DateTime.parse(row['posted_at'] as String),
      lines: [
        for (final l in lineRows)
          StockOperationLine(
            productId: l['product_id'] as String,
            countedMilliunits: (l['counted_milliunits'] as num).toInt(),
            systemMilliunits: (l['system_milliunits'] as num).toInt(),
          ),
      ],
      movements: movementRows.map(StockMovementEntry.fromMap).toList(),
    );
  }
}
