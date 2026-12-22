import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';

/// Round 5 I1: one scripted day. Every screen's numbers must agree with each
/// other. If a number differs, the code is wrong, not this test.
void main() {
  const owner = 'owner-1';
  const stockStart = 1000000; // 1,000 units of each product
  int br(int birr) => birr * 100;

  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteCreditRepository credit;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteReportingRepository reporting;
  late SqfliteShiftRepository shifts;
  late SqfliteWorkersPayRepository workers;
  late DateRange today;

  Future<void> product(
    String id,
    String unit,
    int price,
    int workersPrice,
  ) async {
    final now = DateTime.now().toIso8601String();
    await db.insert('products', {
      'id': id,
      'name': id,
      'code': id.toUpperCase(),
      'unit': unit,
      'selling_price_minor_units': br(price),
      'bought_price_minor_units': br(price) ~/ 2,
      'workers_price_minor_units': br(workersPrice),
      'avg_cost_mm': br(price) ~/ 2,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-$id',
      'store_id': 'store-1',
      'product_id': id,
      'on_hand_milliunits': stockStart,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
  }

  Future<void> sell(
    String id, {
    required String customerId,
    required String productId,
    required int qty,
    required int price,
    int cash = 0,
    int loan = 0,
  }) async {
    final now = DateTime.now();
    final total = br(qty * price);
    await sales.saveSale(
      Sale(
        id: id,
        receiptNumber: 'REC-$id',
        cashierId: owner,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: customerId,
        paymentMethod: loan == 0
            ? 'CASH'
            : cash == 0
            ? 'LOAN'
            : 'MIXED',
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        amountPaidMinorUnits: cash > 0 && loan > 0 ? br(cash) : total,
        changeMinorUnits: 0,
        createdAt: now,
        items: [
          SaleItem(
            id: 'item-$id',
            saleId: id,
            productId: productId,
            stockStoreId: 'store-1',
            productNameSnapshot: productId,
            unitPriceSnapshotMinorUnits: br(price),
            quantityText: '$qty',
            billingQuantityMilliunits: qty * 1000,
            lineTotalMinorUnits: total,
            takeNowBillingMilliunits: qty * 1000,
          ),
        ],
        payments: [
          if (cash > 0)
            SalePayment(
              id: 'pay-$id-CASH',
              saleId: id,
              method: 'CASH',
              amountMinorUnits: br(cash),
              createdAt: now,
            ),
          if (loan > 0)
            SalePayment(
              id: 'pay-$id-LOAN',
              saleId: id,
              method: 'LOAN',
              amountMinorUnits: br(loan),
              createdAt: now,
            ),
        ],
      ),
    );
  }

  Future<void> faktur(
    String id,
    List<({String product, int qty, int price, int workers})> items,
  ) async {
    // Payments and fakturs are ordered by time: never let two share a stamp.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final now = DateTime.now();
    await bulk.save(
      order: BulkOrder(
        id: id,
        customerId: 'aymen-tahir',
        storeId: 'store-1',
        createdBy: owner,
        createdAt: now,
        updatedAt: now,
        lines: [
          for (final (i, l) in items.indexed)
            BulkOrderLine(
              id: '$id-${l.product}',
              orderId: id,
              lineNo: i + 1,
              productId: l.product,
              productNameSnapshot: l.product,
              unitFactorMilliunits: 1000,
              quantityMilliunits: l.qty * 1000,
              listPriceMinorUnits: br(l.price),
              unitPriceMinorUnits: br(l.price),
              workersPriceMinorUnits: br(l.workers),
              createdAt: now,
              updatedAt: now,
            ),
        ],
      ),
      userId: owner,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<int> soldFromStock(String productId) async {
    final row = (await db.query(
      'store_inventory',
      where: 'product_id = ?',
      whereArgs: [productId],
    )).single;
    return (stockStart - (row['on_hand_milliunits'] as num).toInt()) ~/ 1000;
  }

  /// The Sales history of the day: number of cards and the summary line.
  Future<(int, List<String>)> historySummary() async {
    final source = SaleHistorySource(
      SaleScreensDeps(
        sales: sales,
        credit: credit,
        bulkOrders: bulk,
        currentUser: User(
          id: owner,
          username: 'owner',
          passwordHash: '',
          salt: '',
          role: 'OWNER',
        ),
      ),
    );
    final entries = await source.load(today);
    return (
      entries.length,
      [
        for (final i in source.summarize(entries).items)
          '${i.label} ${i.valueText}'.trim(),
      ],
    );
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    credit = SqfliteCreditRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    reporting = SqfliteReportingRepository(db);
    shifts = SqfliteShiftRepository(db);
    workers = SqfliteWorkersPayRepository(db);
    final now = DateTime.now();
    today = DateRange(
      start: DateTime(now.year, now.month, now.day),
      end: DateTime(now.year, now.month, now.day + 1),
    );
    final stamp = now.toIso8601String();
    await db.insert('users', {
      'id': owner,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': stamp,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': owner,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': stamp,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await product('sugar', 'kuntal', 8500, 30);
    await product('duket', 'kuntal', 15000, 30);
    await product('zeyt', 'carton', 2100, 5);
    for (final c in const {
      'aymen-2': 'aymen 2',
      'aymen-tahir': 'Aymen Tahir',
    }.entries) {
      await db.insert('pos_customers', {
        'id': c.key,
        'name': c.value,
        'created_at': stamp,
        'updated_at': stamp,
      });
    }
    final city = await bulk.saveCity(name: 'Jigjiga', userId: owner);
    await bulk.addBulkCustomer('aymen-tahir', cityId: city.id, userId: owner);

    // The day.
    await sell(
      's1',
      customerId: 'walk-in',
      productId: 'sugar',
      qty: 16,
      price: 7000,
      cash: 112000,
    );
    await sell(
      's2',
      customerId: 'aymen-2',
      productId: 'duket',
      qty: 7,
      price: 10000,
      cash: 50000,
      loan: 20000,
    );
    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'aymen-2',
      cashMinorUnits: br(20000),
      bankMinorUnits: 0,
      shiftId: 'shift-1',
      createdBy: owner,
      createdAt: DateTime.now(),
    );
    await sell(
      's3',
      customerId: 'aymen-tahir',
      productId: 'zeyt',
      qty: 5,
      price: 2000,
      loan: 10000,
    );
    await faktur('f1', [(product: 'sugar', qty: 20, price: 8500, workers: 30)]);
    await bulk.payFaktur(
      customerId: 'aymen-tahir',
      upToOrderId: 'f1',
      cashMinor: br(150000),
      bankMinor: 0,
      full: false,
      userId: owner,
    );
    await faktur('f2', [
      (product: 'sugar', qty: 50, price: 8500, workers: 30),
      (product: 'duket', qty: 20, price: 15000, workers: 30),
      (product: 'zeyt', qty: 100, price: 2100, workers: 5),
    ]);
    await bulk.payFaktur(
      customerId: 'aymen-tahir',
      upToOrderId: 'f2',
      cashMinor: br(300000),
      bankMinor: br(600000),
      full: false,
      userId: owner,
    );
    await bulk.release('f2', userId: owner);
    await bulk.take(
      lineId: 'f2-sugar',
      quantityMilliunits: 50000,
      userId: owner,
    );
    await bulk.leaveForPickup(orderId: 'f2', userId: owner);
    await workers.payWorkers(amountMinor: br(1500), userId: owner);
  });

  tearDown(() async => db.close());

  test('Dashboard and Reports show one combined total', () async {
    final stats = await reporting.getDashboardStats(
      userId: owner,
      period: today,
    );
    expect(stats['revenue'], br(1297000));
    expect(stats['sales_count'], 5);
    expect(stats['cash_revenue'], br(612000));
    expect(stats['bank_revenue'], br(600000));
    expect(await reporting.getTodayRevenue(userId: owner), br(1297000));

    final trend = await reporting.getRevenueTrend(today, userId: owner);
    expect(
      trend.fold<int>(0, (s, r) => s + (r['total'] as num).toInt()),
      br(1297000),
    );
    final profit = await reporting.profitSummary(
      from: today.start,
      to: today.end,
      userId: owner,
    );
    expect(profit.revenueMinor, br(1297000));
    expect(profit.salesCount, 5);
    final days = await reporting.profitByDay(
      from: today.start,
      to: today.end,
      userId: owner,
    );
    expect(days.fold<int>(0, (s, d) => s + d.revenueMinor), br(1297000));
    final items = await reporting.itemProfit(
      from: today.start,
      to: today.end,
      limit: 50,
      sort: ItemProfitSort.values.first,
      userId: owner,
    );
    expect(items.fold<int>(0, (s, i) => s + i.revenueMinor), br(1297000));
  });

  test('Register day adds up', () async {
    final day = await shifts.getRegisterDay(today.start, userId: owner);
    expect(day.cashSales, br(162000));
    expect(day.creditRepaymentsCash, br(20000));
    expect(day.bulkOrderCash, br(450000));
    expect(day.workersPaid, br(1500));
    expect(day.drawerEnd, br(630500));
    expect(day.reconciles, isTrue);
  });

  test('Customers credit holds loans only, Faktur holds faktur debt', () async {
    expect(await credit.customerOutstandingMinorUnits('aymen-2'), 0);
    expect(
      await credit.customerOutstandingMinorUnits('aymen-tahir'),
      br(10000),
    );
    final owing = {
      for (final c in await credit.listCustomerCredits())
        if (c.outstandingMinorUnits != 0)
          c.customer.id: c.outstandingMinorUnits,
    };
    expect(owing, {'aymen-tahir': br(10000)});

    final customer = (await bulk.listBulkCustomers()).single;
    expect(customer.owed, br(58200));
    expect(customer.openOrders, 1);

    final f1 = await bulk.get('f1');
    final f2 = await bulk.get('f2');
    expect(f1.balance, 0);
    expect(f2.balance, br(58200));
    expect(f2.step, BulkOrderStep.finished);
    expect(f2.hasPickupLeft, isTrue);
    expect(BulkOrderMath.previousBalance(f2, [f1, f2]), br(20600));
    final statement = BulkOrderMath.statement(f2, [f1, f2]);
    expect(statement.grand, br(958200));
    expect(statement.paid, br(900000));
    expect(statement.remaining, br(58200));

    final report = await bulk.report(from: today.start, to: today.end);
    expect(report.orderCount, 2);
    expect(report.itemsTotalMinorUnits, br(1105000));
    expect(report.unpaidBalanceMinorUnits, br(58200));
  });

  test('Sales history total = paid + owed', () async {
    final (count, summary) = await historySummary();
    expect(count, 5);
    expect(summary, [
      '5 sales',
      'Total 1,300,200.00',
      'Cash 612,000.00',
      'Bank 600,000.00',
      'Credit 88,200.00',
    ]);
  });

  test('Stock leaves once and the workers are square', () async {
    expect(await soldFromStock('sugar'), 16 + 20 + 50);
    expect(await soldFromStock('duket'), 7 + 20);
    expect(await soldFromStock('zeyt'), 5 + 100);
    expect(await workers.balance(), 0);
  });

  test('Everything still agrees after a void and a refunded cancel', () async {
    await sales.voidSale('s1', owner, 'wrong item');
    await bulk.cancelLines(orderId: 'f1', refundMethod: 'CASH', userId: owner);

    final stats = await reporting.getDashboardStats(
      userId: owner,
      period: today,
    );
    expect(stats['revenue'], br(1015000));
    expect(stats['sales_count'], 3);
    expect(stats['cash_revenue'], br(329400));
    expect(stats['bank_revenue'], br(600000));
    final profit = await reporting.profitSummary(
      from: today.start,
      to: today.end,
      userId: owner,
    );
    expect(profit.revenueMinor, br(1015000));
    expect(profit.salesCount, 3);

    final day = await shifts.getRegisterDay(today.start, userId: owner);
    expect(day.drawerEnd, br(347900));
    expect(day.reconciles, isTrue);

    final f1 = await bulk.get('f1');
    final f2 = await bulk.get('f2');
    final statement = BulkOrderMath.statement(f2, [f1, f2]);
    expect(statement.grand, br(937600));
    expect(statement.paid, br(879400));
    expect(statement.remaining, br(58200));
    expect((await bulk.listBulkCustomers()).single.owed, br(58200));

    final (count, summary) = await historySummary();
    expect(count, 4); // the voided sale stays visible, struck through
    expect(summary, [
      '3 sales',
      'Total 1,017,600.00',
      'Cash 329,400.00',
      'Bank 600,000.00',
      'Credit 88,200.00',
    ]);
    expect(await soldFromStock('sugar'), 50);
  });
}
