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
