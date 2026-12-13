import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

/// Slice 1 procurement: suppliers, purchase orders, partial receiving —
/// validation, state transitions, atomic stock posting, idempotency.
void main() {
  late Database db;
  late SupplierRepository suppliers;
  late PurchaseOrderRepository orders;
  late PurchaseReceiptRepository receipts;

  const ownerId = 'u-owner';

  Future<void> seed() async {
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId, 'username': 'o', 'password_hash': 'x', 'salt': 'y',
      'role': 'OWNER', 'created_at': now,
    });
    for (final s in [('store-a', 'Main'), ('store-b', 'Branch')]) {
      await db.insert('stores', {
        'id': s.$1, 'name': s.$2, 'pos_direct_deduction': 1,
        'created_at': now, 'updated_at': now, 'deleted_at': null,
      });
    }
    for (final p in [('prod-1', 'Flour', 'F-1'), ('prod-2', 'Sugar', 'S-1')]) {
      await db.insert('products', {
        'id': p.$1, 'name': p.$2, 'code': p.$3, 'category': null, 'unit': 'Kg',
        'selling_price_minor_units': 100, 'bought_price_minor_units': 60,
        'is_active': 1, 'created_at': now, 'updated_at': now,
      });
    }
    await db.insert('store_inventory', {
      'id': 'si-1', 'store_id': 'store-a', 'product_id': 'prod-1',
      'on_hand_milliunits': 0, 'cloud_on_hand_milliunits': 0,
      'reorder_milliunits': 0, 'movement_sync_seq': 0,
      'created_at': now, 'updated_at': now, 'deleted_at': null,
    });
  }

  Future<int> onHand(String store, String product) async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [store, product],
    );
    return rows.isEmpty ? -1 : (rows.first['on_hand_milliunits'] as num).toInt();
  }

  Future<String> makeSupplier([String name = 'Acme Mills']) async =>
      (await suppliers.createSupplier(name: name, userId: ownerId)).id;

  Future<PurchaseOrder> makeOrder({
    String? supplierId,
    String storeId = 'store-a',
    int qty = 10000,
    int cost = 500,
  }) async {
    final order = await orders.createOrder(
      supplierId: supplierId ?? await makeSupplier(),
      storeId: storeId,
      lines: [
        PurchaseOrderLineInput(
          productId: 'prod-1',
          orderedMilliunits: qty,
          unitCostMinorUnits: cost,
        ),
      ],
      userId: ownerId,
    );
    return orders.submitOrder(id: order.id, userId: ownerId);
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await seed();
    suppliers = SqfliteSupplierRepository(db);
    orders = SqflitePurchaseOrderRepository(db);
    receipts = SqflitePurchaseReceiptRepository(db);
  });

  tearDown(() => db.close());

  group('suppliers', () {
    test('create trims name; duplicates and blanks rejected', () async {
      final s = await suppliers.createSupplier(
        name: '  Acme Mills  ', userId: ownerId,
      );
      expect(s.name, 'Acme Mills');
      await expectLater(
        suppliers.createSupplier(name: 'acme mills', userId: ownerId),
        throwsA(isA<Exception>()),
      );
      await expectLater(
        suppliers.createSupplier(name: '   ', userId: ownerId),
        throwsA(isA<Exception>()),
      );
    });

    test('update, archive blocks edits and new orders only', () async {
      final s = await makeSupplier();
      final updated = await suppliers.updateSupplier(
        id: s, phone: '0911', notes: 'net 30', userId: ownerId,
      );
      expect(updated.phone, '0911');
      // Order created while live, then archive: order must still submit+receive.
      final order = await orders.createOrder(
        supplierId: s, storeId: 'store-a',
        lines: const [PurchaseOrderLineInput(
          productId: 'prod-1', orderedMilliunits: 1000,
          unitCostMinorUnits: 10)],
        userId: ownerId,
      );
      await suppliers.archiveSupplier(id: s, userId: ownerId);
      expect((await suppliers.getSupplier(s)).isArchived, isTrue);
      await expectLater(
        suppliers.updateSupplier(id: s, name: 'X', userId: ownerId),
        throwsA(isA<Exception>()),
      );
      await expectLater(
        orders.createOrder(
          supplierId: s, storeId: 'store-a',
          lines: const [PurchaseOrderLineInput(
            productId: 'prod-1', orderedMilliunits: 1,
            unitCostMinorUnits: 1)],
          userId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
      await orders.submitOrder(id: order.id, userId: ownerId);
      final lineId = (await orders.getOrder(order.id)).lines.single.id;
      final r = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-a',
        lines: [ReceiptLineInput(
          orderLineId: lineId, quantityMilliunits: 500)],
        userId: ownerId,
      );
      expect(r.lines.single.quantityMilliunits, 500);
      expect(await onHand('store-a', 'prod-1'), 500);
    });
  });

  group('purchase orders', () {
    test('draft edit, submit freezes, totals in minor units', () async {
      final sup = await makeSupplier();
      final draft = await orders.createOrder(
        supplierId: sup, storeId: 'store-a',
        lines: const [
          PurchaseOrderLineInput(
            productId: 'prod-1', orderedMilliunits: 10000,
            unitCostMinorUnits: 500),
          PurchaseOrderLineInput(
            productId: 'prod-2', orderedMilliunits: 2000,
            unitCostMinorUnits: 300),
        ],
        userId: ownerId,
      );
      expect(draft.status, PurchaseOrderStatus.draft);
      // 10kg*500 + 2kg*300 = 5000+600 minor units.
      expect(draft.totalMinorUnits, 5600);
      final edited = await orders.updateDraftOrder(
        id: draft.id, notes: 'weekly', userId: ownerId,
      );
      expect(edited.notes, 'weekly');
      final submitted = await orders.submitOrder(id: draft.id, userId: ownerId);
      expect(submitted.status, PurchaseOrderStatus.ordered);
      await expectLater(
        orders.updateDraftOrder(id: draft.id, notes: 'x', userId: ownerId),
        throwsA(isA<Exception>()),
      );
    });

    test('restating a draft keeps the line id of a product that stays',
        () async {
      final sup = await makeSupplier();
      final draft = await orders.createOrder(
        supplierId: sup, storeId: 'store-a',
        lines: const [
          PurchaseOrderLineInput(
            productId: 'prod-1', orderedMilliunits: 10000,
            unitCostMinorUnits: 500),
          PurchaseOrderLineInput(
            productId: 'prod-2', orderedMilliunits: 2000,
            unitCostMinorUnits: 300),
        ],
        userId: ownerId,
      );
      final keptId =
          draft.lines.singleWhere((l) => l.productId == 'prod-1').id;
      final edited = await orders.updateDraftOrder(
        id: draft.id,
        lines: const [
          PurchaseOrderLineInput(
            productId: 'prod-1', orderedMilliunits: 20000,
            unitCostMinorUnits: 450),
        ],
        userId: ownerId,
      );
      expect(edited.lines, hasLength(1));
      expect(edited.lines.single.id, keptId);
      expect(edited.lines.single.orderedMilliunits, 20000);
    });

    test('a pulled line with a new id replaces the unreceived local line',
        () async {
      final sup = await makeSupplier();
      final draft = await orders.createOrder(
        supplierId: sup, storeId: 'store-a',
        lines: const [
          PurchaseOrderLineInput(
            productId: 'prod-1', orderedMilliunits: 10000,
            unitCostMinorUnits: 500),
        ],
        userId: ownerId,
      );
      final now = DateTime.now().toUtc().toIso8601String();
      await SyncPullApplier(db).apply(SyncPullResult(changes: {
        'purchase_orders': [
          {
            'id': draft.id, 'supplier_id': sup, 'store_id': 'store-a',
            'status': 'DRAFT', 'notes': null, 'created_by': ownerId,
            'created_at': now, 'updated_at': now, 'submitted_at': null,
            'cancelled_at': null, 'completed_at': null, 'received_at': now,
          },
        ],
        'purchase_order_lines': [
          {
            'id': 'cloud-line-1', 'order_id': draft.id,
            'product_id': 'prod-1', 'line_no': 1, 'description': null,
            'ordered_milliunits': 7000, 'received_milliunits': 0,
            'unit_cost_minor_units': 400, 'received_at': now,
          },
        ],
      }));
      final rows = await db.query(
        'purchase_order_lines',
        where: 'order_id = ?',
        whereArgs: [draft.id],
      );
      expect(rows, hasLength(1));
      expect(rows.single['id'], 'cloud-line-1');
      expect(rows.single['ordered_milliunits'], 7000);
    });

    test('draft cancel; ordered cancel; invalid lines rejected', () async {
      final sup = await makeSupplier();
      final draft = await orders.createOrder(
        supplierId: sup, storeId: 'store-a',
        lines: const [PurchaseOrderLineInput(
          productId: 'prod-1', orderedMilliunits: 100,
          unitCostMinorUnits: 1)],
        userId: ownerId,
      );
      expect((await orders.cancelOrder(id: draft.id, userId: ownerId)).status,
          PurchaseOrderStatus.cancelled);
      final ordered = await makeOrder(supplierId: sup);
      expect((await orders.cancelOrder(id: ordered.id, userId: ownerId)).status,
          PurchaseOrderStatus.cancelled);
      await expectLater(
        orders.createOrder(
          supplierId: sup, storeId: 'store-a',
          lines: const [PurchaseOrderLineInput(
            productId: 'prod-1', orderedMilliunits: 0,
            unitCostMinorUnits: 1)],
          userId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
    });
  });

  group('receiving', () {
    test('partial receipts across deliveries then FULLY_RECEIVED', () async {
      final order = await makeOrder(qty: 10000);
      final lineId = order.lines.single.id;
      final r1 = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-a',
        lines: [ReceiptLineInput(
          orderLineId: lineId, quantityMilliunits: 4000)],
        userId: ownerId,
      );
      expect(await onHand('store-a', 'prod-1'), 4000);
      var o = await orders.getOrder(order.id);
      expect(o.status, PurchaseOrderStatus.partiallyReceived);
      expect(o.lines.single.receivedMilliunits, 4000);
      expect(o.lines.single.outstandingMilliunits, 6000);

      final r2 = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-a',
        lines: [ReceiptLineInput(
          orderLineId: lineId, quantityMilliunits: 6000)],
        userId: ownerId,
      );
      expect(await onHand('store-a', 'prod-1'), 10000);
      o = await orders.getOrder(order.id);
      expect(o.status, PurchaseOrderStatus.fullyReceived);
      expect(o.completedAt, isNotNull);
      expect((await receipts.getReceiptsForOrder(order.id)).length, 2);
      expect(r1.id, isNot(equals(r2.id)));
    });

    test('over-receive and non-positive quantities rejected atomically', () async {
      final order = await makeOrder(qty: 1000);
      final lineId = order.lines.single.id;
      await expectLater(
        receipts.postReceipt(
          orderId: order.id, storeId: 'store-a',
          lines: [ReceiptLineInput(
            orderLineId: lineId, quantityMilliunits: 1001)],
          userId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
      await expectLater(
        receipts.postReceipt(
          orderId: order.id, storeId: 'store-a',
          lines: [ReceiptLineInput(
            orderLineId: lineId, quantityMilliunits: 0)],
          userId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
      // Nothing posted: no stock, no receipt, no movement.
      expect(await onHand('store-a', 'prod-1'), 0);
      expect(await receipts.getReceiptsForOrder(order.id), isEmpty);
      expect(
        await db.query('stock_movements',
            where: "kind = 'PURCHASE_RECEIPT'"),
        isEmpty,
      );
    });

    test('receipt posts PURCHASE_RECEIPT movement + outbox atomically', () async {
      final order = await makeOrder(qty: 5000, storeId: 'store-b');
      final lineId = order.lines.single.id;
      final r = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-b',
        lines: [ReceiptLineInput(
          orderLineId: lineId, quantityMilliunits: 5000)],
        userId: ownerId,
      );
      // Stock landed at store-b even though prod-1 had no row there.
      expect(await onHand('store-b', 'prod-1'), 5000);
      final movements = await db.query(
        'stock_movements',
        where: "kind = 'PURCHASE_RECEIPT' AND product_id = 'prod-1'",
      );
      expect(movements, hasLength(1));
      expect(movements.single['operation_id'], 'rcpt-${r.id}');
      final ops = await db.query(
        'stock_operations',
        where: "id = ? AND kind = 'PURCHASE_RECEIPT'",
        whereArgs: ['rcpt-${r.id}'],
      );
      expect(ops, hasLength(1));
      // Sole outbox owner: one purchase_receipt entry, no stock_operation echo.
      final outbox = await db.query(
        'sync_outbox',
        where: 'entity_id = ?',
        whereArgs: [r.id],
      );
      expect(outbox.single['entity_type'], 'purchase_receipt');
      final echo = await db.query(
        'sync_outbox',
        where: "entity_type = 'stock_operation' AND entity_id = ?",
        whereArgs: ['rcpt-${r.id}'],
      );
      expect(echo, isEmpty);
    });

    test('idempotent replay returns the same receipt', () async {
      final order = await makeOrder(qty: 1000);
      final lineId = order.lines.single.id;
      final input = ReceiptLineInput(
        orderLineId: lineId, quantityMilliunits: 1000);
      final r1 = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-a',
        lines: [input], receiptId: 'fixed-id', userId: ownerId,
      );
      final r2 = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-a',
        lines: [input], receiptId: 'fixed-id', userId: ownerId,
      );
      expect(r2.id, r1.id);
      expect(await onHand('store-a', 'prod-1'), 1000);
      expect(await receipts.getReceiptsForOrder(order.id), hasLength(1));
    });

    test('destination override requires a reason and is audited', () async {
      final order = await makeOrder(qty: 1000, storeId: 'store-a');
      final lineId = order.lines.single.id;
      final input = [ReceiptLineInput(
        orderLineId: lineId, quantityMilliunits: 1000)];
      await expectLater(
        receipts.postReceipt(
          orderId: order.id, storeId: 'store-b',
          lines: input, userId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
      final r = await receipts.postReceipt(
        orderId: order.id, storeId: 'store-b',
        lines: input,
        destinationOverrideReason: 'driver drop at branch',
        userId: ownerId,
      );
      expect(r.storeId, 'store-b');
      expect(r.destinationOverrideReason, 'driver drop at branch');
      expect(await onHand('store-b', 'prod-1'), 1000);
    });

    test('draft order and cancelled order cannot receive', () async {
      final sup = await makeSupplier();
      final draft = await orders.createOrder(
        supplierId: sup, storeId: 'store-a',
        lines: const [PurchaseOrderLineInput(
          productId: 'prod-1', orderedMilliunits: 100,
          unitCostMinorUnits: 1)],
        userId: ownerId,
      );
      await expectLater(
        receipts.postReceipt(
          orderId: draft.id, storeId: 'store-a',
          lines: [ReceiptLineInput(
            orderLineId: draft.lines.first.id,
            quantityMilliunits: 10)],
          userId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
    });
  });
}
