import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Phase 5 bulk orders: the local repository enforces every rule the server
/// mirrors — creator edits only while unchecked, owner gates after CHECK,
/// takes move stock once, payments allocate items-first, refunds are
/// required when money exceeds the new totals, and workers' price never
/// touches revenue, the drawer or customer credit.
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
  }) {
    final now = DateTime.now();
    return BulkOrder(
      id: id,
      customerId: 'c-1',
      storeId: 'store-1',
      note: note,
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

  test('creator edits an unchecked order; nobody else can create', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    var o = await fresh('bo-1');
    expect(o.isOpen && !o.isChecked && !o.isReleased, isTrue);
    expect(o.itemsTotal, 20000); // 2 units x 10000
    expect(o.workersTotal, 1000); // 2 units x 500
    expect(o.grandTotal, 21000);

    // Creator edits while unchecked.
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

  test('after PAID only the owner edits; paid stamps line cost', () async {
    // Round 4: I2 - the Check step is gone; Paid stamps checked_at/cost.
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    final checked = await fresh('bo-1');
    expect(checked.isChecked, isTrue);
    expect(checked.lines.single.unitCostMm, 4000);

    // The creator is locked out once checked.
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

  test('release before Paid is refused; paid is owner-only', () async {
    // Round 4: I2 - uncheck is removed; release needs the Paid step.
    await bulk.save(order: order(), userId: 'worker-1');
    await expectLater(
      bulk.markPaidStep('bo-1', userId: 'worker-1'),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      bulk.release('bo-1', userId: 'owner-1'),
      throwsA(isA<Exception>()),
    );
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    await bulk.release('bo-1', userId: 'owner-1');
    expect((await fresh('bo-1')).isReleased, isTrue);
  });

  test('take needs a released order and enough untaken quantity', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1');

    // Unreleased: refused even for the owner.
    await expectLater(
      bulk.take(lineId: 'line-1', quantityMilliunits: 500, userId: 'owner-1'),
      throwsA(isA<Exception>()),
    );

    await bulk.markPaidStep('bo-1', userId: 'owner-1');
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
    'take moves stock once, posts source_kind and one outbox entry',
    () async {
      await bulk.save(order: order(), userId: 'worker-1');
      await bulk.markPaidStep('bo-1', userId: 'owner-1');
      await bulk.markPaidStep('bo-1', userId: 'owner-1');
      await bulk.release('bo-1', userId: 'owner-1');
      final before = await stockOnHand();

      await bulk.take(
        lineId: 'line-1',
        quantityMilliunits: 500,
        userId: 'taker-1',
      );
      expect(await stockOnHand(), before - 500);

      final takes = await db.query('bulk_order_takes');
      expect(takes, hasLength(1));
      expect(takes.single['kind'], 'TAKE');
      final opId = takes.single['stock_operation_id'] as String;

      final operations = await db.query(
        'stock_operations',
        where: 'source_kind = ?',
        whereArgs: ['BULK_ORDER_TAKE'],
      );
      expect(operations, hasLength(1));
      expect(operations.single['id'], opId);
      expect(operations.single['status'], 'POSTED');

      final movements = await db.query(
        'stock_movements',
        where: 'operation_id = ?',
        whereArgs: [opId],
      );
      expect(movements, hasLength(1));

      final outbox = await outboxFor('bulk_order_take');
      expect(outbox, hasLength(1));
      final payload = jsonDecode(
        outbox.single['payload'] as String,
      ) as Map<String, Object?>;
      expect(payload.containsKey('bulk_order_take'), isTrue);
      expect(payload.containsKey('stock_operation'), isTrue);
      expect(payload.containsKey('stock_movements'), isTrue);
    },
  );

  test(
    'take is refused when the store is short; partial takes on two days',
    () async {
      await bulk.save(order: order(), userId: 'worker-1');
      await bulk.markPaidStep('bo-1', userId: 'owner-1');
      await bulk.markPaidStep('bo-1', userId: 'owner-1');
      await bulk.release('bo-1', userId: 'owner-1');

      // Drain the store below the take size (smallest units).
      await db.update(
        'store_inventory',
        {'on_hand_milliunits': 100},
        where: 'id = ?',
        whereArgs: ['stock-1'],
      );
      await expectLater(
        bulk.take(lineId: 'line-1', quantityMilliunits: 500, userId: 'owner-1'),
        throwsA(isA<Exception>()),
      );
      await db.update(
        'store_inventory',
        {'on_hand_milliunits': 10000},
        where: 'id = ?',
        whereArgs: ['stock-1'],
      );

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
      expect(takes, hasLength(2));
      // Taken = 700 billed; untaken = 1300.
      await expectLater(
        bulk.take(
          lineId: 'line-1',
          quantityMilliunits: 1400,
          userId: 'owner-1',
        ),
        throwsA(isA<Exception>()),
      );
    },
  );

  test('untake returns stock as BULK_ORDER_RETURN at line cost', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1'); // stamps unit_cost_mm = 4000
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    await bulk.release('bo-1', userId: 'owner-1');
    final before = await stockOnHand();

    await bulk.take(
      lineId: 'line-1',
      quantityMilliunits: 800,
      userId: 'taker-1',
    );
    expect(await stockOnHand(), before - 800);
    await bulk.untake(
      lineId: 'line-1',
      quantityMilliunits: 300,
      userId: 'owner-1',
    );
    expect(await stockOnHand(), before - 500);

    final operations = await db.query(
      'stock_operations',
      where: 'source_kind = ?',
      whereArgs: ['BULK_ORDER_RETURN'],
    );
    expect(operations, hasLength(1));
    expect(operations.single['kind'], 'ADJUSTMENT');
    final movements = await db.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [operations.single['id']],
    );
    expect(movements, hasLength(1));
    expect(movements.single['kind'], 'ADJUSTMENT_IN');
    // Returned at the line's CHECK-stamped cost (avg_cost_mm = 4000).
    expect(movements.single['unit_cost_mm'], 4000);
    final takeRows = await db.query('bulk_order_takes');
    expect(takeRows.where((t) => t['kind'] == 'RETURN'), hasLength(1));
  });

  test('pay allocates cash then bank; cash needs an open shift', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1');

    // itemsTotal 20000, workersTotal 1000, grand 21000.
    // Cash covers items; bank covers part of workers.
    await bulk.pay(
      orderId: 'bo-1',
      cashMinorUnits: 20000,
      bankMinorUnits: 500,
      userId: 'owner-1',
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
    expect(cash['shift_id'], 'shift-1');
    final bank = payments.firstWhere((p) => p['method'] == 'BANK');
    expect(bank['items_part_minor_units'], 0);
    expect(bank['workers_part_minor_units'], 500);

    // Over-payment beyond balance is refused.
    await expectLater(
      bulk.pay(
        orderId: 'bo-1',
        cashMinorUnits: 1000,
        bankMinorUnits: 0,
        userId: 'owner-1',
      ),
      throwsA(isA<StateError>()),
    );

    // Cash with no open shift is refused; bank alone still works.
    await db.update(
      'shifts',
      {'status': 'CLOSED'},
      where: 'id = ?',
      whereArgs: ['shift-1'],
    );
    await expectLater(
      bulk.pay(
        orderId: 'bo-1',
        cashMinorUnits: 100,
        bankMinorUnits: 0,
        userId: 'owner-1',
      ),
      throwsA(isA<Exception>()),
    );
    await db.update(
      'shifts',
      {'status': 'OPEN'},
      where: 'id = ?',
      whereArgs: ['shift-1'],
    );
  });

  test(
    // Round 4: H2 bulk-order CASH payments count IN FULL in the drawer
    // (items part + workers part); the round-2 items-only rule is gone.
    'drawer expected cash counts the full CASH payment (items + workers)',
    () async {
      await bulk.save(order: order(), userId: 'worker-1');
      await bulk.markPaidStep('bo-1', userId: 'owner-1');
      // Pay the whole grand total: 20000 items + 1000 workers.
      await bulk.pay(
        orderId: 'bo-1',
        cashMinorUnits: 21000,
        bankMinorUnits: 0,
        userId: 'owner-1',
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
      expect(summary['cash_sales'], 21000); // items + workers in full
      expect(summary['bank_sales'], 0);
      expect(summary['expected_cash'], 21000);
    },
  );

  test(
    'customer credit counts checked items and workers balance; delete guard',
    () async {
      // Unchecked order: no debt yet.
      await bulk.save(order: order(), userId: 'worker-1');
      var credits = await credit.listCustomerCredits();
      var c1 = credits.firstWhere((c) => c.customer.id == 'c-1');
      expect(c1.outstandingMinorUnits, 0);

      await bulk.markPaidStep('bo-1', userId: 'owner-1');
      credits = await credit.listCustomerCredits();
      c1 = credits.firstWhere((c) => c.customer.id == 'c-1');
      // Round 4: B2 the workers' price is part of the customer's debt.
      expect(c1.outstandingMinorUnits, 21000);

      // Partial payment reduces debt by the items part only: the bank 1000
      // allocates items-first against the remaining 15000 items balance.
      await bulk.pay(
        orderId: 'bo-1',
        cashMinorUnits: 5000,
        bankMinorUnits: 1000,
        userId: 'owner-1',
      );
      credits = await credit.listCustomerCredits();
      c1 = credits.firstWhere((c) => c.customer.id == 'c-1');
      expect(c1.outstandingMinorUnits, 15000); // Round 4: B2

      // A debtor cannot be deleted.
      await expectLater(
        credit.deleteCustomer('c-1', actorUserId: 'owner-1'),
        throwsA(isA<Exception>()),
      );
    },
  );

  test('cancel after partial payment requires refund rows', () async {
    await bulk.save(order: order(), userId: 'worker-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    await bulk.pay(
      orderId: 'bo-1',
      cashMinorUnits: 15000,
      bankMinorUnits: 0,
      userId: 'owner-1',
    );

    // Cancelling everything over-collects: refund needed, refused without
    // a method.
    await expectLater(
      bulk.cancelLines(orderId: 'bo-1', userId: 'owner-1'),
      throwsA(predicate((e) => e.toString().contains('Refund'))),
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
    expect(refunds.single['shift_id'], 'shift-1');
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

    await bulk.markPaidStep('bo-1', userId: 'owner-1');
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
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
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
}
