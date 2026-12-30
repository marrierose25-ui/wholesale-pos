import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SaleRepository sales;
  late PickupRepository pickups;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    pickups = SqflitePickupRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {'id': 'd-1', 'name': 'PC', 'platform': 'Windows'});
    // A cashier login exists so permission tests can prove a non-owner can
    // neither cancel nor swap.
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'permissions': '["pickups"]',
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
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 2000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
  });

  Future<void> addCashIn([int amount = 100000, String shiftId = 'shift-1']) async {
    await db.insert('cash_movements', {
      'id': 'cash-in-item3',
      'shift_id': shiftId,
      'user_id': 'owner-1',
      'type': 'DEPOSIT',
      'amount_minor_units': amount,
      'reason': 'Cash in',
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  tearDown(() async => db.close());

  Future<void> saveCollectLaterSale() => sales.saveSale(Sale(
    id: 'sale-1',
    receiptNumber: 'CL-1',
    cashierId: 'owner-1',
    deviceId: 'd-1',
    shiftId: 'shift-1',
    customerId: 'c-1',
    customerName: 'Walk-in Customer',
    collectLater: true,
    subtotalMinorUnits: 10000,
    discountMinorUnits: 0,
    totalMinorUnits: 10000,
    amountPaidMinorUnits: 10000,
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      SaleItem(
        id: 'item-1',
        saleId: 'sale-1',
        productId: 'prod-1',
        stockStoreId: 'store-1',
        productNameSnapshot: 'Flour',
        unitPriceSnapshotMinorUnits: 10000,
        quantityText: '1',
        billingQuantityMilliunits: 1000,
        lineTotalMinorUnits: 10000,
        takeNowBillingMilliunits: 0,
      ),
    ],
  ));

  test('listDone goes back past 30 days only when from is given', () async {
    await saveCollectLaterSale();
    await pickups.recordPickup(
      saleId: 'sale-1',
      quantitiesMilliunits: {'item-1': 1000},
      userId: 'owner-1',
    );
    final now = DateTime.now();
    await db.update('sales', {
      'created_at': now.subtract(const Duration(days: 45)).toIso8601String(),
    });
    expect(await pickups.listDone(), isEmpty);
    final done = await pickups.listDone(
      from: now.subtract(const Duration(days: 60)),
    );
    expect(done.single.saleId, 'sale-1');
  });

  test('multiple waves stop at full waiting quantity', () async {
    await saveCollectLaterSale();
    await pickups.recordPickup(
      saleId: 'sale-1',
      quantitiesMilliunits: {'item-1': 400},
      userId: 'owner-1',
    );
    final waiting = await pickups.listWaiting();
    expect(waiting.single.lines.single.waitingMilliunits, 600);
    expect(waiting.single.lines.single.productId, 'prod-1');

    await expectLater(
      pickups.recordPickup(
        saleId: 'sale-1',
        quantitiesMilliunits: {'item-1': 601},
        userId: 'owner-1',
      ),
      throwsException,
    );
    final pickupsAfter = await db.query('sale_pickups');
    expect(pickupsAfter.length, 1);
  });

  test('cancel returns stock at sale cost and refunds the exact share',
      () async {
    await saveCollectLaterSale();
    final refund = await pickups.cancelRemainder(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 200},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    expect(refund, 2000);
    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['stock-1'],
    );
    expect(stock.single['on_hand_milliunits'], 1200);
    // The refund lives on the CANCEL row itself — share ==
    // refunded, no credit_repayments mirror row.
    final cancels = await db.query(
      'sale_pickups',
      where: "kind = 'CANCEL' AND sale_id = 'sale-1'",
    );
    expect(cancels.single['refund_minor_units'], 2000);
    expect(cancels.single['refund_method'], 'CASH');
    expect(cancels.single['shift_id'], 'shift-1');
    expect(
      await db.query('credit_repayments', where: "id LIKE 'refund:%'"),
      isEmpty,
    );
    final operations = await db.query(
      'stock_operations',
      where: "source_kind = ?",
      whereArgs: ['PICKUP_CANCEL'],
    );
    expect(operations.single['status'], 'POSTED');
    final movements = await db.query(
      'stock_movements',
      // Like the cloud's own row: it belongs to the cancellation.
      where:
          'kind = ? AND operation_id IN '
          "(SELECT id FROM stock_operations WHERE source_kind = 'PICKUP_CANCEL')",
      whereArgs: ['ADJUSTMENT_IN'],
    );
    expect(movements.single['quantity_milliunits'], 200);
  });

  test('refunding two lines works when the first never left the stock', () async {
    await saveCollectLaterSale();
    final first = (await db.query('sale_items')).single;
    // A line of an older sale: its goods have no stock movement here.
    await db.insert('sale_items', {...first, 'id': 'item-0'});
    await db.update('sales', {
      'subtotal_minor_units': 20000,
      'total_minor_units': 20000,
      'amount_paid_minor_units': 20000,
    });
    await db.update('sale_payments', {'amount_minor_units': 20000});
    for (final order in [
      {'item-0': 200, 'item-1': 200},
      {'item-1': 200, 'item-0': 200},
    ]) {
      expect(
        await pickups.cancelRemainder(
          saleId: 'sale-1',
          cancelMilliunits: order,
          refundMethod: 'CASH',
          userId: 'owner-1',
        ),
        4000,
      );
    }
    expect(
      await db.query('sale_pickups', where: "kind = 'CANCEL'"),
      hasLength(4),
    );
    expect(
      (await db.query('store_inventory')).single['on_hand_milliunits'],
      1400,
    );
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });

  test('refund of goods an edit added returns them, a void not twice', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('products', {
      'id': 'prod-2',
      'name': 'Sugar',
      'code': 'SU',
      'unit': 'piece',
      'selling_price_minor_units': 5000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-2',
      'store_id': 'store-1',
      'product_id': 'prod-2',
      'on_hand_milliunits': 9000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    Future<List<Object?>> stock() async => [
      for (final row in await db.query('store_inventory', orderBy: 'id'))
        row['on_hand_milliunits'],
    ];
    await saveCollectLaterSale();
    // One more Flour, and Sugar that the sale did not have before.
    await sales.editSale(
      const SaleEdit(
        saleId: 'sale-1',
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: [
          SaleEditLine(
            productId: 'prod-1',
            unitIndex: 0,
            quantityMilliunits: 2000,
            unitPriceMinorUnits: 10000,
          ),
          SaleEditLine(
            productId: 'prod-2',
            unitIndex: 0,
            quantityMilliunits: 6000,
            unitPriceMinorUnits: 5000,
          ),
        ],
        newPayments: SalePaymentSplit(cash: 50000, bank: 0, loan: 0),
      ),
      userId: 'owner-1',
    );
    expect(await stock(), [0, 3000]);
    final sugar = (await db.query(
      'sale_items',
      where: "product_id = 'prod-2'",
    )).single['id'] as String;
    await pickups.cancelRemainder(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 1500, sugar: 4000},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    expect(await stock(), [1500, 7000]);
    await sales.voidSale('sale-1', 'owner-1', 'wrong', refund: RefundWay.cash);
    expect(await stock(), [2000, 9000]);
  });

  test('cash cancel without an open shift is refused', () async {
    await saveCollectLaterSale();
    await db.update('shifts', {'status': 'CLOSED'}, where: 'id = ?', whereArgs: ['shift-1']);
    await expectLater(
      pickups.cancelRemainder(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 100},
        refundMethod: 'CASH',
        userId: 'owner-1',
      ),
      throwsException,
    );
  });

  /// 100.00 sale split 60.00 cash + 40.00 loan (MIXED), all collect-later.
  Future<void> saveMixedCollectLaterSale() => sales.saveSale(Sale(
    id: 'sale-1',
    receiptNumber: 'CL-1',
    cashierId: 'owner-1',
    deviceId: 'd-1',
    shiftId: 'shift-1',
    customerId: 'c-1',
    customerName: 'Walk-in Customer',
    collectLater: true,
    paymentMethod: 'MIXED',
    subtotalMinorUnits: 10000,
    discountMinorUnits: 0,
    totalMinorUnits: 10000,
    amountPaidMinorUnits: 6000,
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      SaleItem(
        id: 'item-1',
        saleId: 'sale-1',
        productId: 'prod-1',
        stockStoreId: 'store-1',
        productNameSnapshot: 'Flour',
        unitPriceSnapshotMinorUnits: 10000,
        quantityText: '1',
        billingQuantityMilliunits: 1000,
        lineTotalMinorUnits: 10000,
        takeNowBillingMilliunits: 0,
      ),
    ],
    payments: [
      SalePayment(
        id: 'pay-cash',
        saleId: 'sale-1',
        method: 'CASH',
        amountMinorUnits: 6000,
        createdAt: DateTime.now(),
      ),
      SalePayment(
        id: 'pay-loan',
        saleId: 'sale-1',
        method: 'LOAN',
        amountMinorUnits: 4000,
        createdAt: DateTime.now(),
      ),
    ],
  ));

  test('void after a LOAN cancel nets debt and returns the cash once (D-VOID)',
      () async {
    // The architect's example, scaled x10: 1000 sale = 600 cash + 400 loan,
    // cancel 300 as LOAN -> outstanding 100, void -> outstanding 0 and the
    // 600 cash tender comes back exactly once.
    await saveMixedCollectLaterSale();
    final cancelRefund = await pickups.cancelRemainder(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 300},
      refundMethod: 'LOAN',
      userId: 'owner-1',
    );
    expect(cancelRefund, 3000);
    // Debt after the cancel: 4000 loan - 3000 credited = 1000.
    expect(await SqfliteSaleRepository.customerOutstandingMinorUnits(db, 'c-1'), 1000);

    final shifts = SqfliteShiftRepository(db);
    final shift = Shift(
      id: 'shift-1',
      cashierId: 'owner-1',
      openingCashMinorUnits: 0,
      status: 'OPEN',
      openedAt: DateTime.now(),
    );
    final beforeVoid = await shifts.getShiftSummary(shift);

    await sales.voidSale('sale-1', 'owner-1', 'customer changed mind',
        refund: RefundWay.cash);

    // Voiding drops the LOAN tender AND its LOAN cancel credit out of the
    // derived balance together, so the debt disappears without a refund row.
    expect(await SqfliteSaleRepository.customerOutstandingMinorUnits(db, 'c-1'), 0);
    expect(
      await db.query('credit_repayments', where: "id LIKE 'refund:%'"),
      isEmpty,
    );

    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['stock-1'],
    );
    // 2000 opening - 1000 sold + 300 cancelled + 700 void restoration.
    expect(stock.single['on_hand_milliunits'], 2000);
    final restorations = await db.query(
      'stock_movements',
      where: "kind = ? AND sale_id = ?",
      whereArgs: ['VOID_RESTORATION', 'sale-1'],
    );
    expect(restorations.single['quantity_milliunits'], 700);

    // The cash leg: the voided sale's 60.00 tender leaves the drawer once;
    // the LOAN cancel never touched it.
    final afterVoid = await shifts.getShiftSummary(shift);
    expect(
      (afterVoid['expected_cash'] as int) - (beforeVoid['expected_cash'] as int),
      -6000,
    );
    expect(await pickups.listWaiting(), isEmpty);
  });

  test('a LOAN cancel is not limited by the customer balance',
      () async {
    await sales.saveSale(Sale(
      id: 'sale-1',
      receiptNumber: 'CL-1',
      cashierId: 'owner-1',
      deviceId: 'd-1',
      shiftId: 'shift-1',
      customerId: 'c-1',
      customerName: 'Walk-in Customer',
      collectLater: true,
      paymentMethod: 'LOAN',
      subtotalMinorUnits: 10000,
      discountMinorUnits: 0,
      totalMinorUnits: 10000,
      amountPaidMinorUnits: 10000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-1',
          saleId: 'sale-1',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Flour',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 10000,
          takeNowBillingMilliunits: 0,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-1',
          saleId: 'sale-1',
          method: 'LOAN',
          amountMinorUnits: 10000,
          createdAt: DateTime.now(),
        ),
      ],
    ));
    await db.insert('credit_repayments', {
      'id': 'repay-1',
      'customer_id': 'c-1',
      'cash_minor_units': 9500,
      'bank_minor_units': 0,
      'note': 'repayment',
      'shift_id': 'shift-1',
      'created_by': 'owner-1',
      'created_at': DateTime.now().toIso8601String(),
    });
    // The customer balance no longer blocks a LOAN refund.
    final refund = await pickups.cancelRemainder(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 500},
      refundMethod: 'LOAN',
      userId: 'owner-1',
    );
    expect(refund, 5000);
    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['stock-1'],
    );
    expect(stock.single['on_hand_milliunits'], 1500);
  });

  test('a LOAN cancel above the sale loan headroom is refused',
      () async {
    await saveMixedCollectLaterSale(); // 4000 loan headroom
    await expectLater(
      pickups.cancelRemainder(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 500},
        refundMethod: 'LOAN',
        userId: 'owner-1',
      ),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('CASH or BANK'),
        ),
      ),
    );
    expect(await db.query('sale_pickups', where: "kind = 'CANCEL'"), isEmpty);
    final first = await pickups.cancelRemainder(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 300},
      refundMethod: 'LOAN',
      userId: 'owner-1',
    );
    expect(first, 3000);
    await expectLater(
      pickups.cancelRemainder(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 200},
        refundMethod: 'LOAN',
        userId: 'owner-1',
      ),
      throwsException,
    );
  });

  test('swap nets the drawer (refund out, replacement cash in)', () async {
    await saveCollectLaterSale();
    final shifts = SqfliteShiftRepository(db);
    final before = await shifts.getShiftSummary(Shift(
      id: 'shift-1',
      cashierId: 'owner-1',
      openingCashMinorUnits: 0,
      status: 'OPEN',
      openedAt: DateTime.now(),
    ));
    final replacement = Sale(
      id: 'sale-2',
      receiptNumber: 'CL-2',
      cashierId: 'owner-1',
      deviceId: 'd-1',
      shiftId: 'shift-1',
      customerId: 'c-1',
      customerName: 'Walk-in Customer',
      collectLater: true,
      subtotalMinorUnits: 4500,
      discountMinorUnits: 0,
      totalMinorUnits: 4500,
      amountPaidMinorUnits: 4500,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-2',
          saleId: 'sale-2',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Flour',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '0.45',
          billingQuantityMilliunits: 450,
          lineTotalMinorUnits: 4500,
          takeNowBillingMilliunits: 0,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-2',
          saleId: 'sale-2',
          method: 'CASH',
          amountMinorUnits: 4500,
          createdAt: DateTime.now(),
        ),
      ],
    );
    final result = await pickups.swap(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 300},
      newSale: replacement,
      userId: 'owner-1',
    );
    expect(result.refundMinor, 3000);
    final cancels = await db.query(
      'sale_pickups',
      where: "kind = 'CANCEL' AND sale_id = 'sale-1'",
    );
    expect(cancels.single['refund_minor_units'], 3000);
    expect(cancels.single['refund_method'], 'CASH');
    expect(cancels.single['shift_id'], 'shift-1');
    final after = await shifts.getShiftSummary(Shift(
      id: 'shift-1',
      cashierId: 'owner-1',
      openingCashMinorUnits: 0,
      status: 'OPEN',
      openedAt: DateTime.now(),
    ));
    // The drawer nets out — -30.00 refund + 45.00 replacement cash
    // = +15.00 versus before the swap, measured on expected cash.
    expect(
      (after['expected_cash'] as int) - (before['expected_cash'] as int),
      1500,
    );
  });

  test('swap rolls back completely when the replacement sale fails', () async {
    await saveCollectLaterSale();
    final failing = Sale(
      id: 'sale-2',
      receiptNumber: 'CL-2',
      cashierId: 'owner-1',
      deviceId: 'd-1',
      shiftId: 'shift-1',
      customerId: 'c-1',
      customerName: 'Walk-in Customer',
      collectLater: true,
      subtotalMinorUnits: 5000,
      discountMinorUnits: 0,
      totalMinorUnits: 5000,
      amountPaidMinorUnits: 5000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-2',
          saleId: 'sale-2',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Flour',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '0.5',
          billingQuantityMilliunits: 500,
          lineTotalMinorUnits: 5000,
          takeNowBillingMilliunits: 0,
        ),
      ],
    );
    // Remove the stock so the replacement fails after the cancel step.
    await db.update('store_inventory', {'on_hand_milliunits': 0},
        where: 'id = ?', whereArgs: ['stock-1']);
    await expectLater(
      pickups.swap(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 300},
        newSale: failing,
        userId: 'owner-1',
      ),
      throwsException,
    );
    final cancels = await db.query(
      'sale_pickups',
      where: "kind = 'CANCEL'",
    );
    expect(cancels, isEmpty);
    final newSale = await db.query('sales', where: "id = 'sale-2'");
    expect(newSale, isEmpty);
  });

  test('cashier refunds 1 of 2 by cash; swap stays owner-only; no tick refused',
      () async {
    await db.update('products', {'avg_cost_mm': 500000},
        where: 'id = ?', whereArgs: ['prod-1']);
    await sales.saveSale(Sale(
      id: 'sale-1',
      receiptNumber: 'CL-1',
      cashierId: 'owner-1',
      deviceId: 'd-1',
      shiftId: 'shift-1',
      customerId: 'c-1',
      customerName: 'Walk-in Customer',
      collectLater: true,
      subtotalMinorUnits: 20000,
      discountMinorUnits: 0,
      totalMinorUnits: 20000,
      amountPaidMinorUnits: 20000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-1',
          saleId: 'sale-1',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Flour',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '2',
          billingQuantityMilliunits: 2000,
          lineTotalMinorUnits: 20000,
          unitCostMm: 500000,
          takeNowBillingMilliunits: 0,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-1',
          saleId: 'sale-1',
          method: 'CASH',
          amountMinorUnits: 20000,
          createdAt: DateTime.now(),
        ),
      ],
    ));
    await db.update('shifts', {'status': 'CLOSED'}, where: "id = 'shift-1'");
    await db.insert('shifts', {
      'id': 'shift-cashier',
      'cashier_id': 'cashier-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': DateTime.now().toIso8601String(),
    });
    final shifts = SqfliteShiftRepository(db);
    await addCashIn(100000, 'shift-cashier');
    final cashierShift = Shift(
      id: 'shift-cashier',
      cashierId: 'cashier-1',
      openingCashMinorUnits: 0,
      status: 'OPEN',
      openedAt: DateTime.now(),
    );
    final before = await shifts.getShiftSummary(cashierShift);
    final refund = await pickups.cancelRemainder(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 1000},
      refundMethod: 'CASH',
      userId: 'cashier-1',
    );
    expect(refund, 10000);
    final after = await shifts.getShiftSummary(cashierShift);
    expect(
      (after['expected_cash'] as int) - (before['expected_cash'] as int),
      -10000,
    );
    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['stock-1'],
    );
    expect(stock.single['on_hand_milliunits'], 1000);
    final movement = await db.query(
      'stock_movements',
      // Like the cloud's own row: it belongs to the cancellation.
      where:
          'kind = ? AND operation_id IN '
          "(SELECT id FROM stock_operations WHERE source_kind = 'PICKUP_CANCEL')",
      whereArgs: ['ADJUSTMENT_IN'],
    );
    expect(movement.single['unit_cost_mm'], 500000);
    // Slip shows the rest still waiting.
    expect((await pickups.listWaiting()).single.lines.single.waitingMilliunits,
        1000);

    final replacement = Sale(
      id: 'sale-2',
      receiptNumber: 'CL-2',
      cashierId: 'cashier-1',
      deviceId: 'd-1',
      shiftId: 'shift-cashier',
      customerId: 'c-1',
      customerName: 'Walk-in Customer',
      collectLater: true,
      subtotalMinorUnits: 4000,
      discountMinorUnits: 0,
      totalMinorUnits: 4000,
      amountPaidMinorUnits: 4000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-2',
          saleId: 'sale-2',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Flour',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '0.4',
          billingQuantityMilliunits: 400,
          lineTotalMinorUnits: 4000,
          takeNowBillingMilliunits: 0,
        ),
      ],
    );
    await expectLater(
      pickups.swap(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 400},
        newSale: replacement,
        userId: 'cashier-1',
      ),
      throwsException,
    );

    await db.insert('users', {
      'id': 'cashier-no',
      'username': 'cashierno',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'permissions': '[]',
      'created_at': DateTime.now().toIso8601String(),
    });
    await expectLater(
      pickups.cancelRemainder(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 400},
        refundMethod: 'BANK',
        userId: 'cashier-no',
      ),
      throwsException,
    );
  });

  test('swap refunds, saves the replacement and links both receipts', () async {
    await saveCollectLaterSale();
    final replacement = Sale(
      id: 'sale-2',
      receiptNumber: 'CL-2',
      cashierId: 'owner-1',
      deviceId: 'd-1',
      shiftId: 'shift-1',
      customerId: 'c-1',
      customerName: 'Walk-in Customer',
      collectLater: true,
      subtotalMinorUnits: 4000,
      discountMinorUnits: 0,
      totalMinorUnits: 4000,
      amountPaidMinorUnits: 4000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-2',
          saleId: 'sale-2',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Flour',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '0.4',
          billingQuantityMilliunits: 400,
          lineTotalMinorUnits: 4000,
          takeNowBillingMilliunits: 0,
        ),
      ],
    );

    final result = await pickups.swap(
      saleId: 'sale-1',
      cancelMilliunits: {'item-1': 300},
      newSale: replacement,
      userId: 'owner-1',
    );

    expect(result.refundMinor, 3000);
    expect(result.newSaleId, 'sale-2');
    expect(result.newReceiptNumber, 'CL-2');
    final cancelRows = await db.query(
      'sale_pickups',
      where: "kind = ? AND sale_id = ?",
      whereArgs: ['CANCEL', 'sale-1'],
    );
    expect(cancelRows.single['note'], 'SWAP:CL-2');
    expect(cancelRows.single['refund_minor_units'], 3000);
    expect(cancelRows.single['refund_method'], 'CASH');
    final newSale = await db.query('sales', where: 'id = ?', whereArgs: ['sale-2']);
    expect(newSale.single['collect_later'], 1);
    final audit = await db.query(
      'audit_logs',
      where: "action = ?",
      whereArgs: ['PICKUP_SWAP'],
    );
    expect(audit.single['details'], contains('CL-1 -> CL-2'));
  });

  test('waiting order reports its stock store and warehouse flag', () async {
    // The sale's stock store decides the detail's default
    // action. store-1 is a plain sellable store here, so the order starts
    // non-warehouse; flipping auto_picklist flips the flag.
    await saveCollectLaterSale();

    var waiting = await pickups.listWaiting();
    expect(waiting.single.saleStoreId, 'store-1');
    expect(waiting.single.saleFromWarehouseStore, isFalse);

    await db.update(
      'stores',
      {'auto_picklist': 1},
      where: 'id = ?',
      whereArgs: ['store-1'],
    );

    waiting = await pickups.listWaiting();
    expect(waiting.single.saleFromWarehouseStore, isTrue);
  });
}
