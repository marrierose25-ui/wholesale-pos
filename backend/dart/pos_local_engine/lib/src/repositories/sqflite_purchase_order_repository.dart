import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'stock_posting.dart';

/// SQLite [PurchaseOrderRepository]. Orders never move stock — stock only
/// changes inside [PurchaseReceiptRepository.postReceipt]. Only DRAFT
/// orders are editable; submission freezes lines and costs.
class SqflitePurchaseOrderRepository implements PurchaseOrderRepository {
  final Database _db;

  SqflitePurchaseOrderRepository(this._db);

  static const _uuid = Uuid();
  final StockPosting _posting = StockPosting(_uuid);

  @override
  Future<List<PurchaseOrder>> getOrders({
    String? supplierId,
    PurchaseOrderStatus? status,
    int limit = 200,
    int offset = 0,
  }) async {
    final where = <String>[];
    final args = <Object?>[];
    if (supplierId != null) {
      where.add('supplier_id = ?');
      args.add(supplierId);
    }
    if (status != null) {
      where.add('status = ?');
      args.add(_statusName(status));
    }
    final rows = await _db.query(
      'purchase_orders',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'COALESCE(submitted_at, created_at) DESC, id ASC',
      limit: limit,
      offset: offset,
    );
    return [for (final r in rows) await _hydrate(_db, r)];
  }

