import 'dart:math' show min;

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'sqflite_sale_repository.dart';
import 'stock_posting.dart';
import 'reopen_stores.dart';
import 'sale_stock_quantity.dart';
import 'sqflite_shift_repository.dart';

/// SQLite implementation of the collect-later ledger.
///
/// Every write runs append-only: a correction is another PICKUP/CANCEL row.
/// Stock already left the till at sale time, so a PICKUP moves no stock; a
/// CANCEL posts an ADJUSTMENT_IN at the line's frozen cost and refunds the
/// customer by the method the owner chose.
class SqflitePickupRepository implements PickupRepository {
  static const _uuid = Uuid();
  final Database _db;
  final SqfliteShiftRepository _shifts;
  final StockPosting _posting = StockPosting();

  SqflitePickupRepository(this._db) : _shifts = SqfliteShiftRepository(_db);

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

  /// The shop's one open drawer, whoever opened it, as for a sale.
  Future<Map<String, Object?>> _openShift(DatabaseExecutor txn) async {
    final rows = await txn.query(
      'shifts',
      where: "status = 'OPEN'",
      limit: 1,
    );
    if (rows.isEmpty) {
      throw Exception('Open a shift first: the refund comes from the drawer.');
    }
    return rows.first;
  }

  Future<String> _stockUnit(Object? productId) async {
    final rows = await _db.query(
      'products',
      where: 'id = ?',
      whereArgs: [productId],
    );
    return rows.isEmpty ? '' : Product.fromMap(rows.first).stockUnit;
  }

  int _int(Object? value) => (value as num?)?.toInt() ?? 0;

  Future<Map<String, int>> _pickupTotals(
    DatabaseExecutor txn,
    String saleId,
  ) async {
    final rows = await txn.rawQuery(
      '''
      SELECT sale_item_id,
        CASE WHEN kind = 'UNDO_PICKUP' THEN 'PICKUP' ELSE kind END AS kind,
        SUM(CASE WHEN kind = 'UNDO_PICKUP' THEN -quantity_milliunits ELSE quantity_milliunits END) AS qty
      FROM sale_pickups WHERE sale_id = ? GROUP BY sale_item_id,
        CASE WHEN kind = 'UNDO_PICKUP' THEN 'PICKUP' ELSE kind END
      ''',
      [saleId],
    );
    final totals = <String, int>{};
    for (final row in rows) {
      final key = '${row['sale_item_id']}:${row['kind']}';
      totals[key] = _int(row['qty']);
    }
    return totals;
  }

  Future<int> _atWarehouseMilliunits(
    DatabaseExecutor txn,
    String saleItemId,
  ) async {
    final rows = await txn.rawQuery(
      '''
      SELECT COALESCE(SUM(pi.pickup_milliunits - CASE WHEN pi.taken_qty >= pi.requested_qty THEN pi.pickup_milliunits ELSE pi.pickup_milliunits * pi.taken_qty / pi.requested_qty END), 0) AS qty
      FROM picklist_items pi JOIN picklists p ON p.id = pi.picklist_id
      WHERE pi.sale_item_id = ? AND pi.deleted_at IS NULL AND p.deleted_at IS NULL AND pi.pickup_milliunits > 0 AND pi.requested_qty > 0
      ''',
      [saleItemId],
    );
    return _int(rows.first['qty']);
  }

  /// What a list asks for [qty] of a sale line: the sold unit when it is a
  /// whole number of them, otherwise the smallest unit. Half a carton is never
  /// "1 carton". Same rule as the server's `pos_warehouse_ask`.
  Future<({int qty, int scale, String? unit, int total})> _warehouseAsk(
    DatabaseExecutor txn,
    Map<String, Object?> saleItem,
    int qty,
  ) async {
    final item = SaleItem.fromMap(saleItem);
    final factor = item.unitFactorMilliunits ?? 1000;
    final total =
        (item.unitPriceSnapshotMinorUnits * qty + factor ~/ 2) ~/ factor;
    final q = WarehouseQuantity.forSale(
      billedMilliunits: qty,
      unitFactorMilliunits: 1000,
      billedUnitAvailable: false,
    );
    if (qty % factor == 0) {
      final space = item.quantityText.indexOf(' ');
      return (
        qty: qty ~/ factor,
        scale: 1,
        unit: space < 0 ? null : item.quantityText.substring(space + 1).trim(),
        total: total,
      );
    }
    final products = await txn.query(
      'products',
      columns: ['unit', 'pack_units_json'],
      where: 'id = ?',
      whereArgs: [item.productId],
      limit: 1,
    );
    final packUnits = Product.packUnitsFromJson(
      products.firstOrNull?['pack_units_json'],
    );
    return (
      qty: q.qty,
      scale: q.scale,
      unit: packUnits.lastOrNull?.unit ??
          products.firstOrNull?['unit'] as String?,
      total: total,
    );
  }

