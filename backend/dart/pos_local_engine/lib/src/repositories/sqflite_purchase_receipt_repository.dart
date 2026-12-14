import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'stock_posting.dart';

/// SQLite [PurchaseReceiptRepository].
///
/// [postReceipt] is the single atomic boundary for goods receiving: in ONE
/// transaction it writes the receipt, its lines, a POSTED
/// `stock_operations` header of kind PURCHASE_RECEIPT, the immutable
/// PURCHASE_RECEIPT movements, the `store_inventory` balance updates, the
/// order-line `received_milliunits` projections, the recomputed PO status,
/// audit rows and the sync outbox entry. Any failure rolls everything
/// back — a receipt can never exist without its stock having moved, and
/// the receipt aggregate is the SOLE outbox owner for that posting (no
/// separate stock_operation event is enqueued).
///
/// Idempotency: callers may pass [receiptId]; a repeated post with the
/// same id returns the existing receipt. Movement ids are deterministic
/// (`{operationId}:mv:{seq}`) so cloud replay converges.
class SqflitePurchaseReceiptRepository implements PurchaseReceiptRepository {
  final Database _db;

  SqflitePurchaseReceiptRepository(this._db);

  static const _uuid = Uuid();
  final StockPosting _posting = StockPosting(_uuid);

  @override
  Future<PurchaseReceipt> postReceipt({
    required String orderId,
    required String storeId,
    required List<ReceiptLineInput> lines,
    String? destinationOverrideReason,
    String? notes,
    String? receiptId,
    required String userId,
  }) async {
    if (lines.isEmpty) {
      throw Exception('A receipt needs at least one line.');
    }
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');

      // Idempotent replay: same caller-supplied id returns the existing
      // receipt instead of double-posting stock.
      final existingId = receiptId ?? _deriveReceiptId(orderId, lines);
      final existing = await _receiptOrNull(txn, existingId);
      if (existing != null) {
        if (existing.orderId != orderId) {
          throw Exception('Receipt id belongs to a different order.');
        }
        return existing;
      }

      final order = await _requireReceivableOrder(txn, orderId);
      final overrideReason = destinationOverrideReason?.trim();
      final needsOverride = storeId != order.storeId;
      if (needsOverride &&
          (overrideReason == null || overrideReason.isEmpty)) {
        throw Exception(
          'Receiving into a different store requires an override reason.',
        );
      }
      await _posting.requireLiveStore(txn, storeId);

      // Validate every line against its order line BEFORE writing
      // anything: positive qty, outstanding headroom, same order.
      final orderLines = await _orderLines(txn, orderId);
      final byId = {for (final l in orderLines) l.id: l};
      final seen = <String>{};
      for (final input in lines) {
        if (input.quantityMilliunits <= 0) {
          throw Exception('Receipt quantities must be positive.');
        }
        if (!seen.add(input.orderLineId)) {
          throw Exception('Duplicate order line in receipt.');
        }
        final line = byId[input.orderLineId];
        if (line == null) {
          throw Exception('Order line does not belong to this order.');
        }
        if (input.quantityMilliunits > line.outstandingMilliunits) {
          throw Exception(
            'Receipt exceeds the outstanding quantity on a line.',
          );
        }
      }

      final now = DateTime.now();
      final nowIso = now.toIso8601String();
      // INV-01: write the same id the replay check above looked up, so a
      // double post without an explicit receiptId finds the first receipt
      // instead of booking the stock twice. A caller recording a genuinely
      // separate receipt with identical lines must pass its own receiptId.
      final receiptDbId = existingId;
      final operationId = 'rcpt-$receiptDbId';

      await txn.insert('purchase_receipts', {
        'id': receiptDbId,
        'order_id': orderId,
        'store_id': storeId,
        'destination_override_reason':
            needsOverride ? overrideReason : null,
        'notes': _blankToNull(notes),
        'received_by': userId,
        'received_at': nowIso,
        'created_at': nowIso,
      });

      // Stock operation header — the receipt aggregate owns it.
      await txn.insert('stock_operations', {
        'id': operationId,
        'kind': 'PURCHASE_RECEIPT',
        'status': 'POSTED',
        'store_id': storeId,
        'to_store_id': null,
        'notes': 'receipt $receiptDbId for order $orderId',
        'created_by': userId,
        'created_at': nowIso,
        'posted_at': nowIso,
      });

      var seq = 0;
      // Order/receipt quantities are quoted in each product's biggest
      // unit; stock stores smallest-unit milliunits. The pack-unit chain
      // factor is cached per product for the conversion.
      final stockFactors = <String, Future<int>>{};
      Future<int> stockFactorFor(String productId) =>
          stockFactors.putIfAbsent(productId, () async {
            final rows = await txn.query(
              'products',
              columns: ['pack_units_json'],
              where: 'id = ?',
              whereArgs: [productId],
              limit: 1,
            );
            return Product.unitFactorMilliunitsForChain(
              0,
              Product.packUnitsFromJson(
                rows.isEmpty ? null : rows.first['pack_units_json'],
              ),
            );
          });
      for (final input in lines) {
        final line = byId[input.orderLineId]!;
        final receiptLineId = _uuid.v4();
        await txn.insert('purchase_receipt_lines', {
          'id': receiptLineId,
          'receipt_id': receiptDbId,
          'order_line_id': line.id,
          'product_id': line.productId,
          'quantity_milliunits': input.quantityMilliunits,
          'unit_cost_minor_units': line.unitCostMinorUnits,
        });

        // Stock posting through the shared primitive: creates the
        // destination stock row when needed and writes the immutable
        // PURCHASE_RECEIPT movement. The conditional UPDATE also guards
        // the (impossible-for-receipts) negative case uniformly.
        final stockQty =
            (input.quantityMilliunits * (await stockFactorFor(line.productId)) +
                    500) ~/
                1000;
        final stock = await _posting.stockRowOrCreate(
          txn,
          storeId,
          line.productId,
        );
        await _posting.applyBalanceDelta(
          txn,
          stock: stock,
          deltaMilliunits: stockQty,
          kind: 'PURCHASE_RECEIPT',
          quantityMilliunits: stockQty,
          operationId: operationId,
          seq: seq++,
          userId: userId,
          occurredAt: now,
          // Receipt lines always bill the biggest unit, so the cost
          // converts through that unit's chain factor.
          inboundUnitCostMm: CostMath.costMmFromBilled(
            line.unitCostMinorUnits,
            await stockFactorFor(line.productId),
          ),
        );

        // Received projection — guarded UPDATE is the over-receive guard;
        // the CHECK(received <= ordered) backs it at the schema level.
        final updated = await txn.rawUpdate(
          '''
          UPDATE purchase_order_lines
          SET received_milliunits = received_milliunits + ?
          WHERE id = ? AND received_milliunits + ? <= ordered_milliunits
          ''',
          [input.quantityMilliunits, line.id, input.quantityMilliunits],
        );
        if (updated != 1) {
          throw Exception('Receipt exceeds the outstanding quantity.');
        }
      }

      await _recomputeOrderStatus(txn, orderId, userId, nowIso);
      await _posting.audit(
        txn,
        userId,
        'PO_RECEIPT_POSTED',
        'receipt $receiptDbId order $orderId store $storeId '
        'lines=${lines.length}',
      );
      await _enqueue(txn, receiptDbId);
      return _requireReceipt(txn, receiptDbId);
    });
  }

  @override
  Future<List<PurchaseReceipt>> getReceiptsForOrder(String orderId) async {
    final rows = await _db.query(
      'purchase_receipts',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'received_at DESC, rowid DESC',
    );
    return [for (final r in rows) await _hydrate(_db, r)];
  }

  @override
  Future<List<PurchaseReceipt>> getReceipts({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async {
    final rows = await _db.query(
      'purchase_receipts',
      where: storeId == null ? null : 'store_id = ?',
      whereArgs: storeId == null ? null : [storeId],
      orderBy: 'received_at DESC, rowid DESC',
      limit: limit,
      offset: offset,
    );
    return [for (final r in rows) await _hydrate(_db, r)];
  }

  @override
  Future<List<PurchaseReceiptLine>> getReceiptLines(
    String receiptId,
  ) async {
    final rows = await _db.query(
      'purchase_receipt_lines',
      where: 'receipt_id = ?',
      whereArgs: [receiptId],
      orderBy: 'rowid ASC',
    );
    return [for (final r in rows) PurchaseReceiptLine.fromMap(r)];
  }

  // ------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------

  /// Deterministic receipt id from the order + line quantities, used only
  /// when the caller does not supply [receiptId] — keeps accidental
  /// double-taps convergent while still allowing distinct deliveries.
  static String _deriveReceiptId(
    String orderId,
    List<ReceiptLineInput> lines,
  ) {
    final buf = StringBuffer(orderId);
    for (final l in lines) {
      buf.write('|${l.orderLineId}:${l.quantityMilliunits}');
    }
    // FNV-1a 64-bit-ish hash — deterministic, good enough for an
    // idempotency discriminator (collisions only merge identical intents).
    var hash = 0xcbf29ce484222325;
    for (final unit in buf.toString().codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    return 'rcpt-${hash.toRadixString(16)}';
  }

  Future<PurchaseReceipt?> _receiptOrNull(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'purchase_receipts',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _hydrate(txn, rows.first);
  }

  Future<PurchaseReceipt> _requireReceipt(
    DatabaseExecutor txn,
    String id,
  ) async {
    final receipt = await _receiptOrNull(txn, id);
    if (receipt == null) throw Exception('Receipt not found.');
    return receipt;
  }

  Future<PurchaseOrder> _requireReceivableOrder(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.query(
      'purchase_orders',
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Purchase order not found.');
    final status = rows.first['status'] as String;
    if (status == 'DRAFT' || status == 'CANCELLED') {
      throw Exception('This order cannot receive stock.');
    }
    if (status == 'FULLY_RECEIVED') {
      throw Exception('This order is already fully received.');
    }
    // Reuse the order repository's hydration shape.
    final lineRows = await txn.query(
      'purchase_order_lines',
      where: 'order_id = ?',
      whereArgs: [orderId],
    );
    final header = PurchaseOrder.fromMap(rows.first);
    return PurchaseOrder(
      id: header.id,
      supplierId: header.supplierId,
      storeId: header.storeId,
      status: PurchaseOrderStatus.values.byName(
        _camelStatus(status),
      ),
      notes: header.notes,
      createdBy: header.createdBy,
      createdAt: header.createdAt,
      updatedAt: header.updatedAt,
      submittedAt: header.submittedAt,
      cancelledAt: header.cancelledAt,
      completedAt: header.completedAt,
      lines: [for (final l in lineRows) PurchaseOrderLine.fromMap(l)],
    );
  }

  Future<List<PurchaseOrderLine>> _orderLines(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final rows = await txn.query(
      'purchase_order_lines',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'line_no ASC',
    );
    return [for (final r in rows) PurchaseOrderLine.fromMap(r)];
  }

  /// Recomputes PO status from live line projections inside the same
  /// transaction: any outstanding → PARTIALLY_RECEIVED; none →
  /// FULLY_RECEIVED (+completed_at). Terminal CANCELLED is untouched.
  Future<void> _recomputeOrderStatus(
    DatabaseExecutor txn,
    String orderId,
    String userId,
    String nowIso,
  ) async {
    final lines = await _orderLines(txn, orderId);
    final anyOutstanding =
        lines.any((l) => l.outstandingMilliunits > 0);
    final status = anyOutstanding ? 'PARTIALLY_RECEIVED' : 'FULLY_RECEIVED';
    await txn.update(
      'purchase_orders',
      {
        'status': status,
        'completed_at': anyOutstanding ? null : nowIso,
        'updated_at': nowIso,
      },
      where: 'id = ? AND status != ?',
      whereArgs: [orderId, 'CANCELLED'],
    );
    // Keep the order aggregate's outbox entry fresh so pull consumers see
    // the new status and received projections.
    await _enqueueOrder(txn, orderId);
  }

  Future<void> _enqueueOrder(
    DatabaseExecutor txn,
    String orderId,
  ) async {
    final headers = await txn.query(
      'purchase_orders',
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    if (headers.isEmpty) return;
    final lines = await txn.query(
      'purchase_order_lines',
      where: 'order_id = ?',
      whereArgs: [orderId],
      orderBy: 'line_no ASC',
    );
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.purchaseOrder,
      entityId: orderId,
      payload: {
        'purchase_order': headers.first,
        'purchase_order_lines': lines,
      },
    );
  }

  /// The receipt aggregate is the SOLE outbox owner for its stock posting:
  /// the payload carries the receipt, its lines, the stock-operation
  /// header and the movements it produced — never a second
  /// stock_operation event.
  Future<void> _enqueue(DatabaseExecutor txn, String receiptId) async {
    final receipts = await txn.query(
      'purchase_receipts',
      where: 'id = ?',
      whereArgs: [receiptId],
      limit: 1,
    );
    if (receipts.isEmpty) return;
    final lines = await txn.query(
      'purchase_receipt_lines',
      where: 'receipt_id = ?',
      whereArgs: [receiptId],
    );
    final operationId = 'rcpt-$receiptId';
    final ops = await txn.query(
      'stock_operations',
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    final movements = await txn.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [operationId],
      orderBy: 'rowid ASC',
    );
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.purchaseReceipt,
      entityId: receiptId,
      payload: {
        'purchase_receipt': receipts.first,
        'purchase_receipt_lines': lines,
        'stock_operation': ops.isEmpty ? null : ops.first,
        'stock_movements': movements,
      },
    );
  }

  Future<PurchaseReceipt> _hydrate(
    DatabaseExecutor executor,
    Map<String, Object?> row,
  ) async {
    final receipt = PurchaseReceipt.fromMap(row);
    final lineRows = await executor.query(
      'purchase_receipt_lines',
      where: 'receipt_id = ?',
      whereArgs: [receipt.id],
      orderBy: 'rowid ASC',
    );
    return PurchaseReceipt(
      id: receipt.id,
      orderId: receipt.orderId,
      storeId: receipt.storeId,
      destinationOverrideReason: receipt.destinationOverrideReason,
      notes: receipt.notes,
      receivedBy: receipt.receivedBy,
      receivedAt: receipt.receivedAt,
      lines: [for (final l in lineRows) PurchaseReceiptLine.fromMap(l)],
    );
  }

  /// DB stores SNAKE_UPPER; enum names are camelCase.
  static String _camelStatus(String s) {
    final parts = s.toLowerCase().split('_');
    return parts.first +
        parts.skip(1).map((p) => p[0].toUpperCase() + p.substring(1)).join();
  }

  static String? _blankToNull(String? v) {
    final t = v?.trim();
    return (t == null || t.isEmpty) ? null : t;
  }
}