  @override
  Future<PurchaseOrder> getOrder(String id) async {
    final rows = await _db.query(
      'purchase_orders',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Purchase order not found.');
    return _hydrate(_db, rows.first);
  }

  @override
  Future<PurchaseOrder> createOrder({
    required String supplierId,
    required String storeId,
    required List<PurchaseOrderLineInput> lines,
    String? notes,
    required String userId,
  }) async {
    _validateLines(lines);
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      await _requireOrderableSupplier(txn, supplierId);
      await _posting.requireLiveStore(txn, storeId);
      final now = DateTime.now().toIso8601String();
      final orderId = _uuid.v4();
      await txn.insert('purchase_orders', {
        'id': orderId,
        'supplier_id': supplierId,
        'store_id': storeId,
        'status': 'DRAFT',
        'notes': _blankToNull(notes),
        'created_by': userId,
        'created_at': now,
        'updated_at': now,
        'submitted_at': null,
        'cancelled_at': null,
        'completed_at': null,
      });
      await _insertLines(txn, orderId, lines);
      await _posting.audit(txn, userId, 'PO_CREATED', 'order $orderId');
      await _enqueue(txn, orderId);
      return _requireOrderHydrated(txn, orderId);
    });
  }

  @override
  Future<PurchaseOrder> updateDraftOrder({
    required String id,
    String? supplierId,
    String? storeId,
    List<PurchaseOrderLineInput>? lines,
    String? notes,
    required String userId,
  }) async {
    if (lines != null) _validateLines(lines);
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final order = await _requireOrder(txn, id);
      if (order.status != PurchaseOrderStatus.draft) {
        throw Exception('Only draft orders can be edited.');
      }
      if (supplierId != null) {
        await _requireOrderableSupplier(txn, supplierId);
      }
      if (storeId != null) {
        await _posting.requireLiveStore(txn, storeId);
      }
      await txn.update(
        'purchase_orders',
        {
          if (supplierId != null) 'supplier_id': supplierId,
          if (storeId != null) 'store_id': storeId,
          if (notes != null) 'notes': _blankToNull(notes),
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      if (lines != null) {
        // A product that stays keeps its line id, so other devices and the
        // cloud update that line instead of meeting a second line for the
        // same product (one line per product on both sides).
        final kept = <String, String>{
          for (final row in await txn.query(
            'purchase_order_lines',
            columns: const ['id', 'product_id'],
            where: 'order_id = ?',
            whereArgs: [id],
          ))
            row['product_id']! as String: row['id']! as String,
        };
        await txn.delete(
          'purchase_order_lines',
          where: 'order_id = ?',
          whereArgs: [id],
        );
        await _insertLines(txn, id, lines, keepIds: kept);
      }
      await _posting.audit(txn, userId, 'PO_UPDATED', 'order $id');
      await _enqueue(txn, id);
      return _requireOrderHydrated(txn, id);
    });
  }

  @override
  Future<PurchaseOrder> submitOrder({
    required String id,
    required String userId,
  }) async {
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final order = await _requireOrder(txn, id);
      if (order.status != PurchaseOrderStatus.draft) {
        throw Exception('Only draft orders can be submitted.');
      }
      if (order.lines.isEmpty) {
        throw Exception('Cannot submit an order with no lines.');
      }
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'purchase_orders',
        {
          'status': 'ORDERED',
          'submitted_at': now,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await _posting.audit(txn, userId, 'PO_SUBMITTED', 'order $id');
      await _enqueue(txn, id);
      return _requireOrderHydrated(txn, id);
    });
  }

  @override
  Future<PurchaseOrder> cancelOrder({
    required String id,
    String? reason,
    required String userId,
  }) async {
    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');
      final order = await _requireOrder(txn, id);
      if (order.status == PurchaseOrderStatus.cancelled ||
          order.status == PurchaseOrderStatus.fullyReceived) {
        throw Exception('This order cannot be cancelled.');
      }
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'purchase_orders',
        {
          'status': 'CANCELLED',
          'cancelled_at': now,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      final cancelReason = _blankToNull(reason);
      await _posting.audit(
        txn,
        userId,
        'PO_CANCELLED',
        'order $id${cancelReason == null ? '' : ' reason: $cancelReason'}',
      );
      await _enqueue(txn, id);
      return _requireOrderHydrated(txn, id);
    });
  }

  // ------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------

  static void _validateLines(List<PurchaseOrderLineInput> lines) {
    if (lines.isEmpty) {
      throw Exception('A purchase order needs at least one line.');
    }
    final seen = <String>{};
    for (final line in lines) {
      if (line.orderedMilliunits <= 0) {
        throw Exception('Ordered quantities must be positive.');
      }
      if (line.unitCostMinorUnits < 0) {
        throw Exception('Unit costs cannot be negative.');
      }
      if (!seen.add(line.productId)) {
        throw Exception('Duplicate product on the order.');
      }
    }
  }

  Future<void> _requireOrderableSupplier(
    DatabaseExecutor txn,
    String supplierId,
  ) async {
    final rows = await txn.query(
      'suppliers',
      columns: ['id', 'archived_at'],
      where: 'id = ?',
      whereArgs: [supplierId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Supplier not found.');
    if (rows.first['archived_at'] != null) {
      throw Exception('Archived suppliers cannot take new orders.');
    }
  }

  Future<void> _insertLines(
    DatabaseExecutor txn,
    String orderId,
    List<PurchaseOrderLineInput> lines, {
    Map<String, String> keepIds = const {},
  }) async {
    var lineNo = 0;
    for (final line in lines) {
      await txn.insert('purchase_order_lines', {
        'id': keepIds[line.productId] ?? _uuid.v4(),
        'order_id': orderId,
        'product_id': line.productId,
        'line_no': ++lineNo,
        'description': _blankToNull(line.description),
        'ordered_milliunits': line.orderedMilliunits,
        'received_milliunits': 0,
        'unit_cost_minor_units': line.unitCostMinorUnits,
      });
    }
  }

  Future<PurchaseOrder> _requireOrderHydrated(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'purchase_orders',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Purchase order not found.');
    return _hydrate(txn, rows.first);
  }

  Future<PurchaseOrder> _requireOrder(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'purchase_orders',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Purchase order not found.');
    return _hydrate(txn, rows.first);
  }

  Future<PurchaseOrder> _hydrate(
    DatabaseExecutor executor,
    Map<String, Object?> row,
  ) async {
    final order = PurchaseOrder.fromMap(row);
    final lineRows = await executor.query(
      'purchase_order_lines',
      where: 'order_id = ?',
      whereArgs: [order.id],
      orderBy: 'line_no ASC',
    );
    return PurchaseOrder(
      id: order.id,
      supplierId: order.supplierId,
      storeId: order.storeId,
      status: order.status,
      notes: order.notes,
      createdBy: order.createdBy,
      createdAt: order.createdAt,
      updatedAt: order.updatedAt,
      submittedAt: order.submittedAt,
      cancelledAt: order.cancelledAt,
      completedAt: order.completedAt,
      lines: [
        for (final l in lineRows) PurchaseOrderLine.fromMap(l),
      ],
    );
  }

  /// Queues the order aggregate (header + lines) for sync.
  Future<void> _enqueue(DatabaseExecutor txn, String orderId) async {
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

  static String _statusName(PurchaseOrderStatus s) => switch (s) {
        PurchaseOrderStatus.draft => 'DRAFT',
        PurchaseOrderStatus.ordered => 'ORDERED',
        PurchaseOrderStatus.partiallyReceived => 'PARTIALLY_RECEIVED',
        PurchaseOrderStatus.fullyReceived => 'FULLY_RECEIVED',
        PurchaseOrderStatus.cancelled => 'CANCELLED',
      };

  static String? _blankToNull(String? v) {
    final t = v?.trim();
    return (t == null || t.isEmpty) ? null : t;
  }
}
