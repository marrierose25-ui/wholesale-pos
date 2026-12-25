import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';
import 'sql_time.dart';
import 'stock_posting.dart';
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
  final StockPosting _posting = StockPosting(_uuid);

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

  /// Sets an exact stock target inside the transaction so concurrent stock
  /// operations cannot make a previously computed delta stale.
  Future<void> setOnHandTo({
    required String storeId,
    required String productId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (newOnHandMilliunits < 0) {
      throw Exception('On-hand quantity cannot be negative.');
    }
    await _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final stock = await _stockRow(txn, storeId, productId);
      final current = (stock['on_hand_milliunits'] as num).toInt();
      final delta = newOnHandMilliunits - current;
      if (delta == 0) return;
      final now = DateTime.now();
      final operationId = _uuid.v4();
      await _insertOperation(txn, {
        'id': operationId,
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
        deltaMilliunits: delta,
        kind: delta > 0 ? 'ADJUSTMENT_IN' : 'ADJUSTMENT_OUT',
        quantityMilliunits: delta.abs(),
        operationId: operationId,
        seq: 0,
        userId: userId,
        occurredAt: now,
      );
      await _audit(txn, userId, 'STOCK_ADJUSTMENT',
          '$productId @ $storeId set-on-hand=$newOnHandMilliunits');
      await _enqueue(txn, operationId);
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
      where.add('${localTimeSql('occurred_at')} >= ?');
      args.add(localTimeFrom(from));
    }
    if (to != null) {
      where.add('${localTimeSql('occurred_at')} <= ?');
      args.add(
        DateTime(to.year, to.month, to.day, 23, 59, 59)
            .toIso8601String(),
      );
    }
    final rows = await _db.query(
      'stock_movements',
      columns: [
        '*',
        '(SELECT username FROM users WHERE id = stock_movements.created_by) '
            'AS created_by_name',
      ],
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: '${localTimeSql('occurred_at')} DESC, rowid DESC',
      limit: limit,
      offset: offset < 0 ? 0 : offset,
    );
    final operationIds = {
      for (final row in rows)
        if (row['operation_id'] != null) row['operation_id'] as String,
    };
    final kinds = <String, String>{};
    if (operationIds.isNotEmpty) {
      final marks = List.filled(operationIds.length, '?').join(',');
      for (final op in await _db.rawQuery(
        'SELECT id, source_kind FROM stock_operations WHERE id IN ($marks)',
        operationIds.toList(),
      )) {
        if (op['source_kind'] != null) kinds[op['id'] as String] = op['source_kind'] as String;
      }
    }
    final entries = rows.map(StockMovementEntry.fromMap).map(
      (e) => e.copyWith(sourceKind: kinds[e.operationId]),
    ).toList();
    return _hydrateFakturContext(await _hydrateSaleContext(entries));
  }

  /// The same read-time context for a faktur: its customer, and the item's
  /// price when the faktur has one price for it.
  Future<List<StockMovementEntry>> _hydrateFakturContext(
    List<StockMovementEntry> entries,
  ) async {
    final ids = {
      for (final e in entries)
        if (e.sourceKind == 'BULK_ORDER_RESERVE') e.operationId!,
    };
    if (ids.isEmpty) return entries;
    final rows = await _db.rawQuery('''
      SELECT so.id AS operation_id, l.product_id, pc.name,
             MIN(l.unit_price_minor_units) AS price,
             MIN(l.unit_factor_milliunits) AS factor,
             MAX(l.unit_price_minor_units) AS max_price,
             MAX(l.unit_factor_milliunits) AS max_factor
      FROM stock_operations so
      JOIN bulk_orders o ON o.id = so.source_id
      LEFT JOIN pos_customers pc ON pc.id = o.customer_id
      LEFT JOIN bulk_order_lines l
        ON l.order_id = o.id AND l.deleted_at IS NULL
      WHERE so.id IN (${List.filled(ids.length, '?').join(',')})
      GROUP BY so.id, l.product_id
    ''', ids.toList());
    final names = {for (final r in rows) r['operation_id']: r['name']};
    final prices = {
      for (final r in rows)
        if (r['price'] != null &&
            r['price'] == r['max_price'] &&
            r['factor'] == r['max_factor'])
          (r['operation_id'], r['product_id']): (
            price: (r['price'] as num).toInt(),
            factor: (r['factor'] as num).toInt(),
          ),
    };
    return [
      for (final e in entries)
        if (names.containsKey(e.operationId))
          e.copyWith(
            partnerName: names[e.operationId] as String?,
            unitPriceMinorUnits: prices[(e.operationId, e.productId)]?.price,
            lineTotalMinorUnits: switch (prices[(e.operationId, e.productId)]) {
              final p? =>
                (p.price * e.quantityMilliunits + p.factor ~/ 2) ~/ p.factor,
              _ => null,
            },
          )
        else
          e,
    ];
  }

  /// Attaches read-time sale context (counterparty name, billed quantity and
  /// line pricing) to movements that reference a sale. The ledger stays
  /// append-only — this only decorates the read model, never the rows.
  /// `pos_customers` exists from schema v36, so it is joined only when the
  /// table is present (older test/minimal schemas may lack it).
  Future<List<StockMovementEntry>> _hydrateSaleContext(
    List<StockMovementEntry> entries,
  ) async {
    final saleLinked = entries.where((e) => e.saleId != null).toList();
    if (saleLinked.isEmpty) return entries;

    final hasCustomers = (await _db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'pos_customers'",
    )).isNotEmpty;
    final customerJoin = hasCustomers
        ? 'LEFT JOIN pos_customers pc ON pc.id = s.customer_id'
        : '';
    final partnerExpr = hasCustomers
        ? "COALESCE(pc.name, s.customer_name)"
        : 's.customer_name';

    final byId =
        <String, ({String? partner, String? qtyText, int? price, int? total})>{};
    const chunkSize = 400;
    for (var start = 0; start < saleLinked.length; start += chunkSize) {
      final end = start + chunkSize > saleLinked.length
          ? saleLinked.length
          : start + chunkSize;
      final chunk = saleLinked.sublist(start, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      final contextRows = await _db.rawQuery('''
        SELECT sm.id AS movement_id,
               $partnerExpr AS partner_name,
               si.quantity_text AS quantity_text,
               si.unit_price_snapshot_minor_units AS unit_price_minor_units,
               si.line_total_minor_units AS line_total_minor_units
        FROM stock_movements sm
        JOIN sales s ON s.id = sm.sale_id
        LEFT JOIN sale_items si ON si.id = sm.sale_item_id
        $customerJoin
        WHERE sm.id IN ($placeholders)
      ''', [for (final e in chunk) e.id]);
      for (final row in contextRows) {
        byId[row['movement_id'] as String] = (
          partner: row['partner_name'] as String?,
          qtyText: row['quantity_text'] as String?,
          price: (row['unit_price_minor_units'] as num?)?.toInt(),
          total: (row['line_total_minor_units'] as num?)?.toInt(),
        );
      }
    }

    return [
      for (final e in entries)
        if (byId[e.id] case final ctx?)
          e.copyWith(
            partnerName: ctx.partner,
            quantityText: ctx.qtyText,
            unitPriceMinorUnits: ctx.price,
            lineTotalMinorUnits: ctx.total,
          )
        else
          e,
    ];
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
  ) =>
      _posting.stockRow(txn, storeId, productId);

  Future<Map<String, Object?>?> _stockRowOrNull(
    DatabaseExecutor txn,
    String storeId,
    String productId,
  ) =>
      _posting.stockRowOrNull(txn, storeId, productId);

  Future<void> _requireLiveStore(DatabaseExecutor txn, String storeId) =>
      _posting.requireLiveStore(txn, storeId);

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
  /// Delegates to the shared [StockPosting] primitive so purchase receipts
  /// post through the exact same ledger mechanics.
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
  }) =>
      _posting.applyBalanceDelta(
        txn,
        stock: stock,
        deltaMilliunits: deltaMilliunits,
        kind: kind,
        quantityMilliunits: quantityMilliunits,
        operationId: operationId,
        seq: seq,
        userId: userId,
        occurredAt: occurredAt,
      );

  Future<void> _audit(
    Transaction txn,
    String userId,
    String action,
    String details,
  ) =>
      _posting.audit(txn, userId, action, details);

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

  Future<void> _insertOperation(
    Transaction txn,
    Map<String, Object?> row,
  ) async {
    await txn.insert('stock_operations', row);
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
