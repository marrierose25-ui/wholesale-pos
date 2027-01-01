import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'rows_by_parent.dart';
import 'stock_posting.dart';
import 'sqflite_shift_repository.dart';

/// SQLite [BulkOrderRepository]: large sales paid later.
///
/// Orders and lines are mutable; takes and payments are append-only
/// ledgers guarded by triggers. Stock leaves the store only through a
/// take's stock operation; workers' price is tracked on the order but is
/// never revenue, drawer cash or customer credit.
class SqfliteBulkOrderRepository implements BulkOrderRepository {
  static const _uuid = Uuid();
  final Database _db;
  final SqfliteShiftRepository _shifts;
  final StockPosting _posting = StockPosting();

  SqfliteBulkOrderRepository(this._db) : _shifts = SqfliteShiftRepository(_db);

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

  int _int(Object? value) => (value as num?)?.toInt() ?? 0;

  // -------------------------------------------------------------------
  // Loading
  // -------------------------------------------------------------------

  Future<BulkOrder> _hydrate(
    DatabaseExecutor txn,
    Map<String, Object?> row,
  ) async => (await _hydrateAll(txn, [row])).single;

  /// The fakturs of [rows] with their lines, takes and payments.
  Future<List<BulkOrder>> _hydrateAll(
    DatabaseExecutor txn,
    List<Map<String, Object?>> rows,
  ) async {
    Future<Map<Object?, List<Map<String, Object?>>>> children(
      String Function(String marks) sql,
    ) => rowsByParent(
      txn,
      rows.map((r) => r['id']),
      column: 'order_id',
      sql: sql,
    );
    final lines = await children(
      (marks) =>
          'SELECT * FROM bulk_order_lines WHERE order_id IN ($marks) '
          'ORDER BY line_no ASC, rowid ASC',
    );
    final takes = await children(
      (marks) =>
          'SELECT t.*, u.username AS created_by_name '
          'FROM bulk_order_takes t LEFT JOIN users u ON u.id = t.created_by '
          'WHERE t.order_id IN ($marks) '
          'ORDER BY t.created_at ASC, t.rowid ASC',
    );
    final payments = await children(
      (marks) =>
          'SELECT * FROM bulk_order_payments WHERE order_id IN ($marks) '
          'ORDER BY created_at ASC, rowid ASC',
    );
    return [
      for (final row in rows)
        _order(
          row,
          lines: [
            for (final r in lines[row['id']] ?? const [])
              BulkOrderLine.fromMap(r),
          ],
          takes: [
            for (final r in takes[row['id']] ?? const [])
              BulkOrderTake.fromMap(r),
          ],
          payments: [
            for (final r in payments[row['id']] ?? const [])
              BulkOrderPayment.fromMap(r),
          ],
        ),
    ];
  }

  BulkOrder _order(
    Map<String, Object?> row, {
    required List<BulkOrderLine> lines,
    required List<BulkOrderTake> takes,
    required List<BulkOrderPayment> payments,
  }) {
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
      frontBalance: (row['front_balance_minor_units'] as num?)?.toInt() ?? 0,
      discountOn: row['discount_on'] == 1,
      archivedAt: DateTime.tryParse(row['archived_at'] as String? ?? ''),
      archivedBy: row['archived_by'] as String?,
      restMovedAt: DateTime.tryParse(row['rest_moved_at'] as String? ?? ''),
      restMovedBy: row['rest_moved_by'] as String?,
      customerName: row['customer_name'] as String?,
      lines: lines,
      takes: takes,
      payments: payments,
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
  /// The faktur as this device has it, in the shape the cloud gets.
  Future<({Map<String, Object?> order, List<Map<String, Object?>> lines})>
  _snapshot(DatabaseExecutor txn, String orderId) async {
    final row = await _orderRow(txn, orderId);
    final lines = await txn.query(
      'bulk_order_lines',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'line_no ASC, rowid ASC',
    );
    return (
      order: SyncOutbox.timestampsToUtc(row),
      lines: [for (final l in lines) SyncOutbox.timestampsToUtc(l)],
    );
  }

  /// [base] is the faktur before this change (null for a new one). The cloud
  /// takes only what differs from it, so two people can change one faktur
  /// without a connection and both changes stay.
  Future<void> _enqueueOrder(
    DatabaseExecutor txn,
    String orderId,
    String userId, {
    required ({Map<String, Object?> order, List<Map<String, Object?>> lines})?
    base,
  }) async {
    final now = await _snapshot(txn, orderId);
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrder,
      entityId: orderId,
      payload: {
        'actor_id': userId,
        'change_id': _uuid.v4(),
        'bulk_order': now.order,
        'lines': now.lines,
        'base_order': base?.order,
        'base_lines': base?.lines,
      },
    );
  }

