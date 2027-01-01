import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Faktur create = sale + stock out, takes move no stock,
/// reserve deltas on edit/cancel, release without payment, oldest-first
/// payments and "customer takes the rest later".
void main() {
  late Database db;
  late SqfliteBulkOrderRepository bulk;

  const stockStart = 124500; // 124.5 kuntal in smallest-unit milliunits

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    bulk = SqfliteBulkOrderRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('users', {
      'id': 'worker-1',
      'username': 'worker',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'permissions': '["bulk_orders_take"]',
      'created_at': now,
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'owner-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'sugar',
      'name': 'Sugar',
      'code': 'SG',
      'unit': 'kuntal',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 5000,
      'workers_price_minor_units': 500,
      'avg_cost_mm': 4000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'duket',
      'name': 'Duket',
      'code': 'DK',
      'unit': 'kuntal',
      'selling_price_minor_units': 8000,
      'bought_price_minor_units': 4000,
      'workers_price_minor_units': 300,
      'avg_cost_mm': 3000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-sugar',
      'store_id': 'store-1',
      'product_id': 'sugar',
      'on_hand_milliunits': stockStart,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-duket',
      'store_id': 'store-1',
      'product_id': 'duket',
      'on_hand_milliunits': 100000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'flour',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'kuntal',
      'selling_price_minor_units': 11000,
      'bought_price_minor_units': 6000,
      'workers_price_minor_units': 0,
      'avg_cost_mm': 5000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-flour',
      'store_id': 'store-1',
      'product_id': 'flour',
      'on_hand_milliunits': 300000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': now,
      'updated_at': now,
    });
    final city = await bulk.saveCity(name: 'Jigjiga', userId: 'owner-1');
    await bulk.addBulkCustomer('c-1', cityId: city.id, userId: 'owner-1');
  });

  Future<void> addCashIn([int amount = 100000]) async {
    await db.insert('cash_movements', {
      'id': 'cash-in-item3',
      'shift_id': 'shift-1',
      'user_id': 'owner-1',
      'type': 'DEPOSIT',
      'amount_minor_units': amount,
      'reason': 'Cash in',
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  tearDown(() async => db.close());

  Future<int> onHand(String productId) async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['store-1', productId],
    );
    return (rows.first['on_hand_milliunits'] as num).toInt();
  }

  Future<int> outboxCount(String entity) async {
    final rows = await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [entity],
    );
    return rows.length;
  }

  BulkOrderLine line({
    required String orderId,
    String id = 'line-1',
    String productId = 'sugar',
    int qty = 50000,
    int lineNo = 1,
  }) {
    final now = DateTime.now();
    return BulkOrderLine(
      id: id,
      orderId: orderId,
      lineNo: lineNo,
      productId: productId,
      productNameSnapshot: productId == 'sugar' ? 'Sugar' : 'Duket',
      unitLabel: 'kuntal',
      unitFactorMilliunits: 1000,
      quantityMilliunits: qty,
      listPriceMinorUnits: 10000,
      unitPriceMinorUnits: 10000,
      workersPriceMinorUnits: 500,
      createdAt: now,
      updatedAt: now,
    );
  }

  BulkOrder order({
    String id = 'f1',
    List<BulkOrderLine>? lines,
  }) {
    final now = DateTime.now();
    return BulkOrder(
      id: id,
      customerId: 'c-1',
      storeId: 'store-1',
      createdBy: 'owner-1',
      createdAt: now,
      updatedAt: now,
      lines: lines ?? [line(orderId: id)],
    );
  }

  test('1. create reserves stock, stamps checked/cost and one reserve row',
      () async {
    await bulk.save(order: order(), userId: 'owner-1');
    expect(await onHand('sugar'), stockStart - 50000);
    final row = (await db.query('bulk_orders', where: "id = 'f1'")).single;
    expect(row['order_no'], 1);
    expect(row['checked_at'], row['created_at']);
    expect(row['checked_by'], 'owner-1');
    final o = await bulk.get('f1');
    expect(o.numberLabel, 'F-00001');
    expect(o.lines.single.unitCostMm, 4000);
    expect(await outboxCount(SyncEntities.bulkOrderReserve), 1);
  });

  test('2. create beyond stock is refused and writes nothing', () async {
    await expectLater(
      bulk.save(
        order: order(id: 'f-big', lines: [line(orderId: 'f-big', qty: 200000)]),
        userId: 'owner-1',
      ),
      throwsA(isA<Exception>()),
    );
    expect(await onHand('sugar'), stockStart);
    expect(await db.query('bulk_orders', where: "id = 'f-big'"), isEmpty);
    expect(await outboxCount(SyncEntities.bulkOrderReserve), 0);
  });

  test('3. edit 50 -> 40 returns 10 to stock', () async {
    await bulk.save(order: order(), userId: 'owner-1');
    expect(await onHand('sugar'), stockStart - 50000);
    final stored = await bulk.get('f1');
    final edited = BulkOrder(
      id: stored.id,
      orderNo: stored.orderNo,
      customerId: stored.customerId,
      storeId: stored.storeId,
      status: stored.status,
      createdBy: stored.createdBy,
      createdAt: stored.createdAt,
      updatedAt: stored.updatedAt,
      checkedAt: stored.checkedAt,
      checkedBy: stored.checkedBy,
      lines: [
        BulkOrderLine(
          id: stored.lines.single.id,
          orderId: stored.id,
          lineNo: 1,
          productId: 'sugar',
          productNameSnapshot: 'Sugar',
          unitLabel: 'kuntal',
          unitFactorMilliunits: 1000,
          quantityMilliunits: 40000,
          listPriceMinorUnits: 10000,
          unitPriceMinorUnits: 10000,
          workersPriceMinorUnits: 500,
          createdAt: stored.lines.single.createdAt,
          updatedAt: stored.lines.single.updatedAt,
        ),
      ],
    );
    await bulk.save(order: edited, userId: 'owner-1');
    expect(await onHand('sugar'), stockStart - 40000);
  });

  test('4. release without payment, take 20 of 30 moves no stock and pays no worker yet',
      () async {
    await bulk.save(order: order(), userId: 'owner-1');
    final before = await onHand('sugar');
    await bulk.release('f1', userId: 'owner-1');
    final o = await bulk.get('f1');
    await bulk.take(
      lineId: o.lines.single.id,
      quantityMilliunits: 20000,
      userId: 'worker-1',
    );
    expect(await onHand('sugar'), before);
    expect(await db.query('workers_pay_entries'), isEmpty);
    final take = (await db.query('bulk_order_takes')).single;
    expect(take['stock_operation_id'], isNull);
    expect(take['kind'], 'TAKE');
  });

  test('5. cancel 10 untaken returns stock and lowers the sale total', () async {
    await bulk.save(order: order(), userId: 'owner-1');
    await bulk.release('f1', userId: 'owner-1');
    final o = await bulk.get('f1');
    await bulk.take(
      lineId: o.lines.single.id,
      quantityMilliunits: 20000,
      userId: 'worker-1',
    );
    final before = await onHand('sugar');
    final totalBefore = (await bulk.get('f1')).grandTotal;
    await bulk.cancelLines(
      orderId: 'f1',
      quantitiesMilliunits: {o.lines.single.id: 10000},
      userId: 'owner-1',
    );
    expect(await onHand('sugar'), before + 10000);
    expect((await bulk.get('f1')).grandTotal, lessThan(totalBefore));
  });

  test('5b. cancel 10 of an unreleased faktur keeps OPEN, +10 stock, revenue 40x',
      () async {
    await bulk.save(order: order(), userId: 'owner-1');
    expect(await onHand('sugar'), stockStart - 50000);
    final o = await bulk.get('f1');
    await bulk.cancelLines(
      orderId: 'f1',
      quantitiesMilliunits: {o.lines.single.id: 10000},
      userId: 'owner-1',
    );
    final row = (await db.query('bulk_orders', where: "id = 'f1'")).single;
    expect(row['status'], 'OPEN');
    expect(await onHand('sugar'), stockStart - 40000);
    final nowDt = DateTime.now();
    final stats = await SqfliteReportingRepository(db).getDashboardStats(
      userId: 'owner-1',
      period: DateRange(
        start: DateTime(nowDt.year, nowDt.month, nowDt.day),
        end: DateTime(nowDt.year, nowDt.month, nowDt.day + 1),
      ),
    );
    expect(stats['revenue'], 40 * 10000);
  });

  BulkOrder paymentOrder({
    required String id,
    required String productId,
    required int qty,
    required int workersPrice,
  }) {
    final now = DateTime.now();
    return BulkOrder(
      id: id,
      customerId: 'c-1',
      storeId: 'store-1',
      createdBy: 'owner-1',
      createdAt: now,
      updatedAt: now,
      lines: [
        BulkOrderLine(
          id: 'l-$id',
          orderId: id,
          lineNo: 1,
          productId: productId,
          productNameSnapshot: productId == 'sugar' ? 'Sugar' : 'Flour',
          unitLabel: 'kuntal',
          unitFactorMilliunits: 1000,
          quantityMilliunits: qty,
          listPriceMinorUnits: 10000,
          unitPriceMinorUnits: 10000,
          workersPriceMinorUnits: workersPrice,
          createdAt: now,
          updatedAt: now,
        ),
      ],
    );
  }

  test('7. payFaktur keeps payment on the selected faktur', () async {
    // F-A: sugar 40 × 10000 + 40 × 990 = 439,600.
    await bulk.save(
      order: paymentOrder(
        id: 'fa',
        productId: 'sugar',
        qty: 40000,
        workersPrice: 990,
      ),
      userId: 'owner-1',
    );
    await bulk.payFaktur(orderId: 'fa',
      cashMinor: 400000,
      bankMinor: 0,
      userId: 'owner-1',
      full: false,
    );
    expect((await bulk.get('fa')).balance, 39600);
    // F-B: flour 80 × 11000 + 80 × 720 = 937,600.
    await bulk.save(
      order: paymentOrder(
        id: 'fb',
        productId: 'flour',
        qty: 80000,
        workersPrice: 720,
      ),
      userId: 'owner-1',
    );
    expect((await bulk.get('fb')).grandTotal, 937600);

    final groupId = await bulk.payFaktur(
      orderId: 'fb',
      cashMinor: 300000,
      bankMinor: 600000,
      full: false,
      userId: 'owner-1',
    );
    // Payment belongs only to the selected faktur.
    expect((await bulk.get('fa')).balance, 39600);
    expect((await bulk.get('fb')).balance, 37600);
    final rows = await db.query('bulk_order_payments', where: 'group_id = ?', whereArgs: [groupId]);
    expect(rows, hasLength(2));
    expect(rows.every((r) => r['order_id'] == 'fb'), isTrue);

    await expectLater(
      bulk.payFaktur(
        orderId: 'fa',
        cashMinor: 99999999,
        bankMinor: 0,
        full: false,
        userId: 'owner-1',
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      bulk.payFaktur(
        orderId: 'fa',
        cashMinor: 1000,
        bankMinor: 0,
        full: true,
        userId: 'owner-1',
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('8. a cash payment needs no open shift', () async {
    await bulk.save(
      order: paymentOrder(
        id: 'fa',
        productId: 'sugar',
        qty: 40000,
        workersPrice: 990,
      ),
      userId: 'owner-1',
    );
    await db.update(
      'shifts',
      {'status': 'CLOSED'},
      where: 'id = ?',
      whereArgs: ['shift-1'],
    );
    await bulk.payFaktur(
      orderId: 'fa',
      cashMinor: 10000,
      bankMinor: 0,
      full: false,
      userId: 'owner-1',
    );
    expect((await bulk.get('fa')).totals.paid, 10000);
  });

  test('faktur cash stays out of the drawer of an open shift', () async {
    await bulk.save(
      order: paymentOrder(
        id: 'fa',
        productId: 'sugar',
        qty: 40000,
        workersPrice: 990,
      ),
      userId: 'owner-1',
    );
    await bulk.payFaktur(
      orderId: 'fa',
      cashMinor: 10000,
      bankMinor: 0,
      full: false,
      userId: 'owner-1',
    );
    final repo = SqfliteShiftRepository(db);
    final shift = await repo.getActiveShift();
    final before = await repo.getShiftSummary(shift!, userId: 'owner-1');
    expect(before['expected_cash'], shift.openingCashMinorUnits);
  });

  test('6. cancel whole order with nothing taken restores start stock',
      () async {
    await bulk.save(order: order(), userId: 'owner-1');
    expect(await onHand('sugar'), stockStart - 50000);
    await bulk.cancelLines(orderId: 'f1', userId: 'owner-1');
    expect(await onHand('sugar'), stockStart);
    expect((await db.query('bulk_orders', where: "id = 'f1'")).single['status'],
        'CANCELLED');
    await expectLater(
      bulk.save(order: order(), userId: 'owner-1'),
      throwsA(predicate((e) => '$e'.contains('This faktur was cancelled.'))),
    );
    expect(await onHand('sugar'), stockStart);
  });

  test('9. leaveForPickup marks rest later, Finished, handover takes no stock',
      () async {
    await bulk.save(
      order: order(
        lines: [
          line(orderId: 'f1', id: 'l-sugar', productId: 'sugar', qty: 50000),
          line(orderId: 'f1', id: 'l-duket', productId: 'duket', qty: 20000,
              lineNo: 2),
        ],
      ),
      userId: 'owner-1',
    );
    await bulk.release('f1', userId: 'owner-1');
    await bulk.take(
      lineId: 'l-sugar',
      quantityMilliunits: 50000,
      userId: 'worker-1',
    );
    final stockBefore = await onHand('duket');
    await bulk.leaveForPickup(orderId: 'f1', userId: 'owner-1');

    final o = await bulk.get('f1');
    final duketLine = o.lines.firstWhere((l) => l.id == 'l-duket');
    expect(BulkOrderMath.isLeftForPickup(duketLine, o.takes), isTrue);
    expect(BulkOrderMath.leftForPickup(duketLine, o.takes), 20000);
    expect(o.step, BulkOrderStep.finished);
    expect(o.hasPickupLeft, isTrue);
    expect(await onHand('duket'), stockBefore);
    final later = await db.query(
      'bulk_order_takes',
      where: "kind = 'LATER'",
    );
    expect(later, hasLength(1));
    expect(later.single['stock_operation_id'], isNull);

    // Pickups hand over (ordinary take) of the 20 left for pickup.
    await bulk.take(
      lineId: 'l-duket',
      quantityMilliunits: 20000,
      userId: 'worker-1',
    );
    final after = await bulk.get('f1');
    final duketAfter = after.lines.firstWhere((l) => l.id == 'l-duket');
    expect(BulkOrderMath.leftForPickup(duketAfter, after.takes), 0);
    expect(after.hasPickupLeft, isFalse);
    expect(await onHand('duket'), stockBefore);
    final loads = await db.query(
      'workers_pay_entries',
      where: "kind = 'BULK_LOAD'",
    );
    expect(loads, hasLength(2));
  });

  test('D-fix1: the store cannot change after the faktur exists', () async {
    await db.insert('stores', {
      'id': 'store-2',
      'name': 'Second',
      'pos_direct_deduction': 1,
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
    await db.insert('store_inventory', {
      'id': 'stock2-sugar',
      'store_id': 'store-2',
      'product_id': 'sugar',
      'on_hand_milliunits': 100000,
      'reorder_milliunits': 0,
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
    await bulk.save(order: order(), userId: 'owner-1');
    final stored = await bulk.get('f1');
    final moved = BulkOrder(
      id: stored.id,
      orderNo: stored.orderNo,
      customerId: stored.customerId,
      storeId: 'store-2',
      createdBy: stored.createdBy,
      createdAt: stored.createdAt,
      updatedAt: stored.updatedAt,
      checkedAt: stored.checkedAt,
      checkedBy: stored.checkedBy,
      lines: stored.lines,
    );
    await expectLater(
      bulk.save(order: moved, userId: 'owner-1'),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('The store cannot change after the faktur is created.'),
        ),
      ),
    );
    expect(await onHand('sugar'), stockStart - 50000);
    expect(
      (await db.query('store_inventory',
              where: "store_id = 'store-2' AND product_id = 'sugar'"))
          .single['on_hand_milliunits'],
      100000,
    );
  });

  test('D-fix2: cancelling a paid faktur writes one REFUND and returns stock',
      () async {
    await addCashIn();
    await bulk.save(order: order(), userId: 'owner-1');
    await bulk.release('f1', userId: 'owner-1');
    await bulk.payFaktur(orderId: 'f1',
      cashMinor: 100000,
      bankMinor: 0,
      userId: 'owner-1',
      full: false,
    );
    await bulk.cancelLines(
      orderId: 'f1',
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    final refunds = await db.query(
      'bulk_order_payments',
      where: "order_id = 'f1' AND kind = 'REFUND'",
    );
    expect(refunds, hasLength(1));
    expect(refunds.single['amount_minor_units'], 100000);
    expect(refunds.single['method'], 'CASH');
    expect(await onHand('sugar'), stockStart);
    expect((await bulk.get('f1')).balance, 0);
  });

  test('D-fix3: a cashier edit keeps the owner changed price', () async {
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'permissions': '["bulk_orders"]',
      'created_at': DateTime.now().toIso8601String(),
    });
    await bulk.save(order: order(), userId: 'owner-1');
    var stored = await bulk.get('f1');
    final ownerEdit = BulkOrder(
      id: stored.id,
      orderNo: stored.orderNo,
      customerId: stored.customerId,
      storeId: stored.storeId,
      createdBy: stored.createdBy,
      createdAt: stored.createdAt,
      updatedAt: stored.updatedAt,
      checkedAt: stored.checkedAt,
      checkedBy: stored.checkedBy,
      lines: [
        BulkOrderLine(
          id: stored.lines.single.id,
          orderId: stored.id,
          lineNo: 1,
          productId: 'sugar',
          productNameSnapshot: 'Sugar',
          unitLabel: 'kuntal',
          unitFactorMilliunits: 1000,
          quantityMilliunits: 10000,
          cancelledMilliunits: 0,
          listPriceMinorUnits: 10000,
          unitPriceMinorUnits: 900,
          workersPriceMinorUnits: 500,
          createdAt: stored.lines.single.createdAt,
          updatedAt: stored.lines.single.updatedAt,
        ),
      ],
    );
    await bulk.save(order: ownerEdit, userId: 'owner-1');
    stored = await bulk.get('f1');
    final cashierEdit = BulkOrder(
      id: stored.id,
      orderNo: stored.orderNo,
      customerId: stored.customerId,
      storeId: stored.storeId,
      createdBy: stored.createdBy,
      createdAt: stored.createdAt,
      updatedAt: stored.updatedAt,
      checkedAt: stored.checkedAt,
      checkedBy: stored.checkedBy,
      lines: [
        BulkOrderLine(
          id: stored.lines.single.id,
          orderId: stored.id,
          lineNo: 1,
          productId: 'sugar',
          productNameSnapshot: 'Sugar',
          unitLabel: 'kuntal',
          unitFactorMilliunits: 1000,
          quantityMilliunits: 12000,
          cancelledMilliunits: 0,
          listPriceMinorUnits: 10000,
          unitPriceMinorUnits: 1,
          workersPriceMinorUnits: 500,
          createdAt: stored.lines.single.createdAt,
          updatedAt: stored.lines.single.updatedAt,
        ),
      ],
    );
    await bulk.save(order: cashierEdit, userId: 'cashier-1');
    final after = await bulk.get('f1');
    expect(after.lines.single.unitPriceMinorUnits, 900);
    expect(after.itemsTotal, 10800);
  });

  test('D-fix4: minimum quantity compares active quantity with taken only',
      () async {
    await bulk.save(order: order(), userId: 'owner-1');
    await bulk.release('f1', userId: 'owner-1');
    await bulk.cancelLines(
      orderId: 'f1',
      quantitiesMilliunits: {'line-1': 10000},
      userId: 'owner-1',
    );
    await bulk.take(
      lineId: 'line-1',
      quantityMilliunits: 35000,
      userId: 'worker-1',
    );
    final stored = await bulk.get('f1');
    BulkOrder edit(int activeQty) => BulkOrder(
      id: stored.id,
      orderNo: stored.orderNo,
      customerId: stored.customerId,
      storeId: stored.storeId,
      createdBy: stored.createdBy,
      createdAt: stored.createdAt,
      updatedAt: stored.updatedAt,
      checkedAt: stored.checkedAt,
      checkedBy: stored.checkedBy,
      releasedAt: stored.releasedAt,
      releasedBy: stored.releasedBy,
      lines: [
        BulkOrderLine(
          id: stored.lines.single.id,
          orderId: stored.id,
          lineNo: 1,
          productId: 'sugar',
          productNameSnapshot: 'Sugar',
          unitLabel: 'kuntal',
          unitFactorMilliunits: 1000,
          quantityMilliunits: activeQty + 10000,
          cancelledMilliunits: 10000,
          listPriceMinorUnits: 10000,
          unitPriceMinorUnits: 900,
          workersPriceMinorUnits: 500,
          createdAt: stored.lines.single.createdAt,
          updatedAt: stored.lines.single.updatedAt,
        ),
      ],
    );
    await expectLater(
      bulk.save(order: edit(34000), userId: 'owner-1'),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('quantity already taken'),
        ),
      ),
    );
    await bulk.save(order: edit(35000), userId: 'owner-1');
    expect((await bulk.get('f1')).lines.single.unitPriceMinorUnits, 900);
  });
}
