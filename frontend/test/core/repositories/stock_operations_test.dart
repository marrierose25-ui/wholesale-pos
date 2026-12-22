import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

/// Phase 1 stock operations: adjustments, transfers, stocktakes and the
/// movement ledger — atomicity, guards, idempotency and outbox coverage.
void main() {
  late Database db;
  late StockOperationsRepository repo;

  const ownerId = 'u-owner';

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('stores', {
      'id': 'store-a',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
    await db.insert('stores', {
      'id': 'store-b',
      'name': 'Branch',
      'pos_direct_deduction': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Berbere',
      'code': 'B-1',
      'category': null,
      'unit': 'Kg',
      'selling_price_minor_units': 12000,
      'bought_price_minor_units': 8000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si-1',
      'store_id': 'store-a',
      'product_id': 'prod-1',
      'on_hand_milliunits': 10000,
      'cloud_on_hand_milliunits': 10000,
      'reorder_milliunits': 2000,
      'movement_sync_seq': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
    repo = SqfliteStockOperationsRepository(db);
  });

  tearDown(() async => db.close());

  Future<int> onHand(String storeId, [String productId = 'prod-1']) async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ?',
      whereArgs: [storeId, productId],
    );
    return rows.isEmpty ? -1 : rows.single['on_hand_milliunits'] as int;
  }

  Future<int> movementCount() async {
    final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM stock_movements');
    return (rows.single['c'] as num).toInt();
  }

  group('postAdjustment', () {
    test('positive delta adds stock, writes movement + outbox atomically',
        () async {
      final op = await repo.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: 5000,
        reason: 'found stock',
        userId: ownerId,
      );
      expect(op.kind, StockOperationKind.adjustment);
      expect(op.status, StockOperationStatus.posted);
      expect(await onHand('store-a'), 15000);
      final movements = await repo.getMovements(storeId: 'store-a');
      expect(movements, hasLength(1));
      expect(movements.single.kind, 'ADJUSTMENT_IN');
      expect(movements.single.quantityMilliunits, 5000);
      expect(movements.single.operationId, op.id);
      final outbox = await db.query('sync_outbox',
          where: 'entity_type = ?', whereArgs: ['stock_operation']);
      expect(outbox, hasLength(1));
    });

    test('negative delta subtracts and rejects below zero', () async {
      await repo.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: -4000,
        userId: ownerId,
      );
      expect(await onHand('store-a'), 6000);
      await expectLater(
        repo.postAdjustment(
          storeId: 'store-a',
          productId: 'prod-1',
          deltaMilliunits: -7000,
          userId: ownerId,
        ),
        throwsException,
      );
      // Failed write rolled back: balance and ledger untouched.
      expect(await onHand('store-a'), 6000);
      expect(await movementCount(), 1);
      expect(
        await db.query('sync_outbox',
            where: 'entity_type = ?', whereArgs: ['stock_operation']),
        hasLength(1),
      );
    });

    test('zero delta and unstocked product are rejected', () async {
      await expectLater(
        repo.postAdjustment(
          storeId: 'store-a',
          productId: 'prod-1',
          deltaMilliunits: 0,
          userId: ownerId,
        ),
        throwsException,
      );
      await expectLater(
        repo.postAdjustment(
          storeId: 'store-b',
          productId: 'prod-1',
          deltaMilliunits: 100,
          userId: ownerId,
        ),
        throwsException,
      );
    });
  });

  group('transfer', () {
    test('moves stock atomically and creates the destination row', () async {
      final op = await repo.transfer(
        fromStoreId: 'store-a',
        toStoreId: 'store-b',
        productId: 'prod-1',
        quantityMilliunits: 3000,
        reason: 'rebalancing',
        userId: ownerId,
      );
      expect(op.kind, StockOperationKind.transfer);
      expect(op.movements.map((m) => m.kind),
          containsAll(['TRANSFER_OUT', 'TRANSFER_IN']));
      expect(await onHand('store-a'), 7000);
      expect(await onHand('store-b'), 3000);
      // Destination inherited the reorder threshold.
      final dest = await db.query('store_inventory',
          where: 'store_id = ? AND product_id = ?',
          whereArgs: ['store-b', 'prod-1']);
      expect(dest.single['reorder_milliunits'], 2000);
    });

    test('rejects oversell, same-store and non-positive quantities',
        () async {
      await expectLater(
        repo.transfer(
          fromStoreId: 'store-a',
          toStoreId: 'store-b',
          productId: 'prod-1',
          quantityMilliunits: 99999,
          userId: ownerId,
        ),
        throwsException,
      );
      await expectLater(
        repo.transfer(
          fromStoreId: 'store-a',
          toStoreId: 'store-a',
          productId: 'prod-1',
          quantityMilliunits: 1,
          userId: ownerId,
        ),
        throwsException,
      );
      expect(await onHand('store-a'), 10000);
      expect(await onHand('store-b'), -1);
    });
  });

  group('stocktake', () {
    test('draft -> confirm posts deltas and marks POSTED', () async {
      final draft = await repo.startStocktake(
        storeId: 'store-a',
        countedMilliunits: {'prod-1': 8000},
        notes: 'monthly count',
        userId: ownerId,
      );
      expect(draft.status, StockOperationStatus.draft);
      expect(draft.lines.single.systemMilliunits, 10000);
      expect(draft.lines.single.deltaMilliunits, -2000);
      // Draft posts nothing yet.
      expect(await movementCount(), 0);
      expect(await onHand('store-a'), 10000);

      final posted = await repo.confirmStocktake(
        operationId: draft.id,
        userId: ownerId,
      );
      expect(posted.status, StockOperationStatus.posted);
      expect(posted.movements.single.kind, 'STOCKTAKE_OUT');
      expect(posted.movements.single.quantityMilliunits, 2000);
      expect(await onHand('store-a'), 8000);
    });

    test('confirm is idempotent — second call does not double-post',
        () async {
      final draft = await repo.startStocktake(
        storeId: 'store-a',
        countedMilliunits: {'prod-1': 8000},
        userId: ownerId,
      );
      await repo.confirmStocktake(operationId: draft.id, userId: ownerId);
      final again = await repo.confirmStocktake(
        operationId: draft.id,
        userId: ownerId,
      );
      expect(again.status, StockOperationStatus.posted);
      expect(await onHand('store-a'), 8000);
      expect(await movementCount(), 1);
    });

    test('intervening movement makes the count stale', () async {
      final draft = await repo.startStocktake(
        storeId: 'store-a',
        countedMilliunits: {'prod-1': 8000},
        userId: ownerId,
      );
      // A sale lands between count and confirm.
      await repo.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: -1000,
        userId: ownerId,
      );
      await expectLater(
        repo.confirmStocktake(operationId: draft.id, userId: ownerId),
        throwsException,
      );
      // Draft survives; balance reflects only the adjustment.
      expect(await onHand('store-a'), 9000);
      final ops = await repo.getOperations();
      final still = ops.firstWhere((o) => o.id == draft.id);
      expect(still.status, StockOperationStatus.draft);
    });

    test('cancelled draft cannot be confirmed', () async {
      final draft = await repo.startStocktake(
        storeId: 'store-a',
        countedMilliunits: {'prod-1': 8000},
        userId: ownerId,
      );
      await repo.cancelStocktake(operationId: draft.id, userId: ownerId);
      await expectLater(
        repo.confirmStocktake(operationId: draft.id, userId: ownerId),
        throwsException,
      );
      expect(await onHand('store-a'), 10000);
    });
  });

  group('reads', () {
    test('getMovements filters by store and product, newest first',
        () async {
      await repo.postAdjustment(
          storeId: 'store-a',
          productId: 'prod-1',
          deltaMilliunits: 100,
          userId: ownerId);
      await repo.transfer(
          fromStoreId: 'store-a',
          toStoreId: 'store-b',
          productId: 'prod-1',
          quantityMilliunits: 50,
          userId: ownerId);
      final all = await repo.getMovements();
      expect(all, hasLength(3));
      final branch = await repo.getMovements(storeId: 'store-b');
      expect(branch, hasLength(1));
      expect(branch.single.kind, 'TRANSFER_IN');
      final signed = branch.single.signedDeltaMilliunits;
      expect(signed, 50);
    });

    test('getMovements orders purchases (UTC) and sales (local) by moment',
        () async {
      final noon = DateTime(2026, 12, 20, 12);
      for (final (id, at) in [
        ('sale-noon', noon.toIso8601String()),
        ('buy-1pm',
            noon.add(const Duration(hours: 1)).toUtc().toIso8601String()),
        ('sale-2pm', noon.add(const Duration(hours: 2)).toIso8601String()),
        ('buy-11am',
            noon.subtract(const Duration(hours: 1)).toUtc().toIso8601String()),
      ]) {
        await db.insert('stock_movements', {
          'id': id,
          'kind': 'ADJUSTMENT_IN',
          'store_id': 'store-a',
          'product_id': 'prod-1',
          'quantity_milliunits': 1000,
          'occurred_at': at,
          'created_at': at,
        });
      }
      final all = await repo.getMovements();
      expect(all.map((m) => m.id), [
        'sale-2pm',
        'buy-1pm',
        'sale-noon',
        'buy-11am',
      ]);
      final fromNoon = await repo.getMovements(from: noon);
      expect(fromNoon.map((m) => m.id), ['sale-2pm', 'buy-1pm', 'sale-noon']);
    });

    test('getMovements hydrates sale partner and line pricing', () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('devices', {
        'id': 'device-1',
        'name': 'PC',
        'platform': 'Windows',
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': ownerId,
        'opening_cash_minor_units': 0,
        'status': 'CLOSED',
        'opened_at': now,
      });
      await db.insert('pos_customers', {
        'id': 'cust-1',
        'name': 'Almaz Trading',
        'created_at': now,
      });
      await db.insert('sales', {
        'id': 'sale-1',
        'receipt_number': 'REC-1',
        'cashier_id': ownerId,
        'device_id': 'device-1',
        'shift_id': 'shift-1',
        'customer_id': 'cust-1',
        'subtotal_minor_units': 24000,
        'discount_minor_units': 0,
        'total_minor_units': 24000,
        'amount_paid_minor_units': 24000,
        'change_minor_units': 0,
        'status': 'COMPLETED',
        'created_at': now,
      });
      await db.insert('sale_items', {
        'id': 'sale-item-1',
        'sale_id': 'sale-1',
        'product_id': 'prod-1',
        'stock_store_id': 'store-a',
        'product_name_snapshot': 'Berbere',
        'unit_price_snapshot_minor_units': 12000,
        'quantity_text': '2 Carton',
        'billing_quantity_milliunits': 2000,
        'unit_factor_milliunits': 6000,
        'line_total_minor_units': 24000,
      });
      await db.insert('stock_movements', {
        'id': 'mv-sale-1',
        'sale_id': 'sale-1',
        'sale_item_id': 'sale-item-1',
        'kind': 'SALE_DEDUCTION',
        'store_id': 'store-a',
        'product_id': 'prod-1',
        'quantity_milliunits': 12000,
        'occurred_at': now,
        'created_at': now,
        'created_by': ownerId,
        'status': 'PENDING',
      });
      await repo.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: 100,
        userId: ownerId,
      );

      final movements = await repo.getMovements(productId: 'prod-1');
      final saleMovement = movements.singleWhere((m) => m.id == 'mv-sale-1');
      expect(saleMovement.partnerName, 'Almaz Trading');
      expect(saleMovement.quantityText, '2 Carton');
      expect(saleMovement.unitPriceMinorUnits, 12000);
      expect(saleMovement.lineTotalMinorUnits, 24000);

      final adjustment = movements.singleWhere((m) => m.saleId == null);
      expect(adjustment.partnerName, isNull);
      expect(adjustment.unitPriceMinorUnits, isNull);
    });

    test('getLowStock returns products at/below reorder threshold',
        () async {
      // prod-1: on_hand 10000 > reorder 2000 -> healthy, not listed.
      expect(await repo.getLowStock(), isEmpty);
      await db.update(
        'store_inventory',
        {'on_hand_milliunits': 1500},
        where: 'id = ?',
        whereArgs: ['si-1'],
      );
      final low = await repo.getLowStock();
      expect(low, hasLength(1));
      expect(low.single.product.id, 'prod-1');
      expect(low.single.stocks.single.status, StockStatus.low);
      // Store filter narrows correctly.
      expect(await repo.getLowStock(storeId: 'store-b'), isEmpty);
    });
  });
}
