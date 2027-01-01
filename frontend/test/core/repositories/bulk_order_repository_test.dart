import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Fakturs: the local repository enforces every rule the
/// server mirrors — create records the sale and takes the stock, only the
/// owner edits after release, takes move no stock, payments allocate
/// items-first, refunds are required when money exceeds the new totals, and
/// faktur debt never touches customer credit.
void main() {
  late Database db;
  late BulkOrderRepository bulk;
  late CreditRepository credit;
  late ShiftRepository shifts;
  late ReportingRepository reporting;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    bulk = SqfliteBulkOrderRepository(db);
    credit = SqfliteCreditRepository(db);
    shifts = SqfliteShiftRepository(db);
    reporting = SqfliteReportingRepository(db);
    final now = DateTime.now().toIso8601String();
    Future<void> user(
      String id,
      String role, {
      List<String> permissions = const [],
    }) => db.insert('users', {
      'id': id,
      'username': id,
      'password_hash': 'x',
      'salt': 'x',
      'role': role,
      'permissions': jsonEncode(permissions),
      'created_at': now,
    });
    await user('owner-1', 'OWNER');
    await user('worker-1', 'CASHIER', permissions: ['bulk_orders']);
    await user('taker-1', 'CASHIER', permissions: ['bulk_orders_take']);
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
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
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 5000,
      'avg_cost_mm': 4000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Walk-in Customer',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'c-1',
      'added_by': 'owner-1',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 10000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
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

  BulkOrderLine line({
    String id = 'line-1',
    String orderId = 'bo-1',
    int lineNo = 1,
    int qty = 2000,
    int price = 10000,
    int workers = 500,
    int factor = 1000,
    String? label,
  }) {
    final now = DateTime.now();
    return BulkOrderLine(
      id: id,
      orderId: orderId,
      lineNo: lineNo,
      productId: 'prod-1',
      productNameSnapshot: 'Flour',
      unitLabel: label,
      unitFactorMilliunits: factor,
      quantityMilliunits: qty,
      listPriceMinorUnits: price,
      unitPriceMinorUnits: price,
      workersPriceMinorUnits: workers,
      createdAt: now,
      updatedAt: now,
    );
  }

  BulkOrder order({
    String id = 'bo-1',
    List<BulkOrderLine>? lines,
    String? note,
    bool discountOn = false,
    int frontBalance = 0,
  }) {
    final now = DateTime.now();
    return BulkOrder(
      id: id,
      customerId: 'c-1',
      storeId: 'store-1',
      note: note,
      discountOn: discountOn,
      frontBalance: frontBalance,
      createdBy: 'worker-1',
      createdAt: now,
      updatedAt: now,
      lines: lines ?? [line()],
    );
  }

  Future<BulkOrder> fresh(String id) => bulk.get(id);

  Future<int> stockOnHand() async {
    final rows = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['store-1', 'prod-1'],
    );
    return (rows.single['on_hand_milliunits'] as num).toInt();
  }

  Future<List<Map<String, Object?>>> outboxFor(String entity) =>
      db.query('sync_outbox', where: 'entity_type = ?', whereArgs: [entity]);

  test('creator edits before release; others without the right cannot', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    var o = await fresh('bo-1');
    // A faktur is a recorded sale from the moment it exists.
    expect(o.isOpen && o.isChecked && !o.isReleased, isTrue);
    expect(o.itemsTotal, 20000); // 2 units x 10000
    expect(o.workersTotal, 1000); // 2 units x 500
    expect(o.grandTotal, 21000);

    // Creator edits before release.
    await bulk.save(
      order: order(lines: [line(qty: 3000)]),
      userId: 'worker-1',
    );
    expect((await fresh('bo-1')).itemsTotal, 30000);

    // A different non-owner cannot edit.
    await expectLater(
      bulk.save(
        order: order(lines: [line(qty: 4000)]),
        userId: 'taker-1',
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('create stamps line cost; after release only the owner edits', () async {
    // Create stamps checked_at and the line cost.
    await bulk.save(order: order(), userId: 'worker-1');
    final checked = await fresh('bo-1');
    expect(checked.isChecked, isTrue);
    expect(checked.lines.single.unitCostMm, 4000);

    // The creator is locked out once released.
    await bulk.release('bo-1', userId: 'owner-1');
    await expectLater(
      bulk.save(
        order: order(lines: [line(qty: 5000)]),
        userId: 'worker-1',
      ),
      throwsA(isA<Exception>()),
    );
    // The owner can still edit.
    await bulk.save(
      order: order(lines: [line(qty: 5000, price: 8000)]),
      userId: 'owner-1',
    );
    final edited = await fresh('bo-1');
    expect(edited.itemsTotal, 40000); // 5 x 8000
    expect(edited.lines.single.unitCostMm, 4000);
  });

  test('release needs no payment; entry users release and only owners pay', () async {
    // Payment and release are independent.
    await bulk.save(order: order(), userId: 'worker-1');
    await expectLater(
      bulk.payFaktur(orderId: 'bo-1', cashMinor: 0, bankMinor: 100, full: false, userId: 'worker-1'),
      throwsA(isA<Exception>()),
    );
    await bulk.release('bo-1', userId: 'worker-1');
    expect((await fresh('bo-1')).isReleased, isTrue);
  });

  test('take needs a released order and enough untaken quantity', () async {
    await bulk.save(order: order(), userId: 'worker-1');

    // Unreleased: refused even for the owner.
    await expectLater(
      bulk.take(lineId: 'line-1', quantityMilliunits: 500, userId: 'owner-1'),
      throwsA(isA<Exception>()),
    );
    await bulk.release('bo-1', userId: 'owner-1');
    // Over untaken (2000 billed): refused.
    await expectLater(
      bulk.take(lineId: 'line-1', quantityMilliunits: 2500, userId: 'owner-1'),
      throwsA(isA<Exception>()),
    );
    // A taker without the feature is refused.
    await expectLater(
      bulk.take(lineId: 'line-1', quantityMilliunits: 500, userId: 'worker-1'),
      throwsA(isA<Exception>()),
    );
  });

  test(
    'create takes the stock once; a take moves none and queues one entry',
    () async {
      final start = await stockOnHand();
      await bulk.save(order: order(), userId: 'worker-1');
      await bulk.release('bo-1', userId: 'owner-1');
      // The whole 2000 left at create, nothing leaves twice.
      expect(await stockOnHand(), start - 2000);

      await bulk.take(
        lineId: 'line-1',
        quantityMilliunits: 500,
        userId: 'taker-1',
      );
      expect(await stockOnHand(), start - 2000);

      final takes = await db.query('bulk_order_takes');
      expect(takes, hasLength(1));
      expect(takes.single['kind'], 'TAKE');
      expect(takes.single['stock_operation_id'], isNull);

      final operations = await db.query(
        'stock_operations',
        where: 'source_kind = ?',
        whereArgs: ['BULK_ORDER_RESERVE'],
      );
      expect(operations, hasLength(1));
      expect(operations.single['source_id'], 'bo-1');
      expect(operations.single['status'], 'POSTED');

      final movements = await db.query(
        'stock_movements',
        where: 'operation_id = ?',
        whereArgs: [operations.single['id']],
      );
      expect(movements, hasLength(1));
      expect(await outboxFor('bulk_order_reserve'), hasLength(1));

      final outbox = await outboxFor('bulk_order_take');
      expect(outbox, hasLength(1));
      final payload = jsonDecode(
        outbox.single['payload'] as String,
      ) as Map<String, Object?>;
      expect(payload.containsKey('bulk_order_take'), isTrue);
      expect(payload.containsKey('stock_operation'), isFalse);
      expect(payload.containsKey('stock_movements'), isFalse);
    },
  );

  test(
    'a take uses the reserved stock, not the free stock; partial takes',
    () async {
      await bulk.save(order: order(), userId: 'worker-1');
      await bulk.release('bo-1', userId: 'owner-1');

      // Free stock below the take size: the goods were reserved at create,
      // so the take still works and moves nothing.
      await db.update(
        'store_inventory',
        {'on_hand_milliunits': 100},
        where: 'id = ?',
        whereArgs: ['stock-1'],
      );
      await bulk.take(
        lineId: 'line-1',
        quantityMilliunits: 500,
        userId: 'taker-1',
      );
      expect(await stockOnHand(), 100);

      await bulk.take(
        lineId: 'line-1',
        quantityMilliunits: 400,
        userId: 'taker-1',
      );
      await bulk.take(
        lineId: 'line-1',
        quantityMilliunits: 300,
        userId: 'taker-1',
      );
      final takes = await db.query(
        'bulk_order_takes',
        where: 'kind = ?',
        whereArgs: ['TAKE'],
      );
      expect(takes, hasLength(3));
      // Taken = 1200 billed; untaken = 800.
      await expectLater(
        bulk.take(
          lineId: 'line-1',
          quantityMilliunits: 900,
          userId: 'owner-1',
        ),
        throwsA(isA<Exception>()),
      );
    },
  );

  test('release cannot be removed until all given goods are undone', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.release('bo-1', userId: 'owner-1');
    await bulk.take(lineId: 'line-1', quantityMilliunits: 800, userId: 'taker-1');
    await expectLater(bulk.unrelease('bo-1', userId: 'owner-1'),
        throwsA(predicate((e) => '$e'.contains('1 item was already given'))));
    expect((await fresh('bo-1')).isReleased, isTrue);
    await bulk.untake(lineId: 'line-1', quantityMilliunits: 800, userId: 'owner-1');
    await bulk.unrelease('bo-1', userId: 'owner-1');
    expect((await fresh('bo-1')).isReleased, isFalse);
  });

  test('untake moves no stock; cancel returns it at line cost', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.release('bo-1', userId: 'owner-1');
    final before = await stockOnHand();

    await bulk.take(
      lineId: 'line-1',
      quantityMilliunits: 800,
      userId: 'taker-1',
    );
    expect(await stockOnHand(), before);
    await bulk.untake(
      lineId: 'line-1',
      quantityMilliunits: 300,
      userId: 'owner-1',
    );
    expect(await stockOnHand(), before);
    expect(
      await db.query(
        'stock_operations',
        where: 'source_kind = ?',
        whereArgs: ['BULK_ORDER_RETURN'],
      ),
      isEmpty,
    );

    // 800 - 300 = 500 given, 1500 untaken: cancelling 1000 returns 1000.
    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 1000},
      userId: 'owner-1',
    );
    expect(await stockOnHand(), before + 1000);
    final movements = await db.query(
      'stock_movements',
      where: "kind = 'ADJUSTMENT_IN'",
    );
    expect(movements, hasLength(1));
    // Returned at the cost stamped at create (avg_cost_mm = 4000).
    expect(movements.single['unit_cost_mm'], 4000);
    final takeRows = await db.query('bulk_order_takes');
    expect(takeRows.where((t) => t['kind'] == 'RETURN'), hasLength(1));
  });

  test('pay allocates cash then bank; it needs no open shift', () async {
    await bulk.save(order: order(), userId: 'worker-1');

    // itemsTotal 20000, workersTotal 1000, grand 21000.
    // Cash covers items; bank covers part of workers.
    await bulk.payFaktur(orderId: 'bo-1',
      cashMinor: 20000,
      bankMinor: 500,
      userId: 'owner-1',
      full: false,
    );
    var o = await fresh('bo-1');
    expect(o.itemsPaid, 20000);
    expect(o.workersPaid, 500);
    expect(o.itemsBalance, 0);
    expect(o.workersBalance, 500);
    final payments = await db.query('bulk_order_payments');
    expect(payments, hasLength(2));
    final cash = payments.firstWhere((p) => p['method'] == 'CASH');
    expect(cash['items_part_minor_units'], 20000);
    expect(cash['workers_part_minor_units'], 0);
    final bank = payments.firstWhere((p) => p['method'] == 'BANK');
    expect(bank['items_part_minor_units'], 0);
    expect(bank['workers_part_minor_units'], 500);

    // Over-payment beyond balance is refused.
    await expectLater(
      bulk.payFaktur(orderId: 'bo-1',
        cashMinor: 1000,
        bankMinor: 0,
        userId: 'owner-1',
        full: false,
      ),
      throwsA(isA<Exception>()),
    );

    // Paid is a note on the faktur: cash needs no open shift.
    await db.update('shifts', {'status': 'CLOSED'});
    await bulk.payFaktur(orderId: 'bo-1',
      cashMinor: 100,
      bankMinor: 0,
      userId: 'owner-1',
      full: false,
    );
    expect((await fresh('bo-1')).workersPaid, 600);
  });

  test(
    // Faktur money is only a note for the print and the sales history.
    'the drawer does not count a CASH faktur payment',
    () async {
      await bulk.save(order: order(), userId: 'worker-1');
      // Pay the whole grand total: 20000 items + 1000 workers.
      await bulk.payFaktur(orderId: 'bo-1',
        cashMinor: 21000,
        bankMinor: 0,
        userId: 'owner-1',
        full: false,
      );
      final payments = await db.query('bulk_order_payments');
      final cash = payments.firstWhere((p) => p['method'] == 'CASH');
      expect(cash['items_part_minor_units'], 20000);
      expect(cash['workers_part_minor_units'], 1000);

      final shift = Shift.fromMap(
        (await db.query(
          'shifts',
          where: 'id = ?',
          whereArgs: ['shift-1'],
        )).single,
      );
      final summary = await shifts.getShiftSummary(shift, userId: 'owner-1');
      expect(summary['cash_sales'], 0);
      expect(summary['bank_sales'], 0);
      expect(summary['expected_cash'], 0);
    },
  );

  test(
    'faktur debt stays in Faktur, never in customer credit; delete guard',
    () async {
      // The debt lives only in Faktur.
      await bulk.save(order: order(), userId: 'worker-1');

      expect((await fresh('bo-1')).balance, 21000);

      await bulk.payFaktur(orderId: 'bo-1',
        cashMinor: 5000,
        bankMinor: 1000,
        userId: 'owner-1',
        full: false,
      );
      expect((await fresh('bo-1')).balance, 15000);

      // A debtor cannot be deleted.
      await expectLater(
        credit.deleteCustomer('c-1', actorUserId: 'owner-1'),
        throwsA(isA<Exception>()),
      );
    },
  );

  test('cancel after partial payment requires refund rows', () async {
    await addCashIn();
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.payFaktur(orderId: 'bo-1',
      cashMinor: 15000,
      bankMinor: 0,
      userId: 'owner-1',
      full: false,
    );

    // Cancelling everything over-collects: refund needed, refused without
    // a method.
    await expectLater(
      bulk.cancelLines(orderId: 'bo-1', userId: 'owner-1'),
      throwsA(predicate((e) => e.toString().contains('Choose how to give the money back'))),
    );

    await bulk.cancelLines(
      orderId: 'bo-1',
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    final o = await fresh('bo-1');
    expect(o.isCancelled || o.itemsBalance == 0, isTrue);
    final refunds = await db.query(
      'bulk_order_payments',
      where: "kind = 'REFUND'",
    );
    expect(refunds, hasLength(1));
    expect(refunds.single['method'], 'CASH');
    expect(refunds.single['amount_minor_units'], 15000);
  });

  test('revenue lands on the check day and excludes workers price', () async {
    final day1 = DateTime.now().subtract(const Duration(days: 1));
    final day2 = DateTime.now();
    DateRange range(DateTime d) => DateRange(
      start: DateTime(d.year, d.month, d.day),
      end: DateTime(d.year, d.month, d.day + 1),
    );

    await bulk.save(order: order(), userId: 'worker-1');
    // Created "yesterday" is not possible — created_at is now; check today.
    // Revenue must appear on the check day, not before.
    var statsBefore = await reporting.getDashboardStats(
      userId: 'owner-1',
      period: range(day1),
    );
    expect(statsBefore['revenue'], 0);
    expect(statsBefore['sales_count'], 0);
    statsBefore = await reporting.getDashboardStats(
      userId: 'owner-1',
      period: range(day1),
    );
    expect(statsBefore['revenue'], 0);

    final statsToday = await reporting.getDashboardStats(
      userId: 'owner-1',
      period: range(day2),
    );
    // itemsTotal 20000 only; workers' 1000 excluded; one sale counted.
    expect(statsToday['revenue'], 20000);
    expect(statsToday['sales_count'], 1);

    // An owner price edit moves revenue.
    await bulk.save(
      order: order(lines: [line(qty: 2000, price: 12000)]),
      userId: 'owner-1',
    );
    final statsEdited = await reporting.getDashboardStats(
      userId: 'owner-1',
      period: range(day2),
    );
    expect(statsEdited['revenue'], 24000);
  });

  test('stock loss ignores take/return movements', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.release('bo-1', userId: 'owner-1');
    await bulk.take(
      lineId: 'line-1',
      quantityMilliunits: 500,
      userId: 'taker-1',
    );
    await bulk.untake(
      lineId: 'line-1',
      quantityMilliunits: 200,
      userId: 'owner-1',
    );

    final from = DateTime.now().subtract(const Duration(days: 1));
    final to = DateTime.now().add(const Duration(days: 1));
    final losses = await reporting.stockLosses(
      from: from,
      to: to,
      userId: 'owner-1',
    );
    expect(losses, isEmpty);
  });
  test('discount switch changes automatic prices and preserves a manual price', () async {
    await db.update('products', {'discount_price_minor_units': 8000}, where: 'id = ?', whereArgs: ['prod-1']);
    await bulk.save(order: order(lines: [line(qty: 1000), line(id: 'line-2', lineNo: 2, qty: 1000)]), userId: 'worker-1');
    await bulk.save(order: order(lines: [line(qty: 1000), line(id: 'line-2', lineNo: 2, qty: 1000, price: 9500)]), userId: 'owner-1');
    await bulk.save(order: order(discountOn: true, frontBalance: 3000, lines: [
      line(qty: 1000), line(id: 'line-2', lineNo: 2, qty: 1000, price: 9500),
    ]), userId: 'owner-1');
    final o = await fresh('bo-1');
    expect(o.lines.map((l) => l.unitPriceMinorUnits), [8000, 9500]);
    expect(o.frontBalance, 3000);
    expect(o.totals.frontTotal, 3000);
  });

  test('the discount switch reaches a filled faktur, there and back, but not one with money on it', () async {
    await db.update('products', {'discount_price_minor_units': 8000}, where: 'id = ?', whereArgs: ['prod-1']);
    await bulk.save(order: order(lines: [line(qty: 1000)]), userId: 'worker-1');
    final product = Product.fromMap((await db.query('products', where: 'id = ?', whereArgs: ['prod-1'])).single);
    var o = await fresh('bo-1');
    expect(BulkOrderMath.totalWithDiscount(o, true, {'prod-1': product}), 8500);
    expect(BulkOrderMath.totalWithDiscount(o, true, {}), isNull);

    await bulk.save(order: o.withDiscount(true), userId: 'owner-1');
    o = await fresh('bo-1');
    expect((o.discountOn, o.grandTotal), (true, 8500));
    await bulk.save(order: o.withDiscount(false), userId: 'owner-1');
    o = await fresh('bo-1');
    expect((o.discountOn, o.grandTotal, o.keepsPrices), (false, 10500, false));

    await bulk.payFaktur(orderId: 'bo-1', cashMinor: 1000, bankMinor: 0, full: false, userId: 'owner-1');
    o = await fresh('bo-1');
    expect(o.keepsPrices, isTrue);
    await expectLater(bulk.save(order: o.withDiscount(true), userId: 'owner-1'), throwsA(isA<Exception>()));
    expect((await fresh('bo-1')).grandTotal, 10500);
  });

  test('payment belongs to one faktur and history requires completion and zero balance', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.save(order: order(id: 'bo-2', lines: [line(id: 'line-2', orderId: 'bo-2')]), userId: 'worker-1');
    await expectLater(bulk.archive('bo-2', userId: 'worker-1'), throwsA(isA<Exception>()));
    await bulk.payFaktur(orderId: 'bo-2', cashMinor: 0, bankMinor: 21000, full: true, userId: 'owner-1');
    expect((await fresh('bo-1')).balance, 21000);
    expect((await fresh('bo-2')).balance, 0);
    await expectLater(bulk.payFaktur(orderId: 'bo-1', cashMinor: 0, bankMinor: 21001, full: false, userId: 'owner-1'), throwsA(isA<Exception>()));
    await bulk.release('bo-2', userId: 'worker-1');
    await bulk.leaveForPickup(orderId: 'bo-2', userId: 'worker-1');
    await bulk.archive('bo-2', userId: 'worker-1');
    expect((await fresh('bo-2')).archivedAt, isNotNull);
    await bulk.setRestMoved('bo-1', true, userId: 'owner-1');
    final moved = await fresh('bo-1');
    expect(moved.balance, 0);
    expect(moved.itemsTotal, 20000);
  });

  test('money left on a faktur in history is a note: not paid there, not owed', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.release('bo-1', userId: 'worker-1');
    await bulk.leaveForPickup(orderId: 'bo-1', userId: 'worker-1');
    await bulk.payFaktur(orderId: 'bo-1', cashMinor: 1000, bankMinor: 0, full: false, userId: 'owner-1');
    await bulk.archive('bo-1', userId: 'worker-1');
    await expectLater(bulk.payFaktur(orderId: 'bo-1', cashMinor: 5000, bankMinor: 0, full: false, userId: 'owner-1'),
      throwsA(isA<Exception>()));
    final o = await fresh('bo-1');
    // The money already paid stays counted.
    expect((o.balance, o.totals.paid), (20000, 1000));
    final report = await bulk.report(
      from: DateTime.now().subtract(const Duration(days: 1)),
      to: DateTime.now().add(const Duration(days: 1)),
    );
    expect(report.unpaidBalanceMinorUnits, 0);
    // A payment stays a note: the drawer does not move.
    expect(await db.query('cash_movements'), isEmpty);
  });

  test('a wrong payment is taken back, also in history, and counts once', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.release('bo-1', userId: 'worker-1');
    await bulk.leaveForPickup(orderId: 'bo-1', userId: 'worker-1');
    await bulk.payFaktur(orderId: 'bo-1', cashMinor: 6000, bankMinor: 15000, bankName: 'CBE', full: true, userId: 'owner-1');
    await bulk.archive('bo-1', userId: 'worker-1');
    final bank = (await fresh('bo-1')).payments.firstWhere((p) => !p.isCash);
    await expectLater(bulk.undoPayment(bank.id, userId: 'worker-1'), throwsA(isA<Exception>()));
    await expectLater(bulk.undoPayment('nothing', userId: 'owner-1'), throwsA(isA<Exception>()));
    await bulk.undoPayment(bank.id, userId: 'owner-1');
    await bulk.undoPayment(bank.id, userId: 'owner-1');
    final o = await fresh('bo-1');
    expect((o.balance, o.totals.paid, o.payments.length), (15000, 6000, 3));
    expect(o.archivedAt, isNotNull);
    expect(await db.query('cash_movements'), isEmpty);
    expect(await db.query('sync_outbox', where: "entity_id = 'undo:${bank.id}'"), hasLength(1));
    // In history what is left is only a note.
    await expectLater(bulk.payFaktur(orderId: 'bo-1', cashMinor: 0, bankMinor: 5000, bankName: 'CBE', full: false, userId: 'owner-1'),
      throwsA(isA<Exception>()));
    // Money given back for goods can not be taken off a second time.
    final cash = o.payments.firstWhere((p) => p.isCash);
    await bulk.cancelLines(orderId: 'bo-1', quantitiesMilliunits: {'line-1': 1000}, refundMethod: 'BANK', userId: 'owner-1');
    await expectLater(bulk.undoPayment(cash.id, userId: 'owner-1'), throwsA(isA<Exception>()));
  });

  test('a pickups cashier can refund cancelled later goods by bank', () async {
    await db.update('users', {'permissions': jsonEncode(['pickups'])}, where: 'id = ?', whereArgs: ['taker-1']);
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.release('bo-1', userId: 'worker-1');
    await bulk.leaveForPickup(orderId: 'bo-1', userId: 'worker-1');
    await bulk.payFaktur(orderId: 'bo-1', cashMinor: 0, bankMinor: 18000, full: false, userId: 'owner-1');
    await expectLater(bulk.cancelLines(orderId: 'bo-1', quantitiesMilliunits: {'line-1': 400},
      refundMethod: 'REST', userId: 'taker-1'), throwsA(isA<Exception>()));
    await bulk.cancelLines(orderId: 'bo-1', quantitiesMilliunits: {'line-1': 400},
      refundMethod: 'BANK', userId: 'taker-1');
    final o = await fresh('bo-1');
    expect(o.lines.single.cancelledMilliunits, 400);
    expect(o.totals.paid, 13800);
    expect(o.balance, 3000);
  });

}