  /// Post the stock difference between [before] and the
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
    payload['actor_id'] = userId;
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
    // Takes move no stock, so no stock operation rides
    // along. Stock left at create through the bulk_order_reserve entity.
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrderTake,
      entityId: takeId,
      payload: {'actor_id': takeRows.first['created_by'], 'bulk_order_take': SyncOutbox.timestampsToUtc(takeRows.first)},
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
      payload: {'actor_id': rows.first['created_by'], 'bulk_order_payment': SyncOutbox.timestampsToUtc(rows.first)},
    );
  }

  Future<void> _enqueueCancel(DatabaseExecutor txn, String cancelId) async {
    final rows = await txn.query(
      'bulk_order_cancels',
      where: 'id = ?',
      whereArgs: [cancelId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.bulkOrderCancel,
      entityId: cancelId,
      payload: {'actor_id': rows.first['created_by'], 'bulk_order_cancel': SyncOutbox.timestampsToUtc(rows.first)},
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
      WHERE ?1 = '' OR o.status = ?1
      ORDER BY o.created_at DESC, o.rowid DESC
    ''', [status ?? '']);
    final term = search?.trim().toLowerCase() ?? '';
    final numeric = int.tryParse(term.replaceAll(RegExp(r'\D'), ''));
    final result = <BulkOrder>[];
    for (final (i, order) in (await _hydrateAll(_db, rows)).indexed) {
      if (term.isNotEmpty) {
        final row = rows[i];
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
    return _hydrate(_db, {
      ...row,
      if (customer.isNotEmpty) 'customer_name': customer.first['name'],
    });
  }

  // -------------------------------------------------------------------
  // Save (create / edit)
  // -------------------------------------------------------------------

  @override
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
  }) async {
    await requireFeature(_db, userId, feature: 'bulk_orders');
    await _db.transaction((txn) async {
      await _shifts.keepDrawer(txn, () async {
        final existing = await txn.query(
          'bulk_orders',
          where: 'id = ?',
          whereArgs: [order.id],
          limit: 1,
        );
        if (order.frontBalance < 0) throw Exception('የፊት ቀሪ cannot be negative.');
        if (order.customerId == 'walk-in' || order.customerId == 'giveaway') throw Exception('This customer cannot have a faktur.');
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
            'front_balance_minor_units': order.frontBalance,
            'discount_on': order.discountOn ? 1 : 0,
            'created_by': userId,
            'checked_at': iso,
            'checked_by': userId,
            'created_at': iso,
            'updated_at': iso,
          });
          var lineNo = 1;
          for (final line in order.lines) {
            if (line.isDeleted) continue;
            // Nobody types a price at create — every line gets the
            // customer's fixed price or the product's selling price.
            final price = await _bulkLinePrice(
              txn,
              customerId: order.customerId,
              productId: line.productId,
              unitLabel: line.unitLabel,
              unitFactor: line.unitFactorMilliunits,
              discount: order.discountOn,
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
          // Stamp checked_at == created_at and every line's cost snapshot,
          // then reserve the whole quantity out of stock at create.
          final saved = await _hydrate(txn, await _orderRow(txn, order.id));
          for (final line in saved.lines) {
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
          await _enqueueOrder(txn, order.id, userId, base: null);
          await _applyReserveDelta(txn, orderId: order.id, before: {}, userId: userId);
          return;
        }

        // EDIT.
        final row = existing.first;
        if (row['archived_at'] != null) throw Exception('This faktur is in history.');
        if (row['status'] == 'CANCELLED') throw Exception('This faktur was cancelled.');
        if (order.storeId != row['store_id'] as String) {
          throw Exception('The store cannot change after the faktur is created.');
        }
        final actor = await rightsUser(txn, userId);
        final owner = actor != null && may(actor, 'faktur_price') == Right.yes;
        // An unreleased faktur may be edited by the owner or a
        // cashier with 'bulk_orders'; once released, only the owner may edit.
        if (row['released_at'] != null) {
          await requireAction(txn, userId, 'faktur_edit_released');
        }
        if ((row['discount_on'] == 1) != order.discountOn &&
            (await _hydrate(txn, row)).keepsPrices) {
          throw Exception(
            'This faktur has money or goods on it, so its prices stay.',
          );
        }
        final customerId = row['customer_id'] as String;
        final saved = await _hydrate(txn, row);
        final takes = saved.takes;
        final before = BulkOrderMath.reservedByProduct(saved);
        final base = await _snapshot(txn, order.id);
        final byId = {for (final l in saved.lines) l.id: l};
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
                    discount: order.discountOn,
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
              (actor == null || may(actor, 'faktur_cancel') != Right.yes)) {
            throw Exception('You may not do this: Cancel a faktur.');
          }
          if (takenQty > 0 && line.deletedAt != null) {
            throw Exception('Cancel the line instead of deleting it.');
          }
          final sameUnit = line.productId == stored.productId &&
              line.unitLabel == stored.unitLabel &&
              line.unitFactorMilliunits == stored.unitFactorMilliunits;
          final oldDiscount = row['discount_on'] == 1;
          final oldAutoPrice = await _bulkLinePrice(txn, customerId: customerId,
            productId: stored.productId, unitLabel: stored.unitLabel,
            unitFactor: stored.unitFactorMilliunits, discount: oldDiscount);
          final newAutoPrice = await _bulkLinePrice(txn, customerId: customerId,
            productId: stored.productId, unitLabel: stored.unitLabel,
            unitFactor: stored.unitFactorMilliunits, discount: order.discountOn);
          final switchAuto = oldDiscount != order.discountOn && sameUnit &&
            stored.unitPriceMinorUnits == oldAutoPrice &&
            (!owner || line.unitPriceMinorUnits == stored.unitPriceMinorUnits ||
              line.unitPriceMinorUnits == newAutoPrice);
          final editPrice = switchAuto
              ? newAutoPrice
              : owner
              ? line.unitPriceMinorUnits
              : sameUnit
              ? stored.unitPriceMinorUnits
              : await _bulkLinePrice(
                  txn,
                  customerId: customerId,
                  productId: line.productId,
                  unitLabel: line.unitLabel,
                  unitFactor: line.unitFactorMilliunits,
                  discount: order.discountOn,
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
        for (final stored in saved.lines) {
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
          {'note': order.note, 'front_balance_minor_units': order.frontBalance, 'discount_on': order.discountOn ? 1 : 0, 'updated_at': now.toIso8601String()},
          where: 'id = ?',
          whereArgs: [order.id],
        );

        await _enqueueOrder(txn, order.id, userId, base: base);
        // Refund guard: if the edit over-collects, money must go back first.
        await _applyRefundIfNeeded(
          txn,
          orderId: order.id,
          way: refundMethod == null
              ? null
              : RefundWay(
                  refundMethod,
                  cashMinor: refundCashMinor,
                  bankName: bankName,
                ),
          userId: userId,
        );
        final editedInfo = await _labelInfo(txn, order.id);
        await _posting.audit(
          txn,
          userId,
          'BULK_ORDER_EDITED',
          'Edited faktur ${_orderSentence(editedInfo)}.',
        );
        await _recordWorkersPay(txn, order.id, userId, now.toIso8601String());
        await _applyReserveDelta(txn, orderId: order.id, before: before, userId: userId);
      });
    });
  }

  /// audit helpers: the human faktur label (`F-00012`, or `F-<6 of id>`)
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

  /// The price a NON-owner's bulk line gets at save time.
  /// Base = the customer's fixed price per biggest unit when one is set,
  /// else the product's selling price for the line's unit. An owner keeps
  /// the price they sent (the override).
  Future<int> _bulkLinePrice(
    DatabaseExecutor txn, {
    required String customerId,
    required String productId,
    required String? unitLabel,
    required int unitFactor,
    bool discount = false,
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
    return BulkOrderMath.autoPrice(
      product,
      unitLabel: unitLabel,
      unitFactor: unitFactor,
      discount: discount,
    );
  }

  // -------------------------------------------------------------------
  // Bulk-order customer list + fixed prices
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

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async {
    final rows = await _db.rawQuery('''
      SELECT c.id, c.name, c.phone, c.notes, c.customer_no,
             c.created_at, c.updated_at, c.deleted_at, bc.city_id,
             bc.discount_on
      FROM bulk_customers bc
      JOIN pos_customers c ON c.id = bc.customer_id
      WHERE bc.deleted_at IS NULL AND c.deleted_at IS NULL
      ORDER BY c.name COLLATE NOCASE ASC, c.id COLLATE BINARY ASC
    ''');
    // OpenOrders = fakturs that are neither cancelled nor
    // archived.
    final openByCustomer = {
      for (final r in await _db.rawQuery(
        'SELECT customer_id, COUNT(*) AS n FROM bulk_orders '
        "WHERE status <> 'CANCELLED' AND archived_at IS NULL "
        'GROUP BY customer_id',
      ))
        r['customer_id']: _int(r['n']),
    };
    return [
      for (final row in rows)
        BulkCustomer(
          customer: PosCustomer.fromMap(Map<String, dynamic>.from(row)),
          cityId: row['city_id'] as String?,
          openOrders: openByCustomer[row['id'] as String] ?? 0,
          discountOn: row['discount_on'] == 1,
        ),
    ];
  }

  // -------------------------------------------------------------------
  // Faktur cities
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
      await requireAction(txn, userId, 'faktur_customers');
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
      await requireAction(txn, userId, 'faktur_customers');
      // A deleted customer keeps its place on the list, but nobody can move it.
      final used = await txn.rawQuery(
        'SELECT 1 FROM bulk_customers bc '
        'JOIN pos_customers c ON c.id = bc.customer_id '
        'WHERE bc.city_id = ? AND bc.deleted_at IS NULL '
        'AND c.deleted_at IS NULL LIMIT 1',
        [cityId],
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
      await requireAction(txn, userId, 'faktur_customers');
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
  Future<void> setBulkCustomerDiscount(
    String customerId, {
    required bool on,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'faktur_customers');
      final id = await _liveBulkCustomerId(txn, customerId);
      if (id.isEmpty) throw Exception('Customer not found.');
      await txn.update(
        'bulk_customers',
        {
          'discount_on': on ? 1 : 0,
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await _posting.audit(
        txn,
        userId,
        'BULK_CUSTOMER_DISCOUNT',
        'Turned the discount ${on ? 'on' : 'off'} for '
            '${await _customerName(txn, customerId)}.',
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
      await requireAction(txn, userId, 'faktur_customers');
      if (customerId == 'walk-in' || customerId == 'giveaway') {
        throw Exception(
          customerId == 'giveaway'
              ? 'Home/Giveaway cannot be on the faktur list.'
              : 'Berari cannot be on the faktur list.',
        );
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

  /// True when the customer has a faktur that is not Finished, or one not yet
  /// in history that is unpaid. Money left on a faktur in history is a note.
  Future<bool> _customerHasOpenOrOwingFakturs(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final rows = await txn.query(
      'bulk_orders',
      where: 'customer_id = ? AND cancelled_at IS NULL',
      whereArgs: [customerId],
    );
    for (final order in await _hydrateAll(txn, rows)) {
      if (order.step != BulkOrderStep.finished ||
          (order.archivedAt == null && order.balance > 0)) {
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
      await requireAction(txn, userId, 'faktur_customers');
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
    required RefundWay? way,
    required String userId,
  }) async {
    final order = await _hydrate(txn, await _orderRow(txn, orderId));
    final totals = order.totals;
    final amount = BulkOrderMath.refundNeeded(totals);
    if (amount <= 0) return;
    await _requireOwner(txn, userId);
    if (way == null || way.method == 'LOAN') {
      throw Exception(
        'Refund needed: ${MoneyUtils.formatBr(amount)}. '
        'Choose Cash or Bank.',
      );
    }
    await _writeRefund(
      txn,
      order: order,
      way: way,
      amount: amount,
      fromPaid: amount,
      userId: userId,
    );
  }

  /// One row for the cash and one for the bank part. The cash leaves the
  /// drawer of the open shift. [fromPaid] is the part of [amount] that comes
  /// off the paid money.
  Future<void> _writeRefund(
    DatabaseExecutor txn, {
    required BulkOrder order,
    required RefundWay way,
    required int amount,
    required int fromPaid,
    required String userId,
    String? groupId,
  }) async {
    if (amount <= 0) return;
    way.check();
    final parts = way.split(amount);
    final shiftId = (await txn.query(
      'shifts',
      columns: ['id'],
      where: "status = 'OPEN'",
      limit: 1,
    )).firstOrNull?['id'];
    if (parts.cash > 0 && shiftId == null) {
      throw Exception(
        'Open a shift first: the refund comes from the drawer.',
      );
    }
    final now = DateTime.now();
    var paidLeft = fromPaid;
    final refundGroup = groupId ?? _uuid.v4();
    for (final part in [
      (method: 'CASH', amount: parts.cash),
      (method: 'BANK', amount: parts.bank),
    ]) {
      if (part.amount <= 0) continue;
      final paidPart = part.amount < paidLeft ? part.amount : paidLeft;
      paidLeft -= paidPart;
      final paymentId = _uuid.v4();
      await txn.insert('bulk_order_payments', {
        'id': paymentId,
        'order_id': order.id,
        'kind': 'REFUND',
        'method': part.method,
        'bank_name': part.method == 'BANK' ? way.bankName : null,
        'amount_minor_units': part.amount,
        'items_part_minor_units': paidPart,
        'workers_part_minor_units': 0,
        'group_id': refundGroup,
        'shift_id': shiftId,
        'created_by': userId,
        'created_at': now.toIso8601String(),
      });
      await _enqueuePayment(txn, paymentId);
    }
    final refundName = await _customerName(txn, order.customerId);
    await _posting.audit(
      txn,
      userId,
      'BULK_ORDER_REFUND',
      'Refunded ${MoneyUtils.formatBr(amount)} by '
          '${parts.cash > 0 && parts.bank > 0 ? 'CASH and BANK' : way.method} '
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
      await requireAction(
        txn,
        userId,
        set ? 'faktur_release' : 'faktur_unrelease',
      );
      final row = await _orderRow(txn, orderId);
      if (row['archived_at'] != null) throw Exception('This faktur is in history.');
      if (column == 'released_at' && !set && row['released_at'] != null) {
        final order = await _hydrate(txn, row);
        final count = order.lines.where((line) =>
            !line.isDeleted && BulkOrderMath.taken(line, order.takes) > 0).length;
        if (count > 0) {
          throw Exception('${count == 1 ? '1 item was' : '$count items were'} '
              'already given. Undo the Give first.');
        }
      }
      final base = await _snapshot(txn, orderId);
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
      await _enqueueOrder(txn, orderId, userId, base: base);
    });
  }

  @override
  Future<String> payFaktur({
    required String orderId,
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required bool full,
    required String userId,
  }) async {
    return _db.transaction((txn) async {
      await requireAction(txn, userId, 'faktur_paid');
      var order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.restMovedAt != null || order.isCancelled) throw Exception('This faktur cannot be paid.');
      if (order.archivedAt != null) {
        throw Exception('This faktur is in history: money left on it is only a note.');
      }
      final amount = cashMinor + bankMinor;
      if (cashMinor < 0 || bankMinor < 0 || amount <= 0 || amount > order.balance ||
          (full && amount != order.balance)) throw Exception('Enter an amount within this faktur’s balance.');
      final group = _uuid.v4();
      for (final leg in [(method: 'CASH', amount: cashMinor), (method: 'BANK', amount: bankMinor)]) {
        if (leg.amount == 0) continue;
        await _insertPaymentRow(txn, order: order, method: leg.method, bankName: bankName, amount: leg.amount, groupId: group, userId: userId);
        order = await _hydrate(txn, await _orderRow(txn, orderId));
      }
      final info = await _labelInfo(txn, orderId);
      await _posting.audit(txn, userId, 'FAKTUR_PAYMENT',
          'Paid ${MoneyUtils.formatBr(amount)} on faktur ${_orderSentence(info)}.');
      return group;
    });
  }

  @override
  Future<void> undoPayment(String paymentId, {required String userId}) async {
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'faktur_undo_paid');
      final rows = await txn.query('bulk_order_payments',
          where: "id = ? AND kind = 'PAYMENT'", whereArgs: [paymentId]);
      if (rows.isEmpty) throw Exception('This payment was not found.');
      final payment = rows.single;
      final orderId = payment['order_id'] as String;
      final undoId = BulkOrderPayment.undoId(paymentId);
      final order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.payments.any((p) => p.id == undoId)) return;
      if (order.restMovedAt != null) throw Exception('The rest of this faktur is on a new one.');
      final amount = payment['amount_minor_units'] as int;
      if (amount > order.totals.paid) {
        throw Exception('Money of this payment was given back already.');
      }
      await txn.insert('bulk_order_payments', {
        ...payment,
        'id': undoId,
        'kind': 'UNDO',
        'created_by': userId,
        'created_at': DateTime.now().toIso8601String(),
      });
      await _enqueuePayment(txn, undoId);
      await _posting.audit(txn, userId, 'FAKTUR_PAYMENT_UNDONE',
          'Undid the payment of ${MoneyUtils.formatBr(amount)} on faktur ${_orderSentence(await _labelInfo(txn, orderId))}.');
    });
  }

  @override
  Future<void> leaveForPickup({
    required String orderId,
    List<String>? lineIds,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      // Owner or 'bulk_orders_take'; the order must be released.
      await requireFeature(txn, userId, feature: 'bulk_orders_take', aliases: ['bulk_orders']);
      final order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.archivedAt != null) throw Exception('This faktur is in history.');
      if (order.status != 'OPEN') {
        throw Exception('Only an open order can change takes.');
      }
      if (!order.isReleased) {
        throw Exception('Release the order before sending items to ቀሪ እቃ.');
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
      await _recordWorkersPay(txn, orderId, userId, iso);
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
  Future<void> release(String orderId, {required String userId}) =>
      // Release does not need payment.
      _setStamp(
      orderId,
      userId,
      column: 'released_at',
      byColumn: 'released_by',
      set: true,
      auditAction: 'BULK_ORDER_RELEASED',
    );

  @override
  Future<void> archive(String orderId, {required String userId}) async {
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'faktur_archive');
      final order = await _hydrate(txn, await _orderRow(txn, orderId));
      if (order.archivedAt != null) throw Exception('This faktur is in history.');
      if (order.step != BulkOrderStep.finished) throw Exception('Give everything or send it to ቀሪ እቃ first.');
      final base = await _snapshot(txn, orderId);
      final now = DateTime.now().toIso8601String();
      await txn.update('bulk_orders', {'archived_at': now, 'archived_by': userId, 'updated_at': now}, where: 'id = ?', whereArgs: [orderId]);
      await _enqueueOrder(txn, orderId, userId, base: base);
      final info = await _labelInfo(txn, orderId);
      await _posting.audit(txn, userId, 'FAKTUR_ARCHIVED',
          'Saved faktur ${_orderSentence(info)} to history.');
    });
  }

  @override
  Future<void> setRestMoved(String orderId, bool moved, {required String userId}) async {
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'faktur_rest_moved');
      final row = await _orderRow(txn, orderId);
      if (row['archived_at'] != null) throw Exception('This faktur is in history.');
      final before = await _hydrate(txn, row);
      final base = await _snapshot(txn, orderId);
      final now = DateTime.now().toIso8601String();
      await txn.update('bulk_orders', {'rest_moved_at': moved ? now : null, 'rest_moved_by': moved ? userId : null, 'updated_at': now}, where: 'id = ?', whereArgs: [orderId]);
      await _enqueueOrder(txn, orderId, userId, base: base);
      final info = await _labelInfo(txn, orderId);
      final loggedBalance = moved
          ? before.balance
          : (await _hydrate(txn, await _orderRow(txn, orderId))).balance;
      await _posting.audit(txn, userId, moved ? 'FAKTUR_REST_MOVED' : 'FAKTUR_REST_UNDONE',
          '${moved ? 'Moved' : 'Restored'} rest on faktur ${_orderSentence(info)}: ${MoneyUtils.formatBr(loggedBalance)}.');
    });
  }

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
    if (isReturn && order.archivedAt != null) {
      throw Exception('This faktur is in history.');
    }
    final now = DateTime.now();
    final iso = now.toIso8601String();
    final takeId = _uuid.v4();

    if (!isReturn) {
      final lineLater = BulkOrderMath.isLeftForPickup(line, order.takes);
      await requireFeature(txn, userId, feature: 'bulk_orders_take', aliases: lineLater ? ['pickups'] : const []);
      // A TAKE is allowed when the order is released, OR when the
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
      await requireAction(txn, userId, 'give_undo');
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

    // Takes and returns move NO stock — stock left at create through
    // the reserve operation. Only record the handover.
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
    await _posting.audit(
      txn,
      userId,
      isReturn ? 'BULK_ORDER_RETURN' : 'BULK_ORDER_TAKE',
      '${isReturn ? 'Returned' : 'Took'} $takeQty of '
      '${line.productNameSnapshot} on faktur '
      '${_orderSentence(takeInfo)}.',
    );
    await _enqueueTake(txn, takeId);
    await _recordWorkersPay(txn, order.id, userId, iso);
  }

  /// Brings the workers' pay ledger to what the faktur's lines are worth: the
  /// full workers' price once the faktur is finished, less what is refunded
  /// before it is taken. Rows of the old rule (one per Give) count as
  /// recorded. Mirrors the server's `pos_faktur_workers_pay`; queued after the
  /// change itself, so the cloud can answer a row it did not write with zero.
  Future<void> _recordWorkersPay(
    DatabaseExecutor txn,
    String orderId,
    String userId,
    String iso,
  ) async {
    final order = await _hydrate(txn, await _orderRow(txn, orderId));
    final lineOf = {
      for (final l in order.lines) l.id: l.id,
      for (final t in order.takes) t.id: t.lineId,
    };
    final recorded = <String, int>{};
    final ids = <String>{};
    for (final row in await txn.rawQuery(
      'SELECT id, source_id, amount_minor_units FROM workers_pay_entries '
      "WHERE kind IN ('BULK_LOAD', 'BULK_RETURN') AND source_id IN "
      '(SELECT id FROM bulk_order_lines WHERE order_id = ? '
      'UNION ALL SELECT id FROM bulk_order_takes WHERE order_id = ?)',
      [orderId, orderId],
    )) {
      final line = lineOf[row['source_id']]!;
      recorded[line] = (recorded[line] ?? 0) + _int(row['amount_minor_units']);
      ids.add(row['id'] as String);
    }
    for (final line in order.lines) {
      final due = BulkOrderMath.workersPayDue(
        order,
        line,
        recorded[line.id] ?? 0,
      );
      if (due == 0) continue;
      var n = 0;
      while (ids.contains('wp:faktur:${line.id}:$n')) {
        n++;
      }
      final entry = {
        'id': 'wp:faktur:${line.id}:$n',
        'kind': due > 0 ? 'BULK_LOAD' : 'BULK_RETURN',
        'source_id': line.id,
        'amount_minor_units': due,
        'note':
            '${due > 0 ? '' : 'Refund '}${order.numberLabel} · '
            '${line.productNameSnapshot}',
        'created_by': userId,
        'created_at': iso,
      };
      await txn.insert('workers_pay_entries', entry);
      await SyncOutbox.upsert(
        txn,
        entityType: SyncEntities.workersPayEntry,
        entityId: entry['id'] as String,
        payload: {'workers_pay_entry': entry},
      );
    }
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

  /// One payment row with its allocation and outbox entry. A note on the
  /// faktur: it never moves the drawer. Used by [payFaktur].
  Future<String> _insertPaymentRow(
    DatabaseExecutor txn, {
    required BulkOrder order,
    required String method,
    required String? bankName,
    required int amount,
    String? groupId,
    required String userId,
  }) async {
    final alloc = BulkOrderMath.allocate(amount, order.totals);
    final paymentId = _uuid.v4();
    await txn.insert('bulk_order_payments', {
      'id': paymentId,
      'order_id': order.id,
      'kind': 'PAYMENT',
      'method': method,
      'bank_name': method == 'BANK' ? bankName : null,
      'amount_minor_units': amount,
      'items_part_minor_units': alloc.itemsPart,
      'workers_part_minor_units': alloc.workersPart,
      'group_id': groupId,
      'created_by': userId,
      'created_at': DateTime.now().toIso8601String(),
    });
    await _enqueuePayment(txn, paymentId);
    return paymentId;
  }

  // -------------------------------------------------------------------
  // Cancel lines / whole order
  // -------------------------------------------------------------------

  @override
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await _shifts.keepDrawer(txn, () async {
        if (quantitiesMilliunits == null) {
          await requireAction(txn, userId, 'faktur_cancel');
        }
        final order = await _hydrate(txn, await _orderRow(txn, orderId));
        final base = await _snapshot(txn, orderId);
        if (order.status != 'OPEN') {
          throw Exception('Only an open order can be cancelled.');
        }
        if (order.archivedAt != null && (quantitiesMilliunits == null || order.lines.any((l) =>
            (quantitiesMilliunits[l.id] ?? 0) > 0 && !BulkOrderMath.isLeftForPickup(l, order.takes)))) {
          throw Exception('This faktur is in history.');
        }
        if (quantitiesMilliunits != null && order.lines.any((l) =>
            (quantitiesMilliunits[l.id] ?? 0) > 0 && !BulkOrderMath.isLeftForPickup(l, order.takes))) {
          await requireAction(txn, userId, 'faktur_cancel');
        } else if (quantitiesMilliunits != null) {
          // Goods left for later: the bulk_orders tick still does, unless the
          // person has their own answer for the refund.
          final actor = await rightsUser(txn, userId);
          if (actor != null &&
              (!actor.can('bulk_orders') ||
                  actor.permissions.contains('pickup_refund:ask') ||
                  actor.permissions.contains('pickup_refund:no'))) {
            await requireAction(txn, userId, 'pickup_refund');
          }
        }
        final before = BulkOrderMath.reservedByProduct(order);
        final now = DateTime.now();
        final iso = now.toIso8601String();
        final groupId = _uuid.v4();
        final cancelRows = <Map<String, Object?>>[];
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
          cancelRows.add({
            'id': _uuid.v4(),
            'order_id': orderId,
            'line_id': line.id,
            'group_id': groupId,
            'quantity_milliunits': qty,
            'was_pickup': BulkOrderMath.isLeftForPickup(line, order.takes) ? 1 : 0,
            'refund_method': refundMethod ?? '',
            'created_by': userId,
            'created_at': iso,
          });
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

        // Queued before its refund: a push may end between the two rows, and the
        // server accepts a cashier's refund only after the cancelled goods.
        await _enqueueOrder(txn, orderId, userId, base: base);
        for (final row in cancelRows) {
          await txn.insert('bulk_order_cancels', row);
          await _enqueueCancel(txn, row['id'] as String);
        }
        await _recordWorkersPay(txn, orderId, userId, iso);
        final after = await _hydrate(txn, await _orderRow(txn, orderId));
        final value = order.grandTotal - after.grandTotal;
        final paid = order.totals.paid;
        // ቀሪ እቃ goods are sold already, whether or not the payment was marked:
        // their whole value goes back. Other goods give back what was paid.
        final rest = quantitiesMilliunits != null &&
            order.lines.every((l) => (quantitiesMilliunits[l.id] ?? 0) <= 0 ||
                BulkOrderMath.isLeftForPickup(l, order.takes));
        if ((paid > 0 || rest) && value > 0) {
          if (refundMethod == null) throw Exception('Choose how to give the money back.');
          if (refundMethod == 'REST' && value > order.balance) {
            throw Exception('Only ${MoneyUtils.formatBr(order.balance)} is unpaid. Give the money back by cash or bank.');
          }
          if (refundMethod != 'REST') {
            if (refundMethod == 'LOAN') throw Exception('Choose how to give the money back.');
            final fromPaid = value < paid ? value : paid;
            await _writeRefund(txn, order: after, way: RefundWay(refundMethod, cashMinor: refundCashMinor, bankName: bankName),
                amount: rest ? value : fromPaid, fromPaid: fromPaid, userId: userId,
                groupId: groupId);
          }
        }
        final cancelInfo = await _labelInfo(txn, orderId);
        await _posting.audit(
          txn,
          userId,
          'BULK_ORDER_CANCELLED',
          'Cancelled lines on faktur ${_orderSentence(cancelInfo)}.',
        );
        await _applyReserveDelta(
          txn,
          orderId: orderId,
          before: before,
          userId: userId,
        );
      });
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
    for (final order in await _hydrateAll(_db, rows)) {
      final totals = order.totals;
      itemsTotal += totals.itemsTotal;
      workersPaid += totals.workersPaid;
      // Money left on a faktur in history is a note, not money owed.
      if (order.archivedAt == null) unpaid += totals.balance;
      reportRows.add(
        BulkOrderReportRow(
          order: order,
          itemsTotalMinorUnits: totals.itemsTotal,
          workersTotalMinorUnits: totals.workersTotal,
          paidMinorUnits: totals.paid,
          balanceMinorUnits: totals.balance,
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