  /// Takes [extra] milliunits out of the untaken warehouse picklist
  /// lines for [saleItemId] inside the caller's transaction, so cancelling
  /// (or swapping) quantity already sent to the warehouse reduces that
  /// picklist line atomically with the CANCEL row. A line that reaches zero
  /// is tombstoned; both the line and its header are re-enqueued for sync.
  Future<void> _releaseAtWarehouse(
    DatabaseExecutor txn,
    String saleItemId,
    int extra,
    DateTime now,
  ) async {
    if (extra <= 0) return;
    final rows = await txn.rawQuery(
      '''
      SELECT pi.id, pi.picklist_id, pi.pickup_milliunits, pi.taken_qty,
             pi.requested_qty, pi.qty_scale, pi.pickup_milliunits
               - pi.pickup_milliunits * pi.taken_qty / pi.requested_qty
               AS untaken
      FROM picklist_items pi
      JOIN picklists p ON p.id = pi.picklist_id
      WHERE pi.sale_item_id = ? AND pi.deleted_at IS NULL
        AND p.deleted_at IS NULL AND pi.taken_qty < pi.requested_qty
        AND pi.pickup_milliunits > 0
      ORDER BY pi.taken_qty > 0, pi.updated_at ASC, pi.id ASC
      ''',
      [saleItemId],
    );
    final saleItem = (await txn.query(
      'sale_items',
      where: 'id = ?',
      whereArgs: [saleItemId],
      limit: 1,
    )).single;
    var left = extra;
    final nowText = now.toIso8601String();
    for (final row in rows) {
      if (left <= 0) break;
      final id = row['id'] as String;
      final picklistId = row['picklist_id'] as String;
      final untaken = _int(row['untaken']);
      final given = _int(row['taken_qty']);
      final take = untaken < left ? untaken : left;
      // What was given must stay what it is, so a list that was partly given
      // gets smaller by whole pieces of it only. Thousandths hold a part
      // amount that whole units can't: promote the row to scale 1000 first.
      final sent = _int(row['pickup_milliunits']);
      var requested = _int(row['requested_qty']);
      var givenStored = given;
      var scale = _int(row['qty_scale'] ?? 1);
      if (given > 0 && take < untaken && take * requested % sent != 0) {
        if (scale == 1) {
          requested *= 1000;
          givenStored *= 1000;
          scale = 1000;
        }
        if (take * requested % sent != 0) continue;
      }
      final remain = sent - take;
      final ask = await _warehouseAsk(txn, saleItem, remain);
      await txn.update(
        'picklist_items',
        {
          'pickup_milliunits': remain,
          'line_total_minor_units': ask.total,
          if (given > 0) ...{
            'requested_qty': take == untaken
                ? givenStored
                : requested - take * requested ~/ sent,
            'taken_qty': givenStored,
            'qty_scale': scale,
          } else if (remain > 0) ...{
            'requested_qty': ask.qty,
            'qty_scale': ask.scale,
            'unit': ask.unit,
          } else
            'deleted_at': nowText,
          'updated_at': nowText,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      final updated = await txn.query(
        'picklist_items',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (updated.isNotEmpty) {
        await SyncOutbox.upsertRow(
          txn,
          entityType: SyncEntities.picklistItem,
          entityId: id,
          row: updated.first,
        );
      }
      final live = await txn.query(
        'picklist_items',
        columns: ['requested_qty', 'taken_qty'],
        where: 'picklist_id = ? AND deleted_at IS NULL',
        whereArgs: [picklistId],
      );
      await txn.update(
        'picklists',
        {
          'updated_at': nowText,
          if (live.isEmpty)
            'deleted_at': nowText
          else if (live.every(
            (i) => _int(i['taken_qty']) >= _int(i['requested_qty']),
          ))
            'status': Picklist.statusCompleted,
        },
        where: 'id = ?',
        whereArgs: [picklistId],
      );
      final header = await txn.query(
        'picklists',
        where: 'id = ?',
        whereArgs: [picklistId],
        limit: 1,
      );
      if (header.isNotEmpty) {
        await SyncOutbox.upsertRow(
          txn,
          entityType: SyncEntities.picklist,
          entityId: picklistId,
          row: header.first,
        );
      }
      left -= take;
    }
    if (left > 0) {
      throw Exception('Cancellation exceeds the waiting quantity.');
    }
  }

  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) =>
      _loadOrders(search: search, done: false);

  @override
  Future<List<WaitingPickupOrder>> listDone({String? search, DateTime? from}) =>
      _loadOrders(search: search, done: true, from: from);

  /// Shared loader behind [listWaiting] and [listDone]. Waiting
  /// keeps only sales with at least one line still waiting; Done keeps the
  /// fully resolved collect-later sales since [from] (default: the last 30
  /// days) and reports every
  /// line's final split.
  Future<List<WaitingPickupOrder>> _loadOrders({
    String? search,
    required bool done,
    DateTime? from,
  }) async {
    final term = search?.trim().toLowerCase() ?? '';
    final cutoff = from ?? DateTime.now().subtract(const Duration(days: 30));
    final sales = await _db.query(
      'sales',
      // Three years hold thousands of these sales; only a few still wait.
      where: "collect_later = 1 AND status = 'COMPLETED' AND "
          "${done ? 'created_at >= ?' : """EXISTS (
            SELECT 1 FROM sale_items i WHERE i.sale_id = sales.id
               AND (i.billing_quantity_milliunits
                    * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000
                   > (SELECT COALESCE(SUM(CASE WHEN p.kind = 'UNDO_PICKUP' THEN -p.quantity_milliunits ELSE p.quantity_milliunits END), 0)
                        FROM sale_pickups p WHERE p.sale_item_id = i.id))"""}",
      whereArgs: [if (done) cutoff.toIso8601String()],
      orderBy: 'created_at DESC',
    );
    final result = <WaitingPickupOrder>[];
    for (final sale in sales) {
      final saleId = sale['id'] as String;
      final customer = (sale['customer_name'] as String?)?.trim();
      final receipt = sale['receipt_number'] as String;
      if (term.isNotEmpty &&
          !(customer ?? '').toLowerCase().contains(term) &&
          !receipt.toLowerCase().contains(term)) {
        continue;
      }
      String? phone;
      final customerId = sale['customer_id'] as String?;
      if (customerId != null && customerId.isNotEmpty) {
        final customerRows = await _db.query(
          'pos_customers',
          columns: ['phone'],
          where: 'id = ? AND deleted_at IS NULL',
          whereArgs: [customerId],
          limit: 1,
        );
        phone = (customerRows.firstOrNull?['phone'] as String?)?.trim();
        if (phone != null && phone.isEmpty) phone = null;
      }
      final totals = await _pickupTotals(_db, saleId);
      final items = await _db.query(
        'sale_items',
        where: 'sale_id = ?',
        whereArgs: [saleId],
        orderBy: 'rowid ASC',
      );
      // Each waiting line carries its revenue after the header-discount
      // share so the detail screen can preview the exact refund.
      // DiscountAllocation wants the shares computed over every line in
      // sale_item_id order — the same order the cancel path uses.
      final byId = [...items]
        ..sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
      final discountShares = DiscountAllocation.share(
        lineTotalsMinor: [
          for (final item in byId) _int(item['line_total_minor_units']),
        ],
        discountMinor: _int(sale['discount_minor_units']),
      );
      final revenueByItemId = <String, int>{
        for (var i = 0; i < byId.length; i++)
          byId[i]['id'] as String:
              _int(byId[i]['line_total_minor_units']) - discountShares[i],
      };
      final lines = <WaitingPickupLine>[];
      var waitingCount = 0;
      for (final item in items) {
        final itemId = item['id'] as String;
        final ordered = CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits: item['billing_quantity_milliunits'] as int?,
          unitFactorMilliunits: item['unit_factor_milliunits'] as int?,
        );
        final collected = totals['$itemId:PICKUP'] ?? 0;
        final cancelled = totals['$itemId:CANCEL'] ?? 0;
        final waiting = CollectLaterMath.waitingMilliunits(
          lineOutMilliunits: ordered,
          collectedMilliunits: collected,
          cancelledMilliunits: cancelled,
        );
        if (waiting > 0) waitingCount++;
        if (done ? waiting > 0 : waiting <= 0) continue;
        final atWarehouse = waiting <= 0 ? 0 : await _atWarehouseMilliunits(_db, itemId);
        lines.add(WaitingPickupLine(
          saleItemId: itemId,
          productId: item['product_id'] as String?,
          productName: item['product_name_snapshot'] as String,
          orderedMilliunits: ordered,
          collectedMilliunits: collected,
          cancelledMilliunits: cancelled,
          waitingMilliunits: waiting,
          atWarehouseMilliunits: atWarehouse,
          unitFactorMilliunits: item['unit_factor_milliunits'] as int?,
          stockUnit: await _stockUnit(item['product_id']),
          revenueMinorUnits: revenueByItemId[itemId] ?? 0,
        ));
      }
      // Waiting needs something still open; Done needs nothing left waiting.
      if (done ? waitingCount > 0 : lines.isEmpty) continue;
      // The sale's stock store decides the detail screen's default
      // action — the first non-null stock store across the sale's items.
      String? saleStoreId;
      for (final item in items) {
        final sid = (item['stock_store_id'] as String?)?.trim();
        if (sid != null && sid.isNotEmpty) {
          saleStoreId = sid;
          break;
        }
      }
      var fromWarehouseStore = false;
      if (saleStoreId != null) {
        final storeRows = await _db.query(
          'stores',
          columns: ['auto_picklist'],
          where: 'id = ? AND deleted_at IS NULL',
          whereArgs: [saleStoreId],
          limit: 1,
        );
        fromWarehouseStore = _int(storeRows.firstOrNull?['auto_picklist']) == 1;
      }
      final saleLoan = await _saleLoanMinorUnits(_db, sale);
      final earlierLoan = await _loanCancelRefunds(_db, saleId);
      result.add(WaitingPickupOrder(
        saleId: saleId,
        receiptNumber: receipt,
        customerName: customer ?? 'Walk-in customer',
        customerId: customerId,
        customerPhone: phone,
        saleStoreId: saleStoreId,
        saleFromWarehouseStore: fromWarehouseStore,
        saleDate: DateTime.parse(sale['created_at'] as String),
        lines: lines,
        waitingItemCount: done ? 0 : waitingCount,
        loanMinorUnits: saleLoan,
        loanAvailableMinorUnits:
            saleLoan > earlierLoan ? saleLoan - earlierLoan : 0,
      ));
    }
    return result;
  }

  @override
  Future<List<PickupHistoryRow>> listHistory({required String saleId}) async {
    final rows = await _db.rawQuery(
      '''
      SELECT sp.id, sp.sale_item_id, sp.kind, sp.quantity_milliunits,
             sp.refund_minor_units, sp.refund_method, sp.bank_name,
             sp.created_by,
             u.username AS actor_name, sp.created_at, sp.note
      FROM sale_pickups sp
      LEFT JOIN users u ON u.id = sp.created_by
      WHERE sp.sale_id = ?
      ORDER BY sp.created_at ASC, sp.id ASC
      ''',
      [saleId],
    );
    return [
      for (final row in rows)
        PickupHistoryRow(
          id: row['id'] as String,
          saleItemId: row['sale_item_id'] as String,
          kind: row['kind'] as String,
          quantityMilliunits: _int(row['quantity_milliunits']),
          refundMinorUnits: _int(row['refund_minor_units']),
          refundMethod: row['refund_method'] as String?,
          bankName: row['bank_name'] as String?,
          createdBy: row['created_by'] as String,
          actorName: row['actor_name'] as String?,
          createdAt: DateTime.parse(row['created_at'] as String),
          note: row['note'] as String?,
        ),
    ];
  }

  @override
  Future<List<PickupRefund>> listRefunds({
    required DateTime from,
    required DateTime to,
  }) async {
    // One query for the whole range, read by the day of the refund itself.
    final rows = await _db.rawQuery(
      '''
      SELECT sp.id, sp.sale_id, sp.sale_item_id, sp.quantity_milliunits,
             sp.refund_minor_units, sp.refund_method, sp.bank_name,
             sp.created_by, sp.created_at, sp.note,
             s.receipt_number, s.customer_name, s.customer_id,
             s.created_at AS sale_created_at,
             u.username AS actor_name,
             si.product_name_snapshot, si.product_id
      FROM sale_pickups sp
      JOIN sales s ON s.id = sp.sale_id
      LEFT JOIN users u ON u.id = sp.created_by
      LEFT JOIN sale_items si ON si.id = sp.sale_item_id
      WHERE sp.kind = 'CANCEL' AND sp.created_at >= ? AND sp.created_at < ?
      ORDER BY sp.created_at DESC, sp.id DESC
      ''',
      [from.toIso8601String(), to.toIso8601String()],
    );
    final groups = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      final key = '${row['sale_id']}|${row['created_at']}|${row['created_by']}';
      groups.putIfAbsent(key, () => []).add(row);
    }
    final result = <PickupRefund>[];
    for (final group in groups.values) {
      final first = group.first;
      final partAmounts = <String, int>{};
      final partDetails = <String, (String, String?)>{};
      final itemAmounts = <String, int>{};
      final itemQuantities = <String, int>{};
      final itemDetails = <String, Map<String, Object?>>{};
      var total = 0;
      for (final row in group) {
        final amount = _int(row['refund_minor_units']);
        total += amount;
        if (amount > 0) {
          final method = row['refund_method'] as String? ?? 'CASH';
          final bank = row['bank_name'] as String?;
          final key = '$method|${bank ?? ''}';
          partDetails[key] = (method, bank);
          partAmounts.update(key, (value) => value + amount, ifAbsent: () => amount);
        }
        final qty = _int(row['quantity_milliunits']);
        final itemId = row['sale_item_id'] as String;
        itemQuantities.update(itemId, (value) => value + qty, ifAbsent: () => qty);
        itemAmounts.update(itemId, (value) => value + amount, ifAbsent: () => amount);
        itemDetails[itemId] = row;
      }
      final parts = partAmounts.entries.map((entry) {
        final detail = partDetails[entry.key]!;
        return PickupRefundPart(method: detail.$1, bankName: detail.$2,
            amountMinorUnits: entry.value);
      }).toList();
      final lines = <PickupRefundLine>[];
      for (final itemId in itemQuantities.keys) {
        final qty = itemQuantities[itemId]!;
        if (qty <= 0) continue;
        final row = itemDetails[itemId]!;
        final productId = row['product_id'] as String?;
        lines.add(PickupRefundLine(saleItemId: itemId,
            productName: row['product_name_snapshot'] as String? ?? '',
            stockUnit: productId == null ? '' : await _stockUnit(productId),
            quantityMilliunits: qty, amountMinorUnits: itemAmounts[itemId]!));
      }
      // One order of the parts for every device: cash, bank, loan.
      int rank(String m) => m == 'CASH' ? 0 : (m == 'BANK' ? 1 : 2);
      parts.sort((a, b) => rank(a.method).compareTo(rank(b.method)) != 0
          ? rank(a.method).compareTo(rank(b.method))
          : (a.bankName ?? '').compareTo(b.bankName ?? ''));
      final customer = (first['customer_name'] as String?)?.trim();
      result.add(PickupRefund(
        id: first['id'] as String,
        saleId: first['sale_id'] as String,
        receiptNumber: first['receipt_number'] as String,
        customerName:
            (customer == null || customer.isEmpty) ? 'Walk-in customer' : customer,
        customerId: first['customer_id'] as String?,
        saleDate: DateTime.parse(first['sale_created_at'] as String),
        createdAt: DateTime.parse(first['created_at'] as String),
        createdBy: first['created_by'] as String,
        actorName: first['actor_name'] as String?,
        note: first['note'] as String?,
        refundMinorUnits: total,
        parts: parts,
        lines: lines,
      ));
    }
    return result;
  }

  @override
  Future<List<PickupRefund>> listFakturRefunds({
    required DateTime from,
    required DateTime to,
    String? orderId,
  }) async {
    final cancelRows = await _db.rawQuery(
      '''
      SELECT bc.id, bc.order_id, bc.line_id, bc.group_id,
             bc.quantity_milliunits, bc.was_pickup, bc.refund_method,
             bc.created_by, bc.created_at,
             bo.order_no, bo.customer_id, bo.created_by AS order_created_by,
             u.username AS actor_name,
             bl.product_name_snapshot, bl.product_id
      FROM bulk_order_cancels bc
      JOIN bulk_orders bo ON bo.id = bc.order_id
      LEFT JOIN bulk_order_lines bl ON bl.id = bc.line_id
      LEFT JOIN users u ON u.id = bc.created_by
      WHERE bc.created_at >= ? AND bc.created_at < ?
        AND (? IS NULL OR bc.order_id = ?)
      ORDER BY bc.created_at DESC, bc.id DESC
      ''',
      [from.toIso8601String(), to.toIso8601String(), orderId, orderId],
    );
    final groups = <String, List<Map<String, Object?>>>{};
    for (final row in cancelRows) {
      groups.putIfAbsent(row['group_id'] as String, () => []).add(row);
    }
    final result = <PickupRefund>[];
    for (final entry in groups.entries) {
      final groupId = entry.key;
      final group = entry.value;
      final pickupRows = group.where((r) => _int(r['was_pickup']) == 1).toList();
      if (pickupRows.isEmpty) continue;
      final first = pickupRows.first;
      final payRows = await _db.rawQuery(
        '''
        SELECT method, bank_name, amount_minor_units, created_at, created_by
        FROM bulk_order_payments
        WHERE kind = 'REFUND' AND group_id = ?
        ''',
        [groupId],
      );
      final partAmounts = <String, int>{};
      final partDetails = <String, (String, String?)>{};
      var total = 0;
      for (final pay in payRows) {
        final amount = _int(pay['amount_minor_units']);
        if (amount <= 0) continue;
        total += amount;
        final method = pay['method'] as String? ?? 'CASH';
        final bank = pay['bank_name'] as String?;
        final key = '$method|${bank ?? ''}';
        partDetails[key] = (method, bank);
        partAmounts.update(key, (value) => value + amount, ifAbsent: () => amount);
      }
      final parts = partAmounts.entries.map((e) {
        final detail = partDetails[e.key]!;
        return PickupRefundPart(
            method: detail.$1, bankName: detail.$2, amountMinorUnits: e.value);
      }).toList();
      int rank(String m) => m == 'CASH' ? 0 : (m == 'BANK' ? 1 : 2);
      parts.sort((a, b) => rank(a.method).compareTo(rank(b.method)) != 0
          ? rank(a.method).compareTo(rank(b.method))
          : (a.bankName ?? '').compareTo(b.bankName ?? ''));
      pickupRows.sort((a, b) => (a['line_id'] as String).compareTo(b['line_id'] as String));
      final lines = <PickupRefundLine>[];
      for (final row in pickupRows) {
        final productId = row['product_id'] as String?;
        lines.add(PickupRefundLine(
          saleItemId: row['line_id'] as String,
          productName: row['product_name_snapshot'] as String? ?? '',
          stockUnit: productId == null ? '' : await _stockUnit(productId),
          quantityMilliunits: _int(row['quantity_milliunits']),
          amountMinorUnits: 0,
        ));
      }
      final chosen = (first['refund_method'] as String?) ?? '';
      final note = total > 0
          ? null
          : (chosen == 'REST' ? 'Taken off the unpaid rest' : 'No money back');
      final no = (first['order_no'] as num?)?.toInt();
      final receipt = no != null ? 'F-${no.toString().padLeft(5, '0')}' : '';
      final customer = await _fakturCustomerName(first['customer_id'] as String?);
      result.add(PickupRefund(
        id: 'faktur:$groupId',
        saleId: first['order_id'] as String,
        receiptNumber: receipt,
        customerName: customer,
        customerId: first['customer_id'] as String?,
        saleDate: DateTime.parse(first['created_at'] as String),
        createdAt: DateTime.parse(first['created_at'] as String),
        createdBy: first['created_by'] as String,
        actorName: first['actor_name'] as String?,
        note: note,
        refundMinorUnits: total,
        parts: parts,
        lines: lines,
        isFaktur: true,
      ));
    }
    // Old REFUND payments without a group_id, on a faktur with a LATER take.
    final oldRows = await _db.rawQuery(
      '''
      SELECT bp.id, bp.order_id, bp.method, bp.bank_name,
             bp.amount_minor_units, bp.created_by, bp.created_at,
             bo.order_no, bo.customer_id, u.username AS actor_name
      FROM bulk_order_payments bp
      JOIN bulk_orders bo ON bo.id = bp.order_id
      LEFT JOIN users u ON u.id = bp.created_by
      WHERE bp.kind = 'REFUND' AND (bp.group_id IS NULL OR bp.group_id = '')
        AND bp.created_at >= ? AND bp.created_at < ?
        AND (? IS NULL OR bp.order_id = ?)
        AND EXISTS (
          SELECT 1 FROM bulk_order_takes t
          JOIN bulk_order_lines l ON l.id = t.line_id
          WHERE t.order_id = bp.order_id AND t.kind = 'LATER'
        )
      ORDER BY bp.created_at DESC, bp.id DESC
      ''',
      [from.toIso8601String(), to.toIso8601String(), orderId, orderId],
    );
    for (final row in oldRows) {
      final amount = _int(row['amount_minor_units']);
      if (amount <= 0) continue;
      final method = row['method'] as String? ?? 'CASH';
      final bank = row['bank_name'] as String?;
      final no = (row['order_no'] as num?)?.toInt();
      final receipt = no != null ? 'F-${no.toString().padLeft(5, '0')}' : '';
      final customer = await _fakturCustomerName(row['customer_id'] as String?);
      result.add(PickupRefund(
        id: 'faktur-old:${row['id']}',
        saleId: row['order_id'] as String,
        receiptNumber: receipt,
        customerName: customer,
        customerId: row['customer_id'] as String?,
        saleDate: DateTime.parse(row['created_at'] as String),
        createdAt: DateTime.parse(row['created_at'] as String),
        createdBy: row['created_by'] as String,
        actorName: row['actor_name'] as String?,
        note: 'Items were not recorded then',
        refundMinorUnits: amount,
        parts: [PickupRefundPart(method: method, bankName: bank, amountMinorUnits: amount)],
        isFaktur: true,
      ));
    }
    result.sort((a, b) => b.createdAt.compareTo(a.createdAt) != 0
        ? b.createdAt.compareTo(a.createdAt)
        : b.id.compareTo(a.id));
    return result;
  }

  Future<String> _fakturCustomerName(String? customerId) async {
    if (customerId == null) return 'Walk-in customer';
    final rows = await _db.query(
      'pos_customers',
      columns: ['name'],
      where: 'id = ?',
      whereArgs: [customerId],
      limit: 1,
    );
    final name = rows.isEmpty ? '' : (rows.first['name'] as String? ?? '');
    return name.trim().isEmpty ? customerId : name.trim();
  }

  /// [firstId] and [lines] tell the cloud which cancellations belong together:
  /// they are accepted or refused as one.
  Future<void> _enqueuePickup(
    Transaction txn,
    String pickupId,
    String userId, {
    String? firstId,
    List<Map<String, Object?>>? lines,
  }) async {
    final rows = await txn.query(
      'sale_pickups',
      where: 'id = ?',
      whereArgs: [pickupId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(txn, entityType: SyncEntities.salePickup, entityId: pickupId,
      payload: {
        'actor_id': userId,
        'sale_pickup': SyncOutbox.timestampsToUtc(rows.first),
        'first_id': ?firstId,
        'lines': ?lines,
      });
  }

  @override
  Future<void> recordPickup({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String userId,
  }) async {
    await requireFeature(_db, userId, feature: 'pickups');
    await _db.transaction((txn) async {
      final sale = await txn.query(
        'sales',
        where: "id = ? AND collect_later = 1 AND status = 'COMPLETED'",
        whereArgs: [saleId],
        limit: 1,
      );
      if (sale.isEmpty) throw Exception('Waiting sale not found.');
      final totals = await _pickupTotals(txn, saleId);
      final items = await txn.query(
        'sale_items',
        where: 'sale_id = ?',
        whereArgs: [saleId],
      );
      final byId = {for (final item in items) item['id'] as String: item};
      final now = DateTime.now();
      for (final entry in quantitiesMilliunits.entries) {
        final item = byId[entry.key];
        if (item == null) throw Exception('Sale line not found.');
        // The API speaks the line's smallest unit — the same unit
        // listWaiting reports and sale_pickups stores.
        final qtySmallest = entry.value;
        if (qtySmallest <= 0) {
          throw Exception('Pickup quantity must be positive.');
        }
        final ordered = CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits: item['billing_quantity_milliunits'] as int?,
          unitFactorMilliunits: item['unit_factor_milliunits'] as int?,
        );
        final used = (totals['${entry.key}:PICKUP'] ?? 0) +
            (totals['${entry.key}:CANCEL'] ?? 0);
        final waiting = CollectLaterMath.waitingMilliunits(
          lineOutMilliunits: ordered,
          collectedMilliunits: used,
          cancelledMilliunits: 0,
        );
        final atWarehouse = await _atWarehouseMilliunits(txn, entry.key);
        final free = waiting - atWarehouse;
        if (qtySmallest > (free > 0 ? free : 0)) {
          throw Exception('Pickup exceeds the waiting quantity.');
        }
        final pickupId = _uuid.v4();
        await txn.insert('sale_pickups', SalePickup(
          id: pickupId,
          saleId: saleId,
          saleItemId: entry.key,
          kind: 'PICKUP',
          quantityMilliunits: qtySmallest,
          createdBy: userId,
          createdAt: now,
        ).toMap());
        await _enqueuePickup(txn, pickupId, userId);
      }
      await _posting.audit(
        txn,
        userId,
        'PICKUP_RECORDED',
        'Recorded ${quantitiesMilliunits.length} pickup line(s) for sale $saleId.',
      );
    });
  }

  /// The loan part of one sale: its LOAN tender rows when the split is
  /// recorded, otherwise the whole total for a legacy LOAN sale.
  static Future<int> _saleLoanMinorUnits(
    DatabaseExecutor txn,
    Map<String, Object?> sale,
  ) async {
    final payments = await txn.query(
      'sale_payments',
      columns: ['amount_minor_units'],
      where: "sale_id = ? AND method = 'LOAN'",
      whereArgs: [sale['id']],
    );
    if (payments.isNotEmpty) {
      return payments.fold<int>(
        0,
        (sum, row) => sum + ((row['amount_minor_units'] as num?)?.toInt() ?? 0),
      );
    }
    return sale['payment_method'] == 'LOAN'
        ? ((sale['total_minor_units'] as num?)?.toInt() ?? 0)
        : 0;
  }

  /// What this sale's earlier LOAN CANCEL rows already credited.
  Future<int> _loanCancelRefunds(
    DatabaseExecutor txn,
    String saleId,
  ) async {
    final rows = await txn.rawQuery(
      "SELECT COALESCE(SUM(refund_minor_units), 0) AS credited "
      "FROM sale_pickups WHERE sale_id = ? AND kind = 'CANCEL' "
      "AND refund_method = 'LOAN'",
      [saleId],
    );
    return _int(rows.first['credited']);
  }

  Future<int> _cancelInTransaction(
    Transaction txn, {
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required String refundMethod,
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
    String? note,
  }) async {
    await requireFeature(txn, userId, feature: 'pickups');
    final way = RefundWay(
      refundMethod,
      cashMinor: refundCashMinor,
      bankName: bankName,
    )..check();
    final saleRows = await txn.query(
      'sales',
      where: "id = ? AND collect_later = 1 AND status = 'COMPLETED'",
      whereArgs: [saleId],
      limit: 1,
    );
    if (saleRows.isEmpty) throw Exception('Waiting sale not found.');
    final sale = saleRows.first;
    await reopenStoresOfSale(txn, saleId, userId);
    final items = await txn.query(
      'sale_items',
      where: 'sale_id = ?',
      whereArgs: [saleId],
      orderBy: 'id ASC',
    );
    if (items.isEmpty) return 0;
    final discount = _int(sale['discount_minor_units']);
    final discountShares = DiscountAllocation.share(
      lineTotalsMinor: [for (final item in items) _int(item['line_total_minor_units'])],
      discountMinor: discount,
    );
    final totals = await _pickupTotals(txn, saleId);

    final selected = <Map<String, dynamic>>[];
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final itemId = item['id'] as String;
      final billedQty = cancelMilliunits[itemId] ?? 0;
      if (billedQty <= 0) continue;
      // The API speaks the line's smallest unit — the same unit listWaiting
      // reports and sale_pickups stores.
      final qty = billedQty;
      if (qty <= 0) continue;
      final ordered = CollectLaterMath.lineOutMilliunits(
        billingQuantityMilliunits: item['billing_quantity_milliunits'] as int?,
        unitFactorMilliunits: item['unit_factor_milliunits'] as int?,
      );
      final used = (totals['$itemId:PICKUP'] ?? 0) +
          (totals['$itemId:CANCEL'] ?? 0);
      final waiting = CollectLaterMath.waitingMilliunits(
        lineOutMilliunits: ordered,
        collectedMilliunits: used,
        cancelledMilliunits: 0,
      );
      final atWarehouse = await _atWarehouseMilliunits(txn, itemId);
      final free = waiting - atWarehouse;
      // The dialog allows up to the whole waiting quantity. Anything
      // above the free part is taken out of the untaken warehouse list.
      if (qty > waiting) {
        throw Exception('Cancellation exceeds the waiting quantity.');
      }
      final freeQty = free > 0 ? free : 0;
      final fromWarehouse = qty > freeQty ? qty - freeQty : 0;
      final revenue = _int(item['line_total_minor_units']) - discountShares[i];
      selected.add({
        'item': item,
        'itemId': itemId,
        'qty': qty,
        'revenue': revenue,
        'ordered': ordered,
        'fromWarehouse': fromWarehouse,
      });
    }
    if (selected.isEmpty) return 0;

    // refund_minor_units always equals the cancelled quantity's
    // revenue share — no clamping. The shares are exact rationals split by
    // largest remainder across the lines of this one call.
    final shares = CollectLaterMath.cancelRefundShares([
      for (final row in selected)
        (
          revenueMinor: row['revenue'] as int,
          qtyMilliunits: row['qty'] as int,
          orderedMilliunits: row['ordered'] as int,
        ),
    ]);
    for (var i = 0; i < selected.length; i++) {
      selected[i]['refund'] = shares[i];
    }
    final totalRefund = shares.fold<int>(0, (a, b) => a + b);

    // The drawer/bank/debt leg is validated BEFORE any row is written, so a
    // refused method leaves nothing behind (the transaction would roll back
    // anyway, but failing fast keeps the error message precise).
    final cashTotal = way.split(totalRefund).cash;
    final cashShiftId = cashTotal > 0
        ? (await _openShift(txn))['id'] as String
        : null;
    // A bank refund is recorded against the shift that collected the sale's
    // bank tender, so the shift's bank takings net out.
    final bankShiftId = sale['shift_id'] as String?;
    if (refundMethod == 'LOAN') {
      // A LOAN cancel credits the customer's debt — it pays nothing
      // back and writes no credit_repayments row. It is refused when the
      // credit would exceed this sale's remaining loan headroom.
      final customerId = sale['customer_id'] as String?;
      if (customerId == null || customerId.isEmpty) {
        throw Exception('A loan refund needs the sale customer.');
      }
      final saleLoan = await _saleLoanMinorUnits(txn, sale);
      final earlierCancels = await _loanCancelRefunds(txn, saleId);
      final loanHeadroom = saleLoan - earlierCancels;
      if (totalRefund > loanHeadroom) {
        throw Exception(
          'The loan tender on this sale cannot cover the refund. '
          'Cancel with CASH or BANK instead.',
        );
      }


    }
    final now = DateTime.now();
    final operationId = _uuid.v4();
    final firstCancelId = _uuid.v4();
    var seq = 0;
    // The store each line's goods came from. A line that an edit added has no
    // deduction of its own; the edit took its goods.
    final storeByItem = <String, String?>{};
    for (final row in selected) {
      final itemId = row['itemId'] as String;
      final deductions = await txn.query(
        'stock_movements',
        columns: ['store_id'],
        where: "sale_id = ? AND sale_item_id = ? AND kind = 'SALE_DEDUCTION'",
        whereArgs: [saleId, itemId],
        limit: 1,
      );
      final item = row['item'] as Map<String, Object?>;
      storeByItem[itemId] = (deductions.firstOrNull ??
          (await txn.query(
            'stock_movements',
            columns: ['store_id'],
            where: '${SqfliteSaleRepository.editMovementsWhere} '
                "AND kind = 'ADJUSTMENT_OUT' AND product_id = ? "
                'AND store_id = ?',
            whereArgs: [
              saleId,
              saleId,
              item['product_id'],
              item['stock_store_id'],
            ],
            limit: 1,
          )).firstOrNull)?['store_id'] as String?;
    }
    final operationStoreId = storeByItem.values.nonNulls.firstOrNull;
    // The operation header must exist before its movements (foreign key).
    if (operationStoreId != null) {
      await txn.insert('stock_operations', {
        'id': operationId,
        'kind': 'ADJUSTMENT',
        'status': 'POSTED',
        'store_id': operationStoreId,
        'notes': 'PICKUP_CANCEL',
        'created_by': userId,
        'created_at': now.toIso8601String(),
        'posted_at': now.toIso8601String(),
        'source_kind': 'PICKUP_CANCEL',
        'source_id': firstCancelId,
      });
    }
    var cashLeft = cashTotal;
    for (final (i, row) in selected.indexed) {
      final item = row['item'] as Map<String, Object?>;
      final itemId = row['itemId'] as String;
      final qty = row['qty'] as int;
      final refund = row['refund'] as int;
      final byCash = min(cashLeft, refund);
      cashLeft -= byCash;
      final firstMethod = refundMethod != 'BOTH'
          ? refundMethod
          : byCash > 0
          ? 'CASH'
          : 'BANK';
      // The goods are in the first row; the bank part of a line that is paid
      // both ways is a row of its own without goods.
      for (final (n, part) in [
        (method: firstMethod, qty: qty, amount: byCash > 0 ? byCash : refund),
        if (byCash > 0 && refund > byCash)
          (method: 'BANK', qty: 0, amount: refund - byCash),
      ].indexed) {
        final pickupId = i == 0 && n == 0 ? firstCancelId : _uuid.v4();
        await txn.insert('sale_pickups', SalePickup(
          id: pickupId,
          saleId: saleId,
          saleItemId: itemId,
          kind: 'CANCEL',
          quantityMilliunits: part.qty,
          refundMinorUnits: part.amount,
          refundMethod: part.method,
          bankName: part.method == 'BANK' ? bankName : null,
          shiftId: switch (part.method) {
            'CASH' => cashShiftId,
            'BANK' => bankShiftId,
            _ => null,
          },
          createdBy: userId,
          createdAt: now,
          note: note,
        ).toMap());
        await _enqueuePickup(
          txn,
          pickupId,
          userId,
          firstId: firstCancelId,
          lines: [
            for (final r in selected)
              {'sale_item_id': r['itemId'], 'quantity_milliunits': r['qty']},
          ],
        );
      }
      await _releaseAtWarehouse(
        txn,
        itemId,
        row['fromWarehouse'] as int,
        now,
      );

      // Only a CANCEL moves stock — an ADJUSTMENT_IN at the line's
      // frozen cost. PICKUP_CANCEL is never stock loss in the
      // reports.
      final storeId = storeByItem[itemId];
      if (storeId == null) continue;
      final productId = item['product_id'] as String;
      final storedFactor = (item['unit_factor_milliunits'] as num?)?.toInt() ?? 1000;
      final currentFactor = await currentSaleUnitFactor(txn, item);
      final stockQty = CostMath.stockQty(qty, storedFactor, currentFactor);
      if (stockQty <= 0) continue;
      final cost = (item['unit_cost_mm'] as num?)?.toInt();
      final stock = await _posting.stockRow(txn, storeId, productId);
      await _posting.applyBalanceDelta(
        txn,
        stock: stock,
        deltaMilliunits: stockQty,
        kind: 'ADJUSTMENT_IN',
        quantityMilliunits: stockQty,
        operationId: operationId,
        seq: ++seq,
        userId: userId,
        occurredAt: now,
        inboundUnitCostMm: cost == null ? null : CostMath.scaleByRatio(cost, storedFactor, currentFactor),
      );
    }

    if (operationStoreId != null) {
      await _posting.enqueueOperation(txn, operationId);
    }

    await _posting.audit(
      txn,
      userId,
      'PICKUP_CANCEL',
      'Cancelled ${selected.length} collect-later line(s) for sale $saleId, '
      'refund ${MoneyUtils.formatBr(totalRefund)} by $refundMethod.',
    );
    return totalRefund;
  }

  @override
  Future<int> cancelRemainder({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required String refundMethod,
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
  }) =>
      _db.transaction((txn) => _shifts.keepDrawer(txn, () => _cancelInTransaction(
        txn,
        saleId: saleId,
        cancelMilliunits: cancelMilliunits,
        refundMethod: refundMethod,
        refundCashMinor: refundCashMinor,
        bankName: bankName,
        userId: userId,
      )));

  @override
  Future<SwapResult> swap({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required Sale newSale,
    required String userId,
  }) async {
    await _requireOwner(_db, userId);
    if (!newSale.collectLater) {
      throw Exception('A swap replacement must be collect-later.');
    }
    return _db.transaction((txn) async {
      return _shifts.keepDrawer(txn, () async {
        final old = await txn.query(
          'sales',
          where: "id = ? AND collect_later = 1 AND status = 'COMPLETED'",
          whereArgs: [saleId],
          limit: 1,
        );
        if (old.isEmpty) throw Exception('Waiting sale not found.');
        if (newSale.customerId != old.first['customer_id'] ||
            (newSale.customerName ?? '') !=
                (old.first['customer_name'] as String? ?? '')) {
          throw Exception('A swap must keep the same customer.');
        }
        final shift = await _openShift(txn);
        if (newSale.shiftId != shift['id']) {
          throw Exception('A swap replacement uses the caller’s open shift.');
        }
        final refund = await _cancelInTransaction(
          txn,
          saleId: saleId,
          cancelMilliunits: cancelMilliunits,
          refundMethod: 'CASH',
          userId: userId,
          note: 'SWAP:${newSale.receiptNumber}',
        );
        await SqfliteSaleRepository.saveSaleInTransaction(txn, newSale);
        await _posting.audit(
          txn,
          userId,
          'PICKUP_SWAP',
          'Swapped ${old.first['receipt_number']} -> '
          '${newSale.receiptNumber}, refund ${MoneyUtils.formatBr(refund)}.',
        );
        return SwapResult(
          refundMinor: refund,
          newSaleId: newSale.id,
          newReceiptNumber: newSale.receiptNumber,
        );
      });
    });
  }

  @override
  Future<List<PickupWarehouseStore>> listWarehouseStores() async {
    final rows = await _db.query(
      'stores',
      columns: ['id', 'name'],
      where: 'deleted_at IS NULL AND pos_direct_deduction = 1 '
          'AND auto_picklist = 1',
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return [
      for (final row in rows)
        PickupWarehouseStore(
          id: row['id'] as String,
          name: row['name'] as String,
        ),
    ];
  }

  @override
  Future<void> sendToWarehouse({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String warehouseStoreId,
    required String userId,
  }) async {
    await requireFeature(_db, userId, feature: 'pickups');
    if (quantitiesMilliunits.isEmpty) {
      throw Exception('Enter a quantity to send.');
    }
    await _db.transaction((txn) async {
      final saleRows = await txn.query(
        'sales',
        where: "id = ? AND collect_later = 1 AND status = 'COMPLETED'",
        whereArgs: [saleId],
        limit: 1,
      );
      if (saleRows.isEmpty) throw Exception('Waiting sale not found.');
      final sale = saleRows.first;
      final storeRows = await txn.query(
        'stores',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL '
            'AND pos_direct_deduction = 1 AND auto_picklist = 1',
        whereArgs: [warehouseStoreId],
        limit: 1,
      );
      if (storeRows.isEmpty) {
        throw Exception('Choose a warehouse store.');
      }
      final totals = await _pickupTotals(txn, saleId);
      final itemRows = await txn.query(
        'sale_items',
        where: 'sale_id = ?',
        whereArgs: [saleId],
      );
      final byId = {for (final item in itemRows) item['id'] as String: item};
      final now = DateTime.now();
      final nowText = now.toIso8601String();
      final picklistId = _uuid.v4();
      final pending = <Map<String, Object?>>[];
      for (final entry in quantitiesMilliunits.entries) {
        final item = byId[entry.key];
        if (item == null) throw Exception('Sale line not found.');
        final qty = entry.value;
        if (qty <= 0) throw Exception('Send quantity must be positive.');
        final ordered = CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits:
              (item['billing_quantity_milliunits'] as num?)?.toInt(),
          unitFactorMilliunits:
              (item['unit_factor_milliunits'] as num?)?.toInt(),
        );
        final used = (totals[entry.key + ':PICKUP'] ?? 0) +
            (totals[entry.key + ':CANCEL'] ?? 0);
        final waiting = CollectLaterMath.waitingMilliunits(
          lineOutMilliunits: ordered,
          collectedMilliunits: used,
          cancelledMilliunits: 0,
        );
        final atWarehouse = await _atWarehouseMilliunits(txn, entry.key);
        final free = waiting - atWarehouse;
        if (qty > (free > 0 ? free : 0)) {
          throw Exception('Send exceeds the free waiting quantity.');
        }
        final ask = await _warehouseAsk(txn, item, qty);
        pending.add({
          'id': _uuid.v4(),
          'picklist_id': picklistId,
          'sale_item_id': entry.key,
          'product_name': item['product_name_snapshot'] as String,
          'requested_qty': ask.qty,
          'qty_scale': ask.scale,
          'taken_qty': 0,
          'unit': ask.unit,
          'unit_price_minor_units': item['unit_price_snapshot_minor_units'],
          'line_total_minor_units': ask.total,
          'pickup_milliunits': qty,
          'pickup_store_id': warehouseStoreId,
          'updated_at': nowText,
          'deleted_at': null,
        });
      }
      if (pending.isEmpty) return;
      final customer = (sale['customer_name'] as String?)?.trim();
      await txn.insert('picklists', {
        'id': picklistId,
        'customer_name': (customer == null || customer.isEmpty)
            ? 'Walk-in customer'
            : customer,
        'status': Picklist.statusPending,
        'created_by': userId,
        'sale_id': saleId,
        'created_at': nowText,
        'updated_at': nowText,
        'deleted_at': null,
      });
      await SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.picklist,
        entityId: picklistId,
        row: (await txn.query(
          'picklists',
          where: 'id = ?',
          whereArgs: [picklistId],
          limit: 1,
        )).single,
      );
      for (final row in pending) {
        await txn.insert('picklist_items', row);
        final itemId = row['id'] as String;
        await SyncOutbox.upsertRow(
          txn,
          entityType: SyncEntities.picklistItem,
          entityId: itemId,
          row: (await txn.query(
            'picklist_items',
            where: 'id = ?',
            whereArgs: [itemId],
            limit: 1,
          )).single,
        );
      }
    });
  }

  @override
  Future<void> undoPickup({
    required String saleId,
    required String saleItemId,
    required int quantityMilliunits,
    required String userId,
  }) async {
    if (quantityMilliunits <= 0) {
      throw Exception('Enter a quantity above zero.');
    }
    await _db.transaction((txn) async {
      await requireOwner(txn, userId);
      final saleRows = await txn.query(
        'sales',
        columns: ['status', 'customer_name'],
        where: 'id = ?',
        whereArgs: [saleId],
        limit: 1,
      );
      if (saleRows.isEmpty) {
        throw Exception('Sale not found.');
      }
      final itemRows = await txn.query(
        'sale_items',
        columns: ['product_name_snapshot'],
        where: 'id = ? AND sale_id = ?',
        whereArgs: [saleItemId, saleId],
      );
      if (itemRows.isEmpty) throw Exception('Sale line not found.');
      if (saleRows.first['status'] == 'VOIDED') {
        throw Exception('This sale is voided.');
      }
      final pickedRows = await txn.rawQuery(
        "SELECT COALESCE(SUM(CASE kind WHEN 'PICKUP' THEN quantity_milliunits WHEN 'UNDO_PICKUP' THEN -quantity_milliunits ELSE 0 END), 0) AS qty "
        'FROM sale_pickups WHERE sale_item_id = ?',
        [saleItemId],
      );
      final picked = _int(pickedRows.first['qty']);
      final whRows = await txn.rawQuery(
        'SELECT COALESCE(SUM(pickup_milliunits * taken_qty / requested_qty), 0) AS qty '
        'FROM picklist_items WHERE sale_item_id = ? AND deleted_at IS NULL AND pickup_milliunits > 0 AND requested_qty > 0',
        [saleItemId],
      );
      final whGiven = _int(whRows.first['qty']);
      final hand = picked > whGiven ? picked - whGiven : 0;
      if (quantityMilliunits > hand) {
        if (whGiven > 0) {
          throw Exception(
            '${MoneyUtils.milliunitsToString(whGiven)} were given from the Warehouse list. Undo them there.',
          );
        }
        throw Exception(
          'Only ${MoneyUtils.milliunitsToString(hand)} can be undone.',
        );
      }
      final id = const Uuid().v4();
      final nowText = DateTime.now().toIso8601String();
      final row = <String, Object?>{
        'id': id,
        'sale_id': saleId,
        'sale_item_id': saleItemId,
        'kind': 'UNDO_PICKUP',
        'quantity_milliunits': quantityMilliunits,
        'refund_minor_units': 0,
        'refund_method': null,
        'bank_name': null,
        'shift_id': null,
        'created_by': userId,
        'created_at': nowText,
        'note': null,
      };
      await txn.insert('sale_pickups', row);
      await _enqueuePickup(txn, id, userId);
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'PICKUP_UNDONE',
        'details':
            'Undid handing over ${MoneyUtils.milliunitsToString(quantityMilliunits)} of '
            '${itemRows.single['product_name_snapshot']} to '
            '${saleRows.first['customer_name'] ?? 'the customer'}.',
        'created_at': nowText,
      });
    });
  }
}
