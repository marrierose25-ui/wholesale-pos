import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/sale_fixtures.dart';

/// The edges of the money and stock guards: exactly nothing left, one more than
/// there is, two of something where one was tested before. Each was a change on
/// purpose in the code that no test noticed (Dec 2026).
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteBulkOrderRepository bulk;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      onHandMilliunits: 10000,
    );
  });
  tearDown(() => db.close());

  Future<int> onHand() async =>
      (await db.query(
            'store_inventory',
            where: "product_id = 'prod-1'",
          )).single['on_hand_milliunits']
          as int;

  Sale sale(
    String id,
    int quantity, {
    String method = 'CASH',
    int? paid,
    int change = 0,
    int waiting = 0,
    List<SalePayment> payments = const [],
    SaleItem? also,
  }) {
    final goods = quantity * 10000;
    final total = goods + (also?.lineTotalMinorUnits ?? 0);
    return Sale(
      id: id,
      receiptNumber: 'R-$id',
      cashierId: 'owner',
      deviceId: 'device-1',
      shiftId: 'shift-1',
      customerId: 'cust-1',
      paymentMethod: method,
      collectLater: waiting > 0,
      subtotalMinorUnits: total,
      discountMinorUnits: 0,
      totalMinorUnits: total,
      amountPaidMinorUnits: paid ?? total,
      changeMinorUnits: change,
      createdAt: DateTime.now(),
      payments: payments,
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Test Product',
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '$quantity',
          billingQuantityMilliunits: quantity * 1000,
          lineTotalMinorUnits: goods,
          takeNowBillingMilliunits: (quantity - waiting) * 1000,
        ),
        ?also,
      ],
    );
  }

  Future<void> refused(Future<Object?> Function() act, String words) =>
      expectLater(act, throwsA(predicate((e) => '$e'.contains(words), words)));

  test('money that does not fit the total is refused', () async {
    const wrong = 'Sale totals do not match';
    await refused(() => sales.saveSale(sale('a', 1, paid: 9000)), wrong);
    await refused(() => sales.saveSale(sale('b', 1, paid: 12000)), wrong);
    for (final method in const ['BANK', 'LOAN']) {
      await refused(
        () => sales.saveSale(sale('c', 1, method: method, paid: 9000)),
        wrong,
      );
      await refused(
        () => sales.saveSale(
          sale('d', 1, method: method, paid: 11000, change: 1000),
        ),
        wrong,
      );
    }
    await refused(
      () => sales.saveSale(
        sale(
          'e',
          1,
          payments: [
            for (final (method, amount) in const [('CASH', 10000), ('BANK', 0)])
              SalePayment(
                id: 'pay-$method',
                saleId: 'e',
                method: method,
                amountMinorUnits: amount,
                createdAt: DateTime.now(),
              ),
          ],
        ),
      ),
      'invalid payment',
    );
    expect(await db.query('sales'), isEmpty);
    expect(await onHand(), 10000);
    await sales.saveSale(sale('ok', 1, paid: 12000, change: 2000));
    expect(await onHand(), 9000);
  });

  test('two cancels on one loan both lower the debt', () async {
    await sales.saveSale(sale('s', 5, method: 'LOAN', waiting: 4));
    final pickups = SqflitePickupRepository(db);
    Future<int> debt() =>
        db.transaction(
          (txn) =>
              SqfliteSaleRepository.customerOutstandingMinorUnits(txn, 'cust-1'),
        );
    expect(await debt(), 50000);
    for (final left in const [40000, 20000]) {
      await pickups.cancelRemainder(
        saleId: 's',
        cancelMilliunits: {'item-s': left == 40000 ? 1000 : 2000},
        refundMethod: 'LOAN',
        userId: 'owner',
      );
      expect(await debt(), left);
    }
    // One of five was taken and three were cancelled: two are sold.
    final report = SqfliteReportingRepository(db);
    final sold = (await report.getProductSalesSummary()).single;
    expect(sold['total_qty_milliunits'], 2000);
    expect(sold['total_revenue'], 20000);
    final profit = (await report.itemProfit(
      from: DateRange.today().start,
      to: DateRange.today().end,
      limit: 9,
      sort: ItemProfitSort.values.first,
      userId: 'owner',
    )).single;
    expect(profit.qtyMilliunits, 2000);
    expect(profit.revenueMinor, 20000);
  });

  test('a deleted or cancelled faktur line is not sold', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('bulk_orders', {
      'id': 'f',
      'customer_id': 'cust-1',
      'store_id': 'store-1',
      'created_by': 'owner',
      'checked_at': now,
      'created_at': now,
      'updated_at': now,
    });
    for (final (no, cancelled, deleted) in const [
      (1, 0, false),
      (2, 0, true),
      (3, 3000, false),
    ]) {
      await db.insert('bulk_order_lines', {
        'id': 'line-$no',
        'order_id': 'f',
        'line_no': no,
        'product_id': 'prod-1',
        'product_name_snapshot': 'Test Product',
        'unit_factor_milliunits': 1000,
        'quantity_milliunits': 3000,
        'cancelled_milliunits': cancelled,
        'list_price_minor_units': 10000,
        'unit_price_minor_units': 10000,
        'workers_price_minor_units': 0,
        'deleted_at': deleted ? now : null,
        'created_at': now,
        'updated_at': now,
      });
    }
    final report = SqfliteReportingRepository(db);
    final sold = (await report.getProductSalesSummary()).single;
    expect(sold['total_qty_milliunits'], 3000);
    expect(sold['line_count'], 1);
    final profit = (await report.itemProfit(
      from: DateRange.today().start,
      to: DateRange.today().end,
      limit: 9,
      sort: ItemProfitSort.values.first,
      userId: 'owner',
    )).single;
    expect(profit.qtyMilliunits, 3000);
    expect(profit.revenueMinor, 30000);
  });

  test("workers' pay is not counted as an expense of the day", () async {
    final shifts = SqfliteShiftRepository(db);
    final now = DateTime.now().toIso8601String();
    for (final (id, purpose) in const [('a', null), ('b', 'WORKERS_PAY')]) {
      await db.insert('cash_movements', {
        'id': id,
        'shift_id': 'shift-1',
        'user_id': 'owner',
        'type': 'WITHDRAWAL',
        'purpose': purpose,
        'amount_minor_units': 700,
        'reason': 'x',
        'created_at': now,
      });
    }
    final day = await shifts.getRegisterDay(DateTime.now());
    expect((day.debitsOut, day.debitsCount, day.workersPaid), (700, 1, 700));
  });

  test('the drawer counts two of everything, and only today', () async {
    final now = DateTime.now();
    final before = now.subtract(const Duration(days: 1)).toIso8601String();
    await sales.saveSale(sale('a', 1));
    await sales.saveSale(sale('b', 2));
    await sales.saveSale(sale('old', 1));
    await db.update('sales', {'created_at': before}, where: "id = 'old'");
    for (final (id, amount, at) in [
      ('x', 300, now.toIso8601String()),
      ('y', 500, now.toIso8601String()),
      ('z', 1000, before),
    ]) {
      await db.insert('credit_repayments', {
        'id': id,
        'customer_id': 'cust-1',
        'shift_id': 'shift-1',
        'cash_minor_units': amount,
        'bank_minor_units': amount * 2,
        'created_by': 'owner',
        'created_at': at,
      });
      for (final type in const ['DEPOSIT', 'EXPENSE']) {
        await db.insert('cash_movements', {
          'id': '$type-$id',
          'shift_id': 'shift-1',
          'user_id': 'owner',
          'type': type,
          'amount_minor_units': type == 'DEPOSIT' ? amount * 10 : amount,
          'reason': 'x',
          'created_at': at,
        });
      }
    }
    await db.insert('cash_movements', {
      'id': 'voided',
      'shift_id': 'shift-1',
      'user_id': 'owner',
      'type': 'DEPOSIT',
      'amount_minor_units': 77000,
      'reason': 'x',
      'void_status': 'APPROVED',
      'created_at': now.toIso8601String(),
    });
    final snapshot = await SqfliteShiftRepository(
      db,
    ).getRegisterSnapshot(DateRange.today());
    expect(snapshot, containsPair('today_cash_sales', 30000 + 800));
    expect(snapshot, containsPair('today_bank_sales', 1600));
    expect(snapshot, containsPair('today_deposits', 8000));
    expect(snapshot, containsPair('today_withdrawals', 800));
    expect(
      snapshot,
      containsPair('balance', 40000 + 1800 + 18000 - 1800),
    );
  });

  test('nothing is not an amount', () async {
    final salesman = SqfliteSalesmanRepository(db);
    Future<String> item(int quantity) => salesman.saveItem(
      name: 'Sosi',
      unit: 'Karton',
      boughtPriceMinorUnits: 100,
      sellingPriceMinorUnits: 200,
      quantityMilliunits: quantity,
      userId: 'owner',
    );
    await refused(() => item(0), 'Write the quantity');
    final id = await item(3000);
    await refused(
      () => salesman.saveSale(
        itemId: id,
        customerName: 'Abebe',
        quantityMilliunits: 0,
        unitPriceMinorUnits: 200,
        userId: 'owner',
      ),
      'Write the quantity',
    );
    await refused(
      () => SqfliteWorkersPayRepository(
        db,
      ).payWorkers(amountMinor: 0, userId: 'owner'),
      'must be positive',
    );
    await refused(
      () => SqfliteStockOperationsRepository(db).transfer(
        fromStoreId: 'store-1',
        toStoreId: 'store-2',
        productId: 'prod-1',
        quantityMilliunits: 0,
        userId: 'owner',
      ),
      'must be positive',
    );
  });

  test('a count sets the stock to what was counted', () async {
    final inventory = SqfliteInventoryRepository(db);
    for (final counted in const [7000, 7000, 12000, 0]) {
      await inventory.reorderTo(
        storeId: 'store-1',
        productId: 'prod-1',
        newOnHandMilliunits: counted,
        reason: 'counted',
        userId: 'owner',
      );
      expect(await onHand(), counted);
    }
    final moves = await db.query('stock_movements', orderBy: 'rowid');
    expect(
      [for (final m in moves) (m['kind'], m['quantity_milliunits'])],
      [
        ('ADJUSTMENT_OUT', 3000),
        ('ADJUSTMENT_IN', 5000),
        ('ADJUSTMENT_OUT', 12000),
      ],
    );
  });

  test('voided sales: both are counted, and nothing waits any more', () async {
    await sales.saveSale(sale('a', 1));
    await sales.saveSale(sale('b', 2, waiting: 2));
    for (final id in const ['a', 'b']) {
      await sales.voidSale(id, 'owner', 'x', refund: RefundWay.cash);
    }
    final shift = (await SqfliteShiftRepository(db).getActiveShift())!;
    final summary = await SqfliteShiftRepository(db).getShiftSummary(shift);
    expect(summary['voids'], 30000);
    expect(await onHand(), 10000);
    await refused(
      () => SqflitePickupRepository(db).cancelRemainder(
        saleId: 'b',
        cancelMilliunits: {'item-b': 1000},
        refundMethod: 'CASH',
        userId: 'owner',
      ),
      'Waiting sale not found',
    );
  });

  test('only goods of a store with automatic lists go on one', () async {
    await seedSellableStock(
      db,
      storeId: 'store-2',
      storeName: 'Other',
      productId: 'prod-2',
      productName: 'Other',
    );
    await db.update('stores', {'auto_picklist': 1}, where: "id = 'store-2'");
    await sales.saveSale(
      sale(
        's',
        1,
        also: sellableSaleItem(
          id: 'item-2',
          saleId: 's',
          productId: 'prod-2',
          stockStoreId: 'store-2',
          productName: 'Other',
        ),
      ),
    );
    expect(
      [for (final i in await db.query('picklist_items')) i['product_name']],
      ['Other'],
    );
  });

  test('a warehouse list follows what was taken', () async {
    final lists = SqflitePicklistRepository(db);
    final now = DateTime.now();
    PicklistItem line(String id, int taken) => PicklistItem(
      id: id,
      picklistId: 'l',
      productName: id,
      requestedQty: 3,
      takenQty: taken,
      updatedAt: now,
    );
    await lists.createPicklist(
      Picklist(
        id: 'l',
        customerName: 'Abebe',
        status: Picklist.statusPending,
        createdBy: 'owner',
        createdAt: now,
        updatedAt: now,
      ),
      [line('a', 0), line('b', 0)],
    );
    for (final (a, b, status) in const [
      (0, 1, Picklist.statusPartial),
      (0, 0, Picklist.statusPending),
      (3, 0, Picklist.statusPartial),
      (3, 3, Picklist.statusCompleted),
    ]) {
      await lists.updateItemQuantities('l', [line('a', a), line('b', b)]);
      expect((await db.query('picklists')).single['status'], status);
    }
  });

  test('an edited sale keeps the cost it was sold with', () async {
    await db.update('products', {'avg_cost_mm': 7000});
    await seedSellableStock(
      db,
      storeId: 'store-2',
      storeName: 'Other',
      productId: 'prod-2',
      productName: 'Other',
    );
    await db.update('store_inventory', {'store_id': 'store-1'});
    await sales.saveSale(sale('s', 1));
    await db.update('products', {'avg_cost_mm': 9000});
    await sales.editSale(
      SaleEdit(
        saleId: 's',
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: [
          for (final id in const ['prod-1', 'prod-2'])
            SaleEditLine(
              productId: id,
              unitIndex: 0,
              quantityMilliunits: 1000,
              unitPriceMinorUnits: 10000,
            ),
        ],
        newPayments: const SalePaymentSplit(cash: 20000, bank: 0, loan: 0),
      ),
      userId: 'owner',
    );
    final cost = {
      for (final r in await db.query('sale_items'))
        r['product_id']: r['unit_cost_mm'],
    };
    expect(cost, {'prod-1': 7000, 'prod-2': 9000});
  });

  test('a purchase edit may leave exactly nothing, not less', () async {
    await db.update('store_inventory', {'on_hand_milliunits': 0});
    final purchases = SqfliteDirectPurchaseRepository(db);
    DirectPurchaseLineInput line(int quantity, [int cost = 5000]) =>
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: quantity * 1000,
          unitCostMinorUnits: cost,
        );
    final bought = await purchases.createPurchase(
      storeId: 'store-1',
      paymentMethod: 'BANK',
      lines: [line(10, 0)],
      userId: 'owner',
    );
    await sales.saveSale(sale('s', 4));
    await expectLater(
      purchases.editPurchase(
        purchaseId: bought.id,
        lines: [line(3)],
        expectedEditCount: 0,
        userId: 'owner',
      ),
      throwsA(anything),
    );
    expect(await onHand(), 6000);
    await purchases.editPurchase(
      purchaseId: bought.id,
      lines: [line(4)],
      expectedEditCount: 0,
      userId: 'owner',
    );
    expect(await onHand(), 0);
  });

  test('a faktur gives and takes back no more than there is', () async {
    final city = await bulk.saveCity(name: 'Jigjiga', userId: 'owner');
    await bulk.addBulkCustomer('cust-1', cityId: city.id, userId: 'owner');
    final now = DateTime.now();
    Future<void> faktur(String id) => bulk.save(
      order: BulkOrder(
        id: id,
        customerId: 'cust-1',
        storeId: 'store-1',
        createdBy: 'owner',
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'line-$id',
            orderId: id,
            lineNo: 1,
            productId: 'prod-1',
            productNameSnapshot: 'Test Product',
            unitFactorMilliunits: 1000,
            quantityMilliunits: 5000,
            listPriceMinorUnits: 10000,
            unitPriceMinorUnits: 10000,
            workersPriceMinorUnits: 30,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: 'owner',
    );
    Future<void> take(int quantity) => bulk.take(
      lineId: 'line-f',
      quantityMilliunits: quantity,
      userId: 'owner',
    );
    Future<void> back(int quantity) => bulk.untake(
      lineId: 'line-f',
      quantityMilliunits: quantity,
      userId: 'owner',
    );
    await db.update('store_inventory', {'on_hand_milliunits': 11000});
    await faktur('f');
    await faktur('g');
    final empty = BulkOrder(
      id: 'e',
      customerId: 'cust-1',
      storeId: 'store-1',
      createdBy: 'owner',
      createdAt: now,
      updatedAt: now,
    );
    expect(BulkOrderMath.paymentStatus(BulkOrderMath.totals(empty)), 'UNPAID');
    await refused(() => take(1000), 'Release the order');
    await bulk.release('f', userId: 'owner');
    await bulk.release('g', userId: 'owner');
    for (final wrong in const [0, -1000, 5001]) {
      await refused(() => take(wrong), 'exceeds what is left');
    }
    await take(3000);
    await refused(() => take(2001), 'exceeds what is left');
    for (final wrong in const [0, -1000, 3001]) {
      await refused(() => back(wrong), 'exceeds what was taken');
    }
    await back(3000);
    await take(5000);
    await sales.saveSale(sale('s', 1));

    // The day has both, a search finds only its customer, and the workers' pay
    // says which goods it is for.
    final day = (await SqfliteReportingRepository(
      db,
    ).getRevenueTrend(DateRange.today())).single;
    final checked = await db.query('bulk_orders', where: 'checked_at NOT NULL');
    expect(day['count'], 1 + checked.length);
    expect(await bulk.list(search: 'abeb'), hasLength(2));
    expect(await bulk.list(search: 'nobody'), isEmpty);
    final earned = await SqfliteWorkersPayRepository(db).entries();
    expect(earned.first.item, 'Test Product');

    // What the customer left for later may be fetched though the faktur is not
    // released any more.
    await bulk.take(
      lineId: 'line-g',
      quantityMilliunits: 1000,
      userId: 'owner',
    );
    await bulk.untake(
      lineId: 'line-g',
      quantityMilliunits: 1000,
      userId: 'owner',
    );
    await bulk.leaveForPickup(orderId: 'g', userId: 'owner');
    await bulk.unrelease('g', userId: 'owner');
    await bulk.take(
      lineId: 'line-g',
      quantityMilliunits: 1000,
      userId: 'owner',
    );
    final g = await bulk.get('g');
    expect(BulkOrderMath.leftForPickup(g.lines.single, g.takes), 4000);
    expect(g.checkedAt, isNotNull);
    expect(g.releasedAt, isNull);
    await bulk.untake(
      lineId: 'line-g',
      quantityMilliunits: 1000,
      userId: 'owner',
    );

    // A faktur whose rest moved, or that is cancelled, takes no money.
    Future<void> pay(String id) => bulk.payFaktur(
      orderId: id,
      cashMinor: 1000,
      bankMinor: 0,
      full: false,
      userId: 'owner',
    );
    await pay('f');
    await bulk.setRestMoved('f', true, userId: 'owner');
    await refused(() => pay('f'), 'cannot be paid');
    await bulk.cancelLines(orderId: 'g', userId: 'owner');
    await refused(() => pay('g'), 'cannot be paid');
  });
}
