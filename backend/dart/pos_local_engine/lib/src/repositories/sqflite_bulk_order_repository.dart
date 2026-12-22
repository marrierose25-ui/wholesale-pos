import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'stock_posting.dart';

/// SQLite [BulkOrderRepository] (F2): large sales paid later.
///
/// Orders and lines are mutable; takes and payments are append-only
/// ledgers guarded by triggers. Stock leaves the store only through a
/// take's stock operation; workers' price is tracked on the order but is
/// never revenue, drawer cash or customer credit.
class SqfliteBulkOrderRepository implements BulkOrderRepository {
  static const _uuid = Uuid();
  final Database _db;
  final StockPosting _posting = StockPosting();

  SqfliteBulkOrderRepository(this._db);

  Future<void> _requireOwner(DatabaseExecutor txn, String userId) async {
    final rows = await txn.query(
      'users',
      columns: ['role', 'is_active'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isEmpty ||
        rows.first['role'] != 'OWNER' ||
        rows.first['is_active'] != 1) {
      throw Exception('Only an active owner can do this.');
    }
  }

  /// The caller's own open shift. Never somebody else's: a cash payment or
  /// refund comes out of the drawer the caller is responsible for.
  Future<Map<String, Object?>> _callerOpenShift(
    DatabaseExecutor txn,
    String userId,
  ) async {
    final rows = await txn.query(
      'shifts',
      where: "cashier_id = ? AND status = 'OPEN'",
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw Exception('Open a shift first: the cash moves through the drawer.');
    }
    return rows.first;
  }

  /// The caller's open shift id when one exists, else null — for BANK
  /// rows that attribute to a drawer when there is one but never require it.
  Future<String?> _openShiftIdOrNull(
    DatabaseExecutor txn,
    String userId,
  ) async {
    final rows = await txn.query(
      'shifts',
      columns: ['id'],
      where: "cashier_id = ? AND status = 'OPEN'",
      whereArgs: [userId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['id'] as String;
  }

  int _int(Object? value) => (value as num?)?.toInt() ?? 0;

  // -------------------------------------------------------------------
  // Loading
  // -------------------------------------------------------------------

  Future<List<BulkOrderLine>> _lines(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.query(
      'bulk_order_lines',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'line_no ASC, rowid ASC',
    );
    return [for (final r in rows) BulkOrderLine.fromMap(r)];
  }

  Future<List<BulkOrderTake>> _takes(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.rawQuery('''
      SELECT t.*, u.username AS created_by_name
      FROM bulk_order_takes t LEFT JOIN users u ON u.id = t.created_by
      WHERE t.order_id = ?
      ORDER BY t.created_at ASC, t.rowid ASC
    ''', [orderId]);
    return [for (final r in rows) BulkOrderTake.fromMap(r)];
  }

  Future<List<BulkOrderPayment>> _payments(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.query(
      'bulk_order_payments',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'created_at ASC, rowid ASC',
    );
    return [for (final r in rows) BulkOrderPayment.fromMap(r)];
  }

  Future<BulkOrder> _hydrate(
    DatabaseExecutor txn,
    Map<String, Object?> row, {
    String? customerName,
  }) async {
    final id = row['id'] as String;
    return BulkOrder(
      id: id,
      orderNo: (row['order_no'] as num?)?.toInt(),
      customerId: row['customer_id'] as String,
      storeId: row['store_id'] as String,
      status: row['status'] as String,
      note: row['note'] as String?,
      createdBy: row['created_by'] as String,
      createdAt: DateTime.parse(row['created_at'] as String),
      updatedAt: DateTime.parse(row['updated_at'] as String),
      checkedAt: row['checked_at'] == null
          ? null
          : DateTime.parse(row['checked_at'] as String),
      checkedBy: row['checked_by'] as String?,
      paidStepAt: row['paid_step_at'] == null
          ? null
          : DateTime.parse(row['paid_step_at'] as String),
      paidStepBy: row['paid_step_by'] as String?,
      releasedAt: row['released_at'] == null
          ? null
          : DateTime.parse(row['released_at'] as String),
      releasedBy: row['released_by'] as String?,
      cancelledAt: row['cancelled_at'] == null
          ? null
          : DateTime.parse(row['cancelled_at'] as String),
      cancelledBy: row['cancelled_by'] as String?,
      customerName: customerName,
      lines: await _lines(txn, id),
      takes: await _takes(txn, id),
      payments: await _payments(txn, id),
    );
  }

  Future<Map<String, Object?>> _orderRow(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.query(
      'bulk_orders',
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Faktur not found.');
    return rows.first;
  }

  // -------------------------------------------------------------------
  // Sync enqueue helpers
  // -------------------------------------------------------------------

  /// The mutable order entity: header row plus every line (including
  /// `deleted_at` tombstones) so the server sees the full desired state.
  Future<void> _enqueueOrder(DatabaseExecutor txn, String orderId) async {
    final row = await _orderRow(txn, orderId);
    final lines = await txn.query(
      'bulk_order_lines',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'line_no ASC, rowid ASC',
    );
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrder,
      entityId: orderId,
      payload: {
        'bulk_order': SyncOutbox.timestampsToUtc(row),
        'lines': [for (final l in lines) SyncOutbox.timestampsToUtc(l)],
      },
    );
  }

  /// Round 5 C4 (M2/M4): post the stock difference between [before] and the
  /// current reserved quantities of [orderId] as one ADJUSTMENT operation,
  /// and enqueue it as a `bulk_order_reserve` outbox row. Caller must invoke
  /// this AFTER `_enqueueOrder` in the same transaction, so a rejected stock
  /// delta rolls back the whole business write.
  Future<void> _applyReserveDelta(
    DatabaseExecutor txn, {
    required String orderId,
    required Map<String, int> before,
    required String userId,
  }) async {
    final orderRow = await _orderRow(txn, orderId);
    final fresh = await _hydrate(txn, orderRow);
    final after = BulkOrderMath.reservedByProduct(fresh);
    final deltas = <String, int>{};
    final productIds = [...{...before.keys, ...after.keys}]..sort();
    for (final productId in productIds) {
      final delta = (after[productId] ?? 0) - (before[productId] ?? 0);
      if (delta != 0) deltas[productId] = delta;
    }
    if (deltas.isEmpty) return;

    final now = DateTime.now();
    final iso = now.toIso8601String();
    final storeId = orderRow['store_id'] as String;
    final opId = _uuid.v4();
    await txn.insert('stock_operations', {
      'id': opId,
      'kind': 'ADJUSTMENT',
      'status': 'POSTED',
      'store_id': storeId,
      'notes': 'FAKTUR_RESERVE',
      'created_by': userId,
      'created_at': iso,
      'posted_at': iso,
      'source_kind': 'BULK_ORDER_RESERVE',
      'source_id': orderId,
    });
    var seq = 0;
    for (final entry in deltas.entries) {
      final productId = entry.key;
      final delta = entry.value;
      final stock = await _posting.stockRowOrNull(txn, storeId, productId);
      final onHand = _int(stock?['on_hand_milliunits']);
      final product = await _productBy(txn, productId);
      if (delta > 0 && onHand < delta) {
        final breakdown = product?.formatStockBreakdown(onHand) ?? '$onHand';
        final storeName = await _storeName(txn, storeId);
        throw Exception(
          'Only $breakdown of '
          '${product?.name ?? productId} in $storeName.',
        );
      }
      final effectiveStock =
          stock ?? await _posting.stockRowOrCreate(txn, storeId, productId);
      int? inboundCostMm;
      if (delta < 0) {
        final lineRows = await txn.query(
          'bulk_order_lines',
          columns: ['unit_cost_mm'],
          where: 'order_id = ? AND product_id = ? AND deleted_at IS NULL',
          whereArgs: [orderId, productId],
          orderBy: 'line_no ASC, rowid ASC',
          limit: 1,
        );
        inboundCostMm = lineRows.isEmpty
            ? null
            : (lineRows.first['unit_cost_mm'] as num?)?.toInt();
        if (inboundCostMm == null) {
          final prodRows = await txn.query(
            'products',
            columns: ['avg_cost_mm'],
            where: 'id = ?',
            whereArgs: [productId],
            limit: 1,
          );
          inboundCostMm = prodRows.isEmpty
              ? null
              : (prodRows.first['avg_cost_mm'] as num?)?.toInt();
        }
      }
      await _posting.applyBalanceDelta(
        txn,
        stock: effectiveStock,
        deltaMilliunits: -delta,
        kind: delta > 0 ? 'ADJUSTMENT_OUT' : 'ADJUSTMENT_IN',
        quantityMilliunits: delta.abs(),
        operationId: opId,
        seq: seq++,
        userId: userId,
        occurredAt: now,
        inboundUnitCostMm: inboundCostMm,
      );
    }
    final payload = await _posting.operationPayload(txn, opId);
    payload['order_id'] = orderId;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrderReserve,
      entityId: opId,
      payload: payload,
    );
  }

  Future<void> _enqueueTake(
    DatabaseExecutor txn,
    String takeId,
  ) async {
    final takeRows = await txn.query(
      'bulk_order_takes',
      where: 'id = ?',
      whereArgs: [takeId],
      limit: 1,
    );
    if (takeRows.isEmpty) return;
    // Round 5 C4 (M3): takes move no stock, so no stock operation rides
    // along. Stock left at create through the bulk_order_reserve entity.
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrderTake,
      entityId: takeId,
      payload: {'bulk_order_take': SyncOutbox.timestampsToUtc(takeRows.first)},
    );
  }

  Future<void> _enqueuePayment(DatabaseExecutor txn, String paymentId) async {
    final rows = await txn.query(
      'bulk_order_payments',
      where: 'id = ?',
      whereArgs: [paymentId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrderPayment,
      entityId: paymentId,
      payload: {'bulk_order_payment': SyncOutbox.timestampsToUtc(rows.first)},
    );
  }

  // -------------------------------------------------------------------
  // Reads
  // -------------------------------------------------------------------

  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async {
    final rows = await _db.rawQuery('''
      SELECT o.*, c.name AS customer_name, c.phone AS customer_phone
      FROM bulk_orders o
      LEFT JOIN pos_customers c ON c.id = o.customer_id
      ORDER BY o.created_at DESC, o.rowid DESC
    ''');
    final term = search?.trim().toLowerCase() ?? '';
    final numeric = int.tryParse(term.replaceAll(RegExp(r'\D'), ''));
    final result = <BulkOrder>[];
    for (final row in rows) {
      if (status != null && status.isNotEmpty && row['status'] != status) {
        continue;
      }
      final order = await _hydrate(
        _db,
        row,
        customerName: row['customer_name'] as String?,
      );
      if (term.isNotEmpty) {
        final name = (row['customer_name'] as String? ?? '').toLowerCase();
        final phone = (row['customer_phone'] as String? ?? '');
        final numberMatch = numeric != null && order.orderNo == numeric;
        final labelMatch = term == order.numberLabel.toLowerCase();
        final idMatch = order.id.toLowerCase().startsWith(term);
        if (!name.contains(term) &&
            !phone.contains(term) &&
            !numberMatch &&
            !labelMatch &&
            !idMatch) {
          continue;
        }
      }
      result.add(order);
    }
    return result;
  }

  @override
  Future<BulkOrder> get(String id) async {
    final row = await _orderRow(_db, id);
    final customer = await _db.query(
      'pos_customers',
      columns: ['name'],
      where: 'id = ?',
      whereArgs: [row['customer_id']],
      limit: 1,
    );
    return _hydrate(
      _db,
      row,
      customerName: customer.isEmpty ? null : customer.first['name'] as String?,
    );
  }

  // -------------------------------------------------------------------
  // Save (create / edit)
  // -------------------------------------------------------------------

  @override
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
  }) async {
    await requireFeature(_db, userId, feature: 'bulk_orders');
    await _db.transaction((txn) async {
      final existing = await txn.query(
        'bulk_orders',
        where: 'id = ?',
        whereArgs: [order.id],
        limit: 1,
      );
      final now = DateTime.now();
      final isNew = existing.isEmpty;

      if (isNew) {
        // CREATE: always an unchecked, unreleased OPEN order.
        final customer = await txn.query(
          'pos_customers',
          columns: ['id'],
          where: 'id = ? AND deleted_at IS NULL',
          whereArgs: [order.customerId],
          limit: 1,
        );
        if (customer.isEmpty) throw Exception('Customer not found.');
        final onList = await txn.query(
          'bulk_customers',
          columns: ['id'],
          where: 'customer_id = ? AND deleted_at IS NULL',
          whereArgs: [order.customerId],
          limit: 1,
        );
        if (onList.isEmpty) {
          throw Exception('This customer is not on the faktur list.');
        }
        await _posting.requireLiveStore(txn, order.storeId);
        if (order.lines.isEmpty) {
          throw Exception('A faktur needs at least one item.');
        }
        final maxNoRows = await txn.rawQuery(
          'SELECT COALESCE(MAX(order_no), 0) + 1 AS next_no FROM bulk_orders',
        );
        final nextOrderNo = (maxNoRows.first['next_no'] as num).toInt();
        final iso = now.toIso8601String();
        await txn.insert('bulk_orders', {
          'id': order.id,
          'order_no': nextOrderNo,
          'customer_id': order.customerId,
          'store_id': order.storeId,
          'status': 'OPEN',
          'note': order.note,
          'created_by': userId,
          'checked_at': iso,
          'checked_by': userId,
          'created_at': iso,
          'updated_at': iso,
        });
        var lineNo = 1;
        for (final line in order.lines) {
          if (line.isDeleted) continue;
          // M10/C5: nobody types a price at create — every line gets the
          // customer's fixed price or the product's selling price.
          final price = await _bulkLinePrice(
            txn,
            customerId: order.customerId,
            productId: line.productId,
            unitLabel: line.unitLabel,
            unitFactor: line.unitFactorMilliunits,
          );
          await _insertLine(
            txn,
            order.id,
            line,
            lineNo++,
            now,
            unitPriceOverride: price,
          );
        }
        // M2: stamp checked_at == created_at and every line's cost snapshot,
        // then reserve the whole quantity out of stock at create.
        final lines = await _lines(txn, order.id);
        for (final line in lines) {
          if (line.isDeleted) continue;
          final product = await txn.query(
            'products',
            columns: ['avg_cost_mm'],
            where: 'id = ?',
            whereArgs: [line.productId],
            limit: 1,
          );
          await txn.update(
            'bulk_order_lines',
            {
              'unit_cost_mm': product.isEmpty
                  ? null
                  : (product.first['avg_cost_mm'] as num?)?.toInt(),
              'updated_at': iso,
            },
            where: 'id = ?',
            whereArgs: [line.id],
          );
        }
        final createdName = await _customerName(txn, order.customerId);
        await _posting.audit(
          txn,
          userId,
          'BULK_ORDER_CREATED',
          'Created faktur ${_rowLabel({'id': order.id, 'order_no': nextOrderNo})} for '
              '$createdName (${MoneyUtils.formatBr(_previewTotal(order))}).',
        );
        await _enqueueOrder(txn, order.id);
        await _applyReserveDelta(txn, orderId: order.id, before: {}, userId: userId);
        return;
      }

      // EDIT.
      final row = existing.first;
      if (order.storeId != row['store_id'] as String) {
        throw Exception('The store cannot change after the faktur is created.');
      }
      final owner = await _isOwner(txn, userId);
      // M10/C5: an unreleased faktur may be edited by the owner or a
      // cashier with 'bulk_orders'; once released, only the owner may edit.
      if (row['released_at'] != null) await _requireOwner(txn, userId);
      final customerId = row['customer_id'] as String;
      final storedLines = await _lines(txn, order.id);
      final takes = await _takes(txn, order.id);
      final before = BulkOrderMath.reservedByProduct(
        await _hydrate(txn, row),
      );
      final byId = {for (final l in storedLines) l.id: l};
      final incomingIds = <String>{};

      for (final line in order.lines) {
        if (line.isDeleted) continue;
        incomingIds.add(line.id);
        final stored = byId[line.id];
        if (stored == null) {
          // New line on an existing order; a checked order stamps its cost
          // like CHECK does.
          final newPrice = owner
              ? line.unitPriceMinorUnits
              : await _bulkLinePrice(
                  txn,
                  customerId: customerId,
                  productId: line.productId,
                  unitLabel: line.unitLabel,
                  unitFactor: line.unitFactorMilliunits,
                );
          final newId = await _insertLine(
            txn,
            order.id,
            line,
            line.lineNo,
            now,
            unitPriceOverride: newPrice,
          );
          {
            final product = await txn.query(
              'products',
              columns: ['avg_cost_mm'],
              where: 'id = ?',
              whereArgs: [line.productId],
              limit: 1,
            );
            await txn.update(
              'bulk_order_lines',
              {
                'unit_cost_mm': product.isEmpty
                    ? null
                    : (product.first['avg_cost_mm'] as num?)?.toInt(),
                'updated_at': now.toIso8601String(),
              },
              where: 'id = ?',
              whereArgs: [newId],
            );
          }
          continue;
        }
        final takenQty = BulkOrderMath.taken(stored, takes);
        if (BulkOrderMath.activeQty(line) < takenQty) {
          throw Exception(
            'Quantity cannot go below the quantity already taken.',
          );
        }
        if (stored.cancelledMilliunits > line.cancelledMilliunits &&
            !(await _isOwner(txn, userId))) {
          throw Exception('Only the owner can reduce a cancellation.');
        }
        if (takenQty > 0 && line.deletedAt != null) {
          throw Exception('Cancel the line instead of deleting it.');
        }
        final sameUnit = line.productId == stored.productId &&
            line.unitLabel == stored.unitLabel &&
            line.unitFactorMilliunits == stored.unitFactorMilliunits;
        final editPrice = owner
            ? line.unitPriceMinorUnits
            : sameUnit
            ? stored.unitPriceMinorUnits
            : await _bulkLinePrice(
                txn,
                customerId: customerId,
                productId: line.productId,
                unitLabel: line.unitLabel,
                unitFactor: line.unitFactorMilliunits,
              );
        await txn.update(
          'bulk_order_lines',
          {
            'quantity_milliunits': line.quantityMilliunits,
            'list_price_minor_units': line.listPriceMinorUnits,
            'unit_price_minor_units': editPrice,
            'workers_price_minor_units': line.workersPriceMinorUnits,
            'unit_label': line.unitLabel,
            'unit_factor_milliunits': line.unitFactorMilliunits,
            'cancelled_milliunits': line.cancelledMilliunits,
            'updated_at': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [line.id],
        );
      }
      // Lines absent from the payload: taken ones refuse the edit, the
      // rest are soft-deleted.
      for (final stored in storedLines) {
        if (stored.isDeleted || incomingIds.contains(stored.id)) continue;
        final takenQty = BulkOrderMath.taken(stored, takes);
        if (takenQty > 0) {
          throw Exception('A taken line cannot be deleted.');
        }
        await txn.update(
          'bulk_order_lines',
          {
            'deleted_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [stored.id],
        );
      }

      await txn.update(
        'bulk_orders',
        {'note': order.note, 'updated_at': now.toIso8601String()},
        where: 'id = ?',
        whereArgs: [order.id],
      );

      // Refund guard: if the edit over-collects, money must go back first.
      await _applyRefundIfNeeded(
        txn,
        orderId: order.id,
        refundMethod: refundMethod,
        userId: userId,
      );
      final editedInfo = await _labelInfo(txn, order.id);
      await _posting.audit(
        txn,
        userId,
        'BULK_ORDER_EDITED',
        'Edited faktur ${_orderSentence(editedInfo)}.',
      );
      await _enqueueOrder(txn, order.id);
      await _applyReserveDelta(txn, orderId: order.id, before: before, userId: userId);
    });
  }

  /// J1 audit helpers: the human faktur label (`F-00012`, or `F-<6 of id>`)
  /// and the customer's name instead of raw ids.
  String _provisionalLabel(String id) =>
      'F-${(id.length <= 6 ? id : id.substring(0, 6)).toUpperCase()}';

  String _rowLabel(Map<String, Object?> row) {
    final no = (row['order_no'] as num?)?.toInt();
    if (no == null) return _provisionalLabel(row['id'] as String);
    return 'F-${no.toString().padLeft(5, '0')}';
  }

  Future<String> _customerName(DatabaseExecutor txn, String customerId) async {
    final rows = await txn.query(
      'pos_customers',
      columns: ['name'],
      where: 'id = ?',
      whereArgs: [customerId],
      limit: 1,
    );
    final name = rows.isEmpty ? '' : (rows.first['name'] as String? ?? '');
    return name.trim().isEmpty ? customerId : name.trim();
  }

  Future<Map<String, Object?>> _labelInfo(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.query(
      'bulk_orders',
      columns: ['id', 'order_no', 'customer_id'],
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    if (rows.isEmpty) return {'label': _provisionalLabel(orderId), 'name': ''};
    final row = rows.first;
    return {
      'label': _rowLabel(row),
      'name': await _customerName(txn, row['customer_id'] as String),
    };
  }

  String _orderSentence(Map<String, Object?> info) {
    final label = info['label'] as String? ?? '';
    final name = info['name'] as String? ?? '';
    return name.isEmpty ? label : '$label for $name';
  }

  Future<Product?> _productBy(DatabaseExecutor txn, String productId) async {
    final rows = await txn.query(
      'products',
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Product.fromMap(Map<String, dynamic>.from(rows.first));
  }

  Future<bool> _isOwner(DatabaseExecutor txn, String userId) async {
    final rows = await txn.query(
      'users',
      columns: ['role'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [userId],
      limit: 1,
    );
    return rows.isNotEmpty && rows.first['role'] == 'OWNER';
  }

  Future<String> _insertLine(
    DatabaseExecutor txn,
    String orderId,
    BulkOrderLine line,
    int lineNo,
    DateTime now, {
    int? unitPriceOverride,
  }) async {
    if (line.quantityMilliunits <= 0) {
      throw Exception('Line quantity must be positive.');
    }
    final id = line.id.isEmpty ? _uuid.v4() : line.id;
    final iso = now.toIso8601String();
    await txn.insert('bulk_order_lines', {
      'id': id,
      'order_id': orderId,
      'line_no': lineNo,
      'product_id': line.productId,
      'product_name_snapshot': line.productNameSnapshot,
      'unit_label': line.unitLabel,
      'unit_factor_milliunits': line.unitFactorMilliunits,
      'quantity_milliunits': line.quantityMilliunits,
      'list_price_minor_units': line.listPriceMinorUnits,
      'unit_price_minor_units': unitPriceOverride ?? line.unitPriceMinorUnits,
      'workers_price_minor_units': line.workersPriceMinorUnits,
      'unit_cost_mm': null,
      'cancelled_milliunits': line.cancelledMilliunits,
      'created_at': iso,
      'updated_at': iso,
      'deleted_at': null,
    });
    return id;
  }

  /// Round 4 I1: the price a NON-owner's bulk line gets at save time.
  /// Base = the customer's fixed price per biggest unit when one is set,
  /// else the product's selling price for the line's unit. An owner keeps
  /// the price they sent (the override).
  Future<int> _bulkLinePrice(
    DatabaseExecutor txn, {
    required String customerId,
    required String productId,
    required String? unitLabel,
    required int unitFactor,
  }) async {
    final productRows = await txn.query(
      'products',
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    final product = productRows.isEmpty
        ? null
        : Product.fromMap(Map<String, dynamic>.from(productRows.first));
    final biggest = product?.unitFactorMilliunitsAt(0) ?? unitFactor;
    final priceRows = await txn.query(
      'bulk_customer_prices',
      columns: ['price_minor_units'],
      where: 'customer_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [customerId, productId],
      limit: 1,
    );
    if (priceRows.isNotEmpty) {
      final base = (priceRows.first['price_minor_units'] as num).toInt();
      if (unitFactor == biggest) return base;
      return CostMath.scaleByRatio(base, unitFactor, biggest);
    }
    if (product == null) return 0;
    for (var i = 0; i < product.unitOptionCount; i++) {
      if (product.unitLabelAt(i) == unitLabel ||
          product.unitFactorMilliunitsAt(i) == unitFactor) {
        return product.priceForUnitIndex(i);
      }
    }
    if (unitFactor == biggest) return product.sellingPriceMinorUnits;
    return CostMath.scaleByRatio(
      product.sellingPriceMinorUnits,
      unitFactor,
      biggest,
    );
  }

  // -------------------------------------------------------------------
  // Bulk-order customer list + fixed prices (I1)
  // -------------------------------------------------------------------

  Future<String> _liveBulkCustomerId(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final rows = await txn.query(
      'bulk_customers',
      columns: ['id'],
      where: 'customer_id = ? AND deleted_at IS NULL',
      whereArgs: [customerId],
      limit: 1,
    );
    return rows.isEmpty ? '' : rows.first['id'] as String;
  }

  Future<void> _enqueueBulkCustomer(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'bulk_customers',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.bulkCustomer,
      entityId: id,
      row: rows.first,
    );
  }

  Future<void> _enqueueBulkCustomerPrice(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'bulk_customer_prices',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.bulkCustomerPrice,
      entityId: id,
      row: rows.first,
    );
  }

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async {
    final rows = await _db.rawQuery('''
      SELECT c.id, c.name, c.phone, c.notes, c.customer_no,
             c.created_at, c.updated_at, c.deleted_at, bc.city_id
      FROM bulk_customers bc
      JOIN pos_customers c ON c.id = bc.customer_id
      WHERE bc.deleted_at IS NULL AND c.deleted_at IS NULL
      ORDER BY c.name COLLATE NOCASE ASC, c.id COLLATE BINARY ASC
    ''');
    // Round 5 C10 (M5): owed and openOrders come from fakturs, never from
    // Customers credit. owed = Σ faktur balance of non-cancelled orders;
    // openOrders = fakturs that are neither cancelled nor Finished (M8).
    final orders = await list();
    final openByCustomer = <String, int>{};
    final owedByCustomer = <String, int>{};
    for (final o in orders) {
      if (o.isCancelled) continue;
      owedByCustomer[o.customerId] =
          (owedByCustomer[o.customerId] ?? 0) + o.balance;
      if (o.step != BulkOrderStep.finished) {
        openByCustomer[o.customerId] = (openByCustomer[o.customerId] ?? 0) + 1;
      }
    }
    return [
      for (final row in rows)
        BulkCustomer(
          customer: PosCustomer.fromMap(Map<String, dynamic>.from(row)),
          cityId: row['city_id'] as String?,
          openOrders: openByCustomer[row['id'] as String] ?? 0,
          owed: owedByCustomer[row['id'] as String] ?? 0,
        ),
    ];
  }

  // -------------------------------------------------------------------
  // Faktur cities (Round 5 C3)
  // -------------------------------------------------------------------

  Future<void> _enqueueFakturCity(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'faktur_cities',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.fakturCity,
      entityId: id,
      row: rows.first,
    );
  }

  @override
  Future<List<FakturCity>> listCities() async {
    final rows = await _db.query(
      'faktur_cities',
      where: 'deleted_at IS NULL',
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return [for (final r in rows) FakturCity.fromMap(r)];
  }

  @override
  Future<FakturCity> saveCity({
    String? id,
    required String name,
    required String userId,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw Exception('Enter a city name.');
    return _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final dup = await txn.query(
        'faktur_cities',
        columns: ['id'],
        where: 'lower(name) = lower(?) AND deleted_at IS NULL AND id != ?',
        whereArgs: [trimmed, id ?? ''],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw Exception('A city with this name already exists.');
      }
      final now = DateTime.now().toIso8601String();
      final cityId = id ?? _uuid.v4();
      final existing = await txn.query(
        'faktur_cities',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [cityId],
        limit: 1,
      );
      if (existing.isNotEmpty) {
        await txn.update(
          'faktur_cities',
          {'name': trimmed, 'updated_at': now, 'deleted_at': null},
          where: 'id = ?',
          whereArgs: [cityId],
        );
      } else {
        await txn.insert('faktur_cities', {
          'id': cityId,
          'name': trimmed,
          'created_by': userId,
          'created_at': now,
          'updated_at': now,
          'deleted_at': null,
        });
      }
      await _enqueueFakturCity(txn, cityId);
      final rows = await txn.query(
        'faktur_cities',
        where: 'id = ?',
        whereArgs: [cityId],
        limit: 1,
      );
      return FakturCity.fromMap(rows.first);
    });
  }

  @override
  Future<void> deleteCity(String cityId, {required String userId}) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final used = await txn.query(
        'bulk_customers',
        columns: ['id'],
        where: 'city_id = ? AND deleted_at IS NULL',
        whereArgs: [cityId],
        limit: 1,
      );
      if (used.isNotEmpty) {
        throw Exception("Move this city's customers first.");
      }
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'faktur_cities',
        {'deleted_at': now, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [cityId],
      );
      await _enqueueFakturCity(txn, cityId);
    });
  }

  @override
  Future<void> moveBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final city = await txn.query(
        'faktur_cities',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [cityId],
        limit: 1,
      );
      if (city.isEmpty) throw Exception('Choose a city.');
      final id = await _liveBulkCustomerId(txn, customerId);
      if (id.isEmpty) throw Exception('Customer not found.');
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'bulk_customers',
        {'city_id': cityId, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueueBulkCustomer(txn, id);
    });
  }

  @override
  Future<void> addBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      if (customerId == 'walk-in') {
        throw Exception('Berari cannot be on the faktur list.');
      }
      final city = await txn.query(
        'faktur_cities',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [cityId],
        limit: 1,
      );
      if (city.isEmpty) throw Exception('Choose a city.');
      final customer = await txn.query(
        'pos_customers',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [customerId],
        limit: 1,
      );
      if (customer.isEmpty) throw Exception('Customer not found.');
      if (await _liveBulkCustomerId(txn, customerId).then((id) => id.isNotEmpty)) {
        throw Exception('This customer is already on the faktur list.');
      }
      final now = DateTime.now().toIso8601String();
      final id = 'bc:$customerId';
      final previous = await txn.query('bulk_customers',
          columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1);
      if (previous.isNotEmpty) {
        await txn.update('bulk_customers',
            {'deleted_at': null, 'added_by': userId, 'updated_at': now,
             'city_id': cityId},
            where: 'id = ?', whereArgs: [id]);
      } else {
        await txn.insert('bulk_customers', {
          'id': id,
          'customer_id': customerId,
          'city_id': cityId,
          'added_by': userId,
          'created_at': now,
          'updated_at': now,
          'deleted_at': null,
        });
      }
      await _posting.audit(
        txn,
        userId,
        'BULK_CUSTOMER_ADDED',
        'Added ${await _customerName(txn, customerId)} to the faktur list.',
      );
      await _enqueueBulkCustomer(txn, id);
    });
  }

  /// Round 5 C3/C10: true when the customer owes on any faktur or has a
  /// faktur that is not Finished (M8).
  Future<bool> _customerHasOpenOrOwingFakturs(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final rows = await txn.query(
      'bulk_orders',
      where: 'customer_id = ? AND cancelled_at IS NULL',
      whereArgs: [customerId],
    );
    for (final row in rows) {
      final order = await _hydrate(txn, row);
      if (order.step != BulkOrderStep.finished || order.balance > 0) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<void> removeBulkCustomer(
    String customerId, {
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final id = await _liveBulkCustomerId(txn, customerId);
      if (id.isEmpty) return;
      if (await _customerHasOpenOrOwingFakturs(txn, customerId)) {
        throw Exception('This customer still has fakturs open or owing.');
      }
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'bulk_customers',
        {'deleted_at': now, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _posting.audit(
        txn,
        userId,
        'BULK_CUSTOMER_REMOVED',
        'Removed ${await _customerName(txn, customerId)} from the '
            'faktur list.',
      );
      await _enqueueBulkCustomer(txn, id);
    });
  }

  @override
  Future<Map<String, int>> customerPrices(String customerId) async {
    final rows = await _db.query(
      'bulk_customer_prices',
      columns: ['product_id', 'price_minor_units'],
      where: 'customer_id = ? AND deleted_at IS NULL',
      whereArgs: [customerId],
    );
    return {
      for (final r in rows)
        r['product_id'] as String: (r['price_minor_units'] as num).toInt(),
    };
  }

  @override
  Future<void> saveCustomerPrices(
    String customerId,
    Map<String, int> pricesByProduct, {
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final now = DateTime.now().toIso8601String();
      final live = await txn.query(
        'bulk_customer_prices',
        where: 'customer_id = ? AND deleted_at IS NULL',
        whereArgs: [customerId],
      );
      final liveByProduct = <String, Map<String, Object?>>{
        for (final r in live) r['product_id'] as String: r,
      };
      for (final entry in pricesByProduct.entries) {
        if (entry.value < 0) continue;
        final existing = liveByProduct.remove(entry.key);
        if (existing != null) {
          final id = existing['id'] as String;
          await txn.update(
            'bulk_customer_prices',
            {
              'price_minor_units': entry.value,
              'updated_by': userId,
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [id],
          );
          await _enqueueBulkCustomerPrice(txn, id);
        } else {
          final id = 'bcp:$customerId:${entry.key}';
          final previous = await txn.query('bulk_customer_prices',
              columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1);
          if (previous.isNotEmpty) {
            await txn.update('bulk_customer_prices', {
              'price_minor_units': entry.value,
              'deleted_at': null,
              'updated_by': userId,
              'updated_at': now,
            }, where: 'id = ?', whereArgs: [id]);
          } else {
            await txn.insert('bulk_customer_prices', {
              'id': id,
              'customer_id': customerId,
              'product_id': entry.key,
              'price_minor_units': entry.value,
              'updated_by': userId,
              'created_at': now,
              'updated_at': now,
              'deleted_at': null,
            });
          }
          await _enqueueBulkCustomerPrice(txn, id);
        }
      }
      for (final removed in liveByProduct.values) {
        final id = removed['id'] as String;
        await txn.update(
          'bulk_customer_prices',
          {'deleted_at': now, 'updated_at': now, 'updated_by': userId},
          where: 'id = ?',
          whereArgs: [id],
        );
        await _enqueueBulkCustomerPrice(txn, id);
      }
      await _posting.audit(
        txn,
        userId,
        'BULK_CUSTOMER_PRICES_SAVED',
        'Saved faktur prices for ${await _customerName(txn, customerId)} '
            '(${pricesByProduct.length} items).',
      );
    });
  }

  int _previewTotal(BulkOrder order) {
    var total = 0;
    for (final l in order.lines) {
      if (l.isDeleted) continue;
      total +=
          BulkOrderMath.lineItemsTotal(l) + BulkOrderMath.lineWorkersTotal(l);
    }
    return total;
  }

  /// After an edit or cancel, money already collected beyond the new
  /// totals must be refunded in the same transaction. Owner only.
  Future<void> _applyRefundIfNeeded(
    DatabaseExecutor txn, {
    required String orderId,
    required String? refundMethod,
    required String userId,
  }) async {
    final order = await _hydrate(txn, await _orderRow(txn, orderId));
    final totals = order.totals;
    final needed = BulkOrderMath.refundNeeded(totals);
    final amount = needed.itemsRefund + needed.workersRefund;
    if (amount <= 0) return;
    await _requireOwner(txn, userId);
    if (refundMethod != 'CASH' && refundMethod != 'BANK') {
      throw Exception(
        'Refund needed: ${MoneyUtils.formatBr(amount)}. '
        'Choose Cash or Bank.',
      );
    }
    await _writeRefund(
      txn,
      order: order,
      method: refundMethod!,
      itemsPart: needed.itemsRefund,
      workersPart: needed.workersRefund,
      userId: userId,
    );
  }

  Future<void> _writeRefund(
    DatabaseExecutor txn, {
    required BulkOrder order,
    required String method,
    required int itemsPart,
    required int workersPart,
    required String userId,
  }) async {
    final amount = itemsPart + workersPart;
    if (amount <= 0) return;
    String? shiftId;
    if (method == 'CASH') {
      shiftId = (await _callerOpenShift(txn, userId))['id'] as String;
    } else {
      shiftId = await _openShiftIdOrNull(txn, userId);
    }
    final now = DateTime.now();
    final paymentId = _uuid.v4();
    await txn.insert('bulk_order_payments', {
      'id': paymentId,
      'order_id': order.id,
      'kind': 'REFUND',
      'method': method,
      'amount_minor_units': amount,
      'items_part_minor_units': itemsPart,
      'workers_part_minor_units': workersPart,
      'shift_id': shiftId,
      'created_by': userId,
      'created_at': now.toIso8601String(),
    });
    await _enqueuePayment(txn, paymentId);
    final refundName = await _customerName(txn, order.customerId);
    await _posting.audit(
      txn,
      userId,
      'BULK_ORDER_REFUND',
      'Refunded ${MoneyUtils.formatBr(amount)} by $method '
          'on faktur ${order.numberLabel} for $refundName.',
    );
  }

  // -------------------------------------------------------------------
  // Check / release lifecycle (owner only)
  // -------------------------------------------------------------------

  Future<void> _setStamp(
    String orderId,
    String userId, {
    required String column,
    required String byColumn,
    required bool set,
    String auditAction = '',
  }) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      await _orderRow(txn, orderId);
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'bulk_orders',
        {
          column: set ? now : null,
          byColumn: set ? userId : null,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );
      if (auditAction.isNotEmpty) {
        final info = await _labelInfo(txn, orderId);
        final verb = auditAction == 'BULK_ORDER_UNRELEASED'
            ? 'Removed release of faktur'
            : 'Released faktur';
        await _posting.audit(
          txn,
          userId,
          auditAction,
          '$verb ${_orderSentence(info)}.',
        );
      }
      await _enqueueOrder(txn, orderId);
    });
  }

  @override
  Future<String> payFaktur({
    required String customerId,
    String? upToOrderId,
    required int cashMinor,
    required int bankMinor,
    required bool full,
    required String userId,
  }) async {
    final payment = cashMinor + bankMinor;
    if (cashMinor < 0 || bankMinor < 0 || payment <= 0) {
      throw Exception('Enter an amount.');
    }
    return _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final rows = await txn.query(
        'bulk_orders',
        where: "customer_id = ? AND status = 'OPEN' AND cancelled_at IS NULL",
        whereArgs: [customerId],
        orderBy: 'created_at ASC, id ASC',
      );
      final due = <BulkOrder>[];
      for (final row in rows) {
        final order = await _hydrate(txn, row);
        if (order.balance <= 0) continue;
        if (upToOrderId != null) {
          final upToRow = await _orderRow(txn, upToOrderId);
          final upToAt = DateTime.parse(upToRow['created_at'] as String);
          if (order.createdAt.isAfter(upToAt) ||
              (order.createdAt == upToAt && order.id.compareTo(upToOrderId) > 0)) {
            continue;
          }
        }
        due.add(order);
      }
      final dueTotal = due.fold<int>(0, (sum, o) => sum + o.balance);
      if (payment > dueTotal) {
        throw Exception(
          'That is more than ${MoneyUtils.formatBr(dueTotal)} owed.',
        );
      }
      if (full && payment != dueTotal) {
        throw Exception(
          'Full payment must be exactly ${MoneyUtils.formatBr(dueTotal)}.',
        );
      }
      final groupId = _uuid.v4();
      var remaining = payment;
      var cashRemaining = cashMinor;
      var bankRemaining = bankMinor;
      final paidLabels = <String>[];
      for (final order in due) {
        if (remaining <= 0) break;
        final take = remaining < order.balance ? remaining : order.balance;
        remaining -= take;
        var cashPart = take < cashRemaining ? take : cashRemaining;
        cashRemaining -= cashPart;
        var bankPart = take - cashPart;
        if (bankPart > bankRemaining) bankPart = bankRemaining;
        bankRemaining -= bankPart;
        var current = order;
        if (cashPart > 0) {
          await _insertPaymentRow(
            txn,
            order: current,
            method: 'CASH',
            amount: cashPart,
            groupId: groupId,
            userId: userId,
          );
          current = await _hydrate(txn, await _orderRow(txn, order.id));
        }
        if (bankPart > 0) {
          await _insertPaymentRow(
            txn,
            order: current,
            method: 'BANK',
            amount: bankPart,
            groupId: groupId,
            userId: userId,
          );
        }
        paidLabels.add(
          '${order.numberLabel} ${MoneyUtils.formatBr(take)}',
        );
      }
      final customerName = await _customerName(txn, customerId);
      final receipt = 'PAY-${groupId.substring(0, 6).toUpperCase()}';
      await _posting.audit(
        txn,
        userId,
        'FAKTUR_PAYMENT',
        'Payment $receipt ${MoneyUtils.formatBr(payment)} for '
        '$customerName: ${paidLabels.join(', ')}.',
      );
      return groupId;
    });
  }

  @override
  Future<void> leaveForPickup({
    required String orderId,
    List<String>? lineIds,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      // M9: owner or 'bulk_orders_take'; the order must be released.
      await requireFeature(txn, userId, feature: 'bulk_orders_take');
      final order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.status != 'OPEN') {
        throw Exception('Only an open order can change takes.');
      }
      if (!order.isReleased) {
        throw Exception('Release the order before leaving items for pickup.');
      }
      final chosen = lineIds == null
          ? null
          : lineIds.where((id) => id.isNotEmpty).toSet();
      final now = DateTime.now();
      final iso = now.toIso8601String();
      final takeIds = <String>[];
      for (final line in order.lines) {
        if (line.isDeleted) continue;
        if (chosen != null && !chosen.contains(line.id)) continue;
        final left = BulkOrderMath.untaken(line, order.takes);
        if (left <= 0) continue;
        // Avoid writing a duplicate LATER row when the line is already left.
        if (BulkOrderMath.isLeftForPickup(line, order.takes)) continue;
        final takeId = _uuid.v4();
        await txn.insert('bulk_order_takes', {
          'id': takeId,
          'order_id': order.id,
          'line_id': line.id,
          'kind': 'LATER',
          'quantity_milliunits': left,
          'stock_operation_id': null,
          'created_by': userId,
          'created_at': iso,
        });
        takeIds.add(takeId);
      }
      if (takeIds.isEmpty) {
        throw Exception('Nothing is left to give.');
      }
      for (final takeId in takeIds) {
        await _enqueueTake(txn, takeId);
      }
      final info = await _labelInfo(txn, orderId);
      await _posting.audit(
        txn,
        userId,
        'BULK_ORDER_LEAVE_FOR_PICKUP',
        'Left the rest of faktur ${_orderSentence(info)} for pickup.',
      );
    });
  }

  @override
  Future<void> markPaidStep(String orderId, {required String userId}) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final row = await _orderRow(txn, orderId);
      if (row['status'] != 'OPEN') {
        throw Exception('Only an open order can be paid.');
      }
      if (row['paid_step_at'] != null) return;
      final iso = DateTime.now().toIso8601String();
      // I2: Paid stamps the check time and every live line's cost snapshot
      // itself (the old Check step is gone).
      if (row['checked_at'] == null) {
        final lines = await _lines(txn, orderId);
        for (final line in lines) {
          if (line.isDeleted) continue;
          final product = await txn.query(
            'products',
            columns: ['avg_cost_mm'],
            where: 'id = ?',
            whereArgs: [line.productId],
            limit: 1,
          );
          final avg = product.isEmpty
              ? null
              : (product.first['avg_cost_mm'] as num?)?.toInt();
          await txn.update(
            'bulk_order_lines',
            {'unit_cost_mm': avg, 'updated_at': iso},
            where: 'id = ?',
            whereArgs: [line.id],
          );
        }
      }
      await txn.update(
        'bulk_orders',
        {
          if (row['checked_at'] == null) 'checked_at': iso,
          if (row['checked_at'] == null) 'checked_by': userId,
          'paid_step_at': iso,
          'paid_step_by': userId,
          'updated_at': iso,
        },
        where: 'id = ?',
        whereArgs: [orderId],
      );
      final paidInfo = await _labelInfo(txn, orderId);
      await _posting.audit(
        txn,
        userId,
        'BULK_ORDER_PAID_STEP',
        'Marked faktur ${_orderSentence(paidInfo)} paid.',
      );
      await _enqueueOrder(txn, orderId);
    });
  }

  @override
  Future<void> release(String orderId, {required String userId}) =>
      // Round 5 C6 (M8): release does not need payment.
      _setStamp(
      orderId,
      userId,
      column: 'released_at',
      byColumn: 'released_by',
      set: true,
      auditAction: 'BULK_ORDER_RELEASED',
    );

  @override
  Future<void> unrelease(String orderId, {required String userId}) => _setStamp(
    orderId,
    userId,
    column: 'released_at',
    byColumn: 'released_by',
    set: false,
    auditAction: 'BULK_ORDER_UNRELEASED',
  );

  // -------------------------------------------------------------------
  // Takes / returns — the only path that moves stock
  // -------------------------------------------------------------------

  Future<void> _takeCore(
    DatabaseExecutor txn, {
    required String lineId,
    required int quantityMilliunits,
    required String userId,
    required bool isReturn,
  }) async {
    final lineRows = await txn.query(
      'bulk_order_lines',
      where: 'id = ?',
      whereArgs: [lineId],
      limit: 1,
    );
    if (lineRows.isEmpty) throw Exception('Faktur line not found.');
    final line = BulkOrderLine.fromMap(lineRows.first);
    if (line.isDeleted) throw Exception('The line was cancelled.');
    final order = await _hydrate(txn, await _orderRow(txn, line.orderId));
    if (order.status != 'OPEN') {
      throw Exception('Only an open order can change takes.');
    }
    final now = DateTime.now();
    final iso = now.toIso8601String();
    final takeId = _uuid.v4();

    if (!isReturn) {
      await requireFeature(txn, userId, feature: 'bulk_orders_take');
      // C4/C9: a TAKE is allowed when the order is released, OR when the
      // line has a LATER row (Pickups hand over what was left for pickup).
      final lineTakes = [
        for (final t in order.takes)
          if (t.lineId == line.id && t.orderId == order.id) t,
      ];
      if (!order.isReleased && !lineTakes.any((t) => t.isLater)) {
        throw Exception('Release the order before marking items taken.');
      }
      final untakenQty = BulkOrderMath.untaken(line, order.takes);
      if (quantityMilliunits <= 0 || quantityMilliunits > untakenQty) {
        throw Exception('Quantity exceeds what is left to take.');
      }
    } else {
      await _requireOwner(txn, userId);
      final takenQty = BulkOrderMath.taken(line, order.takes);
      if (quantityMilliunits <= 0 || quantityMilliunits > takenQty) {
        throw Exception('Quantity exceeds what was taken.');
      }
    }

    final smallestQty = BulkOrderMath.smallestQtyMilli(
      line,
      quantityMilliunits,
    );
    if (smallestQty <= 0) throw Exception('Quantity must be positive.');

    // M3/C4: takes and returns move NO stock — stock left at create through
    // the reserve operation. Only record the handover and workers' pay.
    await txn.insert('bulk_order_takes', {
      'id': takeId,
      'order_id': order.id,
      'line_id': line.id,
      'kind': isReturn ? 'RETURN' : 'TAKE',
      'quantity_milliunits': quantityMilliunits,
      'stock_operation_id': null,
      'created_by': userId,
      'created_at': iso,
    });

    final takeInfo = await _labelInfo(txn, order.id);
    final takeProduct = await _productBy(txn, line.productId);
    final takeSmallest = BulkOrderMath.smallestQtyMilli(
      line,
      quantityMilliunits,
    );
    final takeQty = takeProduct != null
        ? takeProduct.formatStockBreakdown(takeSmallest)
        : '${MoneyUtils.milliunitsToString(quantityMilliunits)} '
              '${line.unitLabel ?? ''}'
                  .trim();
    // Round 5 A7: a readable workers' pay note instead of a raw order id.
    final fakturLabel = order.orderNo != null
        ? 'F-${order.orderNo!.toString().padLeft(5, '0')}'
        : 'F-${(order.id.length <= 6 ? order.id : order.id.substring(0, 6)).toUpperCase()}';
    // H1: one BULK_LOAD / BULK_RETURN entry per take, deterministic id, in
    // the same transaction. Amount = the workers' price of the taken
    // quantity (round half up); negative on a return.
    final workersAmount = CostMath.scaleByRatio(
      quantityMilliunits,
      line.workersPriceMinorUnits,
      1000,
    );
    if (workersAmount != 0) {
      final payEntry = {
        'id': isReturn ? 'wp:return:$takeId' : 'wp:load:$takeId',
        'kind': isReturn ? 'BULK_RETURN' : 'BULK_LOAD',
        'source_id': takeId,
        'amount_minor_units': isReturn ? -workersAmount : workersAmount,
        'note':
            '${isReturn ? 'Return ' : ''}$fakturLabel · '
            '${line.productNameSnapshot} $takeQty',
        'created_by': userId,
        'created_at': iso,
      };
      await txn.insert('workers_pay_entries', payEntry);
      await SyncOutbox.upsert(
        txn,
        entityType: SyncEntities.workersPayEntry,
        entityId: payEntry['id'] as String,
        payload: {'workers_pay_entry': payEntry},
      );
    }
    await _posting.audit(
      txn,
      userId,
      isReturn ? 'BULK_ORDER_RETURN' : 'BULK_ORDER_TAKE',
      '${isReturn ? 'Returned' : 'Took'} $takeQty of '
      '${line.productNameSnapshot} on faktur '
      '${_orderSentence(takeInfo)}.',
    );
    await _enqueueTake(txn, takeId);
  }

  Future<String> _storeName(DatabaseExecutor txn, String storeId) async {
    final rows = await txn.query(
      'stores',
      columns: ['name'],
      where: 'id = ?',
      whereArgs: [storeId],
      limit: 1,
    );
    return rows.isEmpty ? 'the store' : rows.first['name'] as String;
  }

  @override
  Future<void> take({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) => _db.transaction(
    (txn) => _takeCore(
      txn,
      lineId: lineId,
      quantityMilliunits: quantityMilliunits,
      userId: userId,
      isReturn: false,
    ),
  );

  @override
  Future<void> untake({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) => _db.transaction(
    (txn) => _takeCore(
      txn,
      lineId: lineId,
      quantityMilliunits: quantityMilliunits,
      userId: userId,
      isReturn: true,
    ),
  );

  // -------------------------------------------------------------------
  // Payments
  // -------------------------------------------------------------------

  /// Round 5 C7: one payment row with its allocation, outbox entry and
  /// caller-owned shift. Shared by [pay] and [payFaktur].
  Future<String> _insertPaymentRow(
    DatabaseExecutor txn, {
    required BulkOrder order,
    required String method,
    required int amount,
    String? groupId,
    required String userId,
  }) async {
    final alloc = BulkOrderMath.allocate(amount, order.totals);
    String? shiftId;
    if (method == 'CASH') {
      shiftId = (await _callerOpenShift(txn, userId))['id'] as String;
    } else {
      shiftId = await _openShiftIdOrNull(txn, userId);
    }
    final paymentId = _uuid.v4();
    await txn.insert('bulk_order_payments', {
      'id': paymentId,
      'order_id': order.id,
      'kind': 'PAYMENT',
      'method': method,
      'amount_minor_units': amount,
      'items_part_minor_units': alloc.itemsPart,
      'workers_part_minor_units': alloc.workersPart,
      'shift_id': shiftId,
      'group_id': groupId,
      'created_by': userId,
      'created_at': DateTime.now().toIso8601String(),
    });
    await _enqueuePayment(txn, paymentId);
    return paymentId;
  }

  @override
  Future<void> pay({
    required String orderId,
    required int cashMinorUnits,
    required int bankMinorUnits,
    required String userId,
  }) async {
    if (cashMinorUnits < 0 ||
        bankMinorUnits < 0 ||
        cashMinorUnits + bankMinorUnits <= 0) {
      throw Exception('Enter a payment amount greater than zero.');
    }
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      var order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.status != 'OPEN') {
        throw Exception('Only an open order can be paid.');
      }
      final now = DateTime.now();
      final iso = now.toIso8601String();

      // Cash first, then bank — each allocation sees the balances left by
      // the rows already written in this transaction.
      for (final leg in [
        (method: 'CASH', amount: cashMinorUnits),
        (method: 'BANK', amount: bankMinorUnits),
      ]) {
        if (leg.amount <= 0) continue;
        await _insertPaymentRow(
          txn,
          order: order,
          method: leg.method,
          amount: leg.amount,
          userId: userId,
        );
        order = await _hydrate(txn, await _orderRow(txn, orderId));
      }
      // The Paid step is a one-way confirmation. Extra payments never
      // restamp it.
      await txn.update(
        'bulk_orders',
        {'paid_step_at': iso, 'paid_step_by': userId, 'updated_at': iso},
        where: 'id = ? AND paid_step_at IS NULL',
        whereArgs: [orderId],
      );
      final paidRowInfo = await _labelInfo(txn, orderId);
      await _posting.audit(
        txn,
        userId,
        'BULK_ORDER_PAID',
        'Payment on faktur ${_orderSentence(paidRowInfo)}: cash '
            '${MoneyUtils.formatBr(cashMinorUnits)}, bank '
            '${MoneyUtils.formatBr(bankMinorUnits)}.',
      );
    });
  }

  // -------------------------------------------------------------------
  // Cancel lines / whole order
  // -------------------------------------------------------------------

  @override
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await _requireOwner(txn, userId);
      final order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.status != 'OPEN') {
        throw Exception('Only an open order can be cancelled.');
      }
      final before = BulkOrderMath.reservedByProduct(order);
      final now = DateTime.now();
      final iso = now.toIso8601String();
      var touched = false;

      for (final line in order.lines) {
        if (line.isDeleted) continue;
        final untakenQty = BulkOrderMath.untaken(line, order.takes);
        if (untakenQty <= 0) continue;
        final qty = quantitiesMilliunits == null
            ? untakenQty
            : (quantitiesMilliunits[line.id] ?? 0);
        if (qty <= 0) continue;
        if (qty > untakenQty) {
          throw Exception('Cancellation exceeds the untaken quantity.');
        }
        await txn.update(
          'bulk_order_lines',
          {
            'cancelled_milliunits': line.cancelledMilliunits + qty,
            'updated_at': iso,
          },
          where: 'id = ?',
          whereArgs: [line.id],
        );
        touched = true;
      }
      if (!touched && quantitiesMilliunits != null) {
        throw Exception('Nothing to cancel on this order.');
      }

      // CANCELLED only for a whole-order cancel (quantitiesMilliunits == null)
      // with nothing ever taken; a partial cancel keeps the faktur OPEN and
      // its remaining lines still count as revenue.
      final fresh = await _hydrate(txn, await _orderRow(txn, orderId));
      final anyTaken = fresh.lines.any(
        (l) => !l.isDeleted && BulkOrderMath.taken(l, fresh.takes) > 0,
      );
      if (quantitiesMilliunits == null && !anyTaken) {
        await txn.update(
          'bulk_orders',
          {
            'status': 'CANCELLED',
            'cancelled_at': iso,
            'cancelled_by': userId,
            'updated_at': iso,
          },
          where: 'id = ?',
          whereArgs: [orderId],
        );
      } else {
        await txn.update(
          'bulk_orders',
          {'updated_at': iso},
          where: 'id = ?',
          whereArgs: [orderId],
        );
      }

      final after = await _hydrate(txn, await _orderRow(txn, orderId));
      final needed = BulkOrderMath.refundNeeded(after.totals);
      final refundAmount = needed.itemsRefund + needed.workersRefund;
      if (refundAmount > 0) {
        if (refundMethod != 'CASH' && refundMethod != 'BANK') {
          throw Exception(
            'Refund needed: ${MoneyUtils.formatBr(refundAmount)}. '
            'Choose Cash or Bank.',
          );
        }
        await _writeRefund(
          txn,
          order: after,
          method: refundMethod!,
          itemsPart: needed.itemsRefund,
          workersPart: needed.workersRefund,
          userId: userId,
        );
      }
      final cancelInfo = await _labelInfo(txn, orderId);
      await _posting.audit(
        txn,
        userId,
        'BULK_ORDER_CANCELLED',
        'Cancelled lines on faktur ${_orderSentence(cancelInfo)}.',
      );
      await _enqueueOrder(txn, orderId);
      await _applyReserveDelta(
        txn,
        orderId: orderId,
        before: before,
        userId: userId,
      );
    });
  }

  // -------------------------------------------------------------------
  // Report
  // -------------------------------------------------------------------

  @override
  Future<BulkOrderReport> report({
    required DateTime from,
    required DateTime to,
  }) async {
    final rows = await _db.rawQuery(
      'SELECT o.*, c.name AS customer_name FROM bulk_orders o '
      'LEFT JOIN pos_customers c ON c.id = o.customer_id '
      'WHERE o.checked_at IS NOT NULL AND o.checked_at >= ? '
      'AND o.checked_at < ? ORDER BY o.checked_at DESC',
      [from.toIso8601String(), to.toIso8601String()],
    );
    final reportRows = <BulkOrderReportRow>[];
    var itemsTotal = 0;
    var workersPaid = 0;
    var unpaid = 0;
    for (final row in rows) {
      final order = await _hydrate(
        _db,
        row,
        customerName: row['customer_name'] as String?,
      );
      final totals = order.totals;
      itemsTotal += totals.itemsTotal;
      workersPaid += totals.workersPaid;
      unpaid += totals.itemsBalance + totals.workersBalance;
      reportRows.add(
        BulkOrderReportRow(
          order: order,
          itemsTotalMinorUnits: totals.itemsTotal,
          workersTotalMinorUnits: totals.workersTotal,
          paidMinorUnits: totals.itemsPaid + totals.workersPaid,
          balanceMinorUnits: totals.itemsBalance + totals.workersBalance,
        ),
      );
    }
    return BulkOrderReport(
      orderCount: reportRows.length,
      itemsTotalMinorUnits: itemsTotal,
      workersPaidMinorUnits: workersPaid,
      unpaidBalanceMinorUnits: unpaid,
      rows: reportRows,
    );
  }
}
