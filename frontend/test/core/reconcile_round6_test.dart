import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_store.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';

/// Round 6 I1 (replaces the Round 5 day): one scripted day. Every screen's numbers must agree with each
/// other. If a number differs, the code is wrong, not this test.
void main() {
  const owner = 'owner-1';
  const cashier = 'cashier-1';
  const stockStart = 1000000; // 1,000 units of each product
  int br(int birr) => birr * 100;

  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteCreditRepository credit;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteReportingRepository reporting;
  late SqfliteShiftRepository shifts;
  late SqfliteWorkersPayRepository workers;
  late SqflitePickupRepository pickups;
  late DateRange today;
  late String shiftId;

  Future<void> product(
    String id,
    String unit,
    int price,
    int workersPrice, {
    int? discount,
  }) async {
    final now = DateTime.now().toIso8601String();
    await db.insert('products', {
      'id': id,
      'name': id,
      'code': id.toUpperCase(),
      'unit': unit,
      'selling_price_minor_units': br(price),
      'bought_price_minor_units': br(price) ~/ 2,
      'workers_price_minor_units': br(workersPrice),
      if (discount != null) 'discount_price_minor_units': br(discount),
      // Half the selling price, in thousandths of a minor unit.
      'avg_cost_mm': br(price) * 500,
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
    int? takeNow,
    String? reason,
  }) async {
    final now = DateTime.now();
    final total = br(qty * price);
    await sales.saveSale(
      Sale(
        id: id,
        receiptNumber: 'REC-$id',
        cashierId: owner,
        deviceId: 'device-1',
        shiftId: shiftId,
        customerId: customerId,
        collectLater: takeNow != null,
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
            takeNowBillingMilliunits: (takeNow ?? qty) * 1000,
            notes: reason,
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
    String id, {
    int front = 0,
    bool discountOn = false,
    required List<({String product, int qty, int price, int workers})> items,
  }) async {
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
        frontBalance: br(front),
        discountOn: discountOn,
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
    pickups = SqflitePickupRepository(db);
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
    await db.insert('users', {
      'id': cashier,
      'username': 'sara',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'permissions': '["pos","bulk_orders","bulk_orders_take","pickups"]',
      'is_active': 1,
      'created_at': stamp,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await shifts.openShift(owner, 0);
    shiftId = (await shifts.ensureActiveShift(owner)).id;
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await product('sugar', 'kuntal', 8500, 30, discount: 8000);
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
    await sell(
      's3',
      customerId: 'giveaway',
      productId: 'zeyt',
      qty: 3,
      price: 0,
      reason: 'home',
    );
    await sell(
      's4',
      customerId: 'aymen-2',
      productId: 'zeyt',
      qty: 10,
      price: 2000,
      loan: 20000,
      takeNow: 6,
    );
    await pickups.cancelRemainder(
      saleId: 's4',
      cancelMilliunits: {'item-s4': 2000},
      refundMethod: 'LOAN',
      userId: cashier,
    );
    await faktur(
      'f1',
      items: [(product: 'sugar', qty: 20, price: 8500, workers: 30)],
    );
    await bulk.payFaktur(
      orderId: 'f1',
      cashMinor: br(150000),
      bankMinor: 0,
      full: false,
      userId: owner,
    );
    await bulk.setRestMoved('f1', true, userId: owner);
    await faktur(
      'f2',
      front: 20600,
      discountOn: true,
      items: [
        (product: 'sugar', qty: 50, price: 8000, workers: 30),
        (product: 'duket', qty: 20, price: 15000, workers: 30),
        (product: 'zeyt', qty: 100, price: 2100, workers: 5),
      ],
    );
    await bulk.payFaktur(
      orderId: 'f2',
      cashMinor: br(300000),
      bankMinor: br(600000),
      full: false,
      userId: owner,
    );
    expect((await bulk.get('f2')).totals.grandTotal, br(933200));
    expect((await bulk.get('f2')).balance, br(33200));
    await bulk.release('f2', userId: cashier);
    await bulk.take(
      lineId: 'f2-sugar',
      quantityMilliunits: 50000,
      userId: cashier,
    );
    await bulk.take(
      lineId: 'f2-duket',
      quantityMilliunits: 20000,
      userId: cashier,
    );
    await bulk.leaveForPickup(orderId: 'f2', userId: cashier);
    await bulk.cancelLines(
      orderId: 'f2',
      quantitiesMilliunits: {'f2-zeyt': 4000},
      refundMethod: 'REST',
      userId: cashier,
    );
    expect((await bulk.get('f2')).totals.grandTotal, br(924780));
    expect((await bulk.get('f2')).balance, br(24780));
    await bulk.payFaktur(
      orderId: 'f2',
      cashMinor: br(24780),
      bankMinor: 0,
      full: true,
      userId: owner,
    );
    await bulk.archive('f2', userId: owner);
    await workers.payWorkers(amountMinor: br(1500), userId: owner);
  });

  tearDown(() async => db.close());

  Future<void> everyNumber() async {
    // Dashboard and Reports.
    final stats = await reporting.getDashboardStats(
      userId: owner,
      period: today,
    );
    expect(stats['revenue'], br(1269600));
    expect(stats['sales_count'], 6);
    expect(stats['cash_revenue'], br(636780));
    expect(stats['bank_revenue'], br(600000));
    expect(await reporting.getTodayRevenue(userId: owner), br(1269600));
    final trend = await reporting.getRevenueTrend(today, userId: owner);
    expect(
      trend.fold<int>(0, (s, r) => s + (r['total'] as num).toInt()),
      br(1269600),
    );
    final profit = await reporting.profitSummary(
      from: today.start,
      to: today.end,
      userId: owner,
    );
    expect(profit.revenueMinor, br(1269600));
    expect(profit.salesCount, 6);
    expect(profit.costMinor, br(677200));
    expect(profit.giveawayCostMinor, br(3150));
    expect(profit.netProfitMinor, br(589250));
    final days = await reporting.profitByDay(
      from: today.start,
      to: today.end,
      userId: owner,
    );
    expect(days.fold<int>(0, (s, d) => s + d.revenueMinor), br(1269600));
    final items = await reporting.itemProfit(
      from: today.start,
      to: today.end,
      limit: 50,
      sort: ItemProfitSort.values.first,
      userId: owner,
    );
    expect(items.fold<int>(0, (s, i) => s + i.revenueMinor), br(1269600));

    // Register.
    final day = await shifts.getRegisterDay(today.start, userId: owner);
    expect(day.cashSales, br(162000));
    expect(day.bulkOrderCash, br(474780));
    expect(day.workersPaid, br(1500));
    expect(day.drawerEnd, br(635280));
    expect(day.reconciles, isTrue);

    // Sales history.
    final (count, summary) = await historySummary();
    expect(count, 6);
    expect(summary, [
      '6 sales',
      'Total 1,272,780',
      'Cash 636,780',
      'Bank 600,000',
      'Loan 36,000',
    ]);

    // Fakturs.
    final f1 = await bulk.get('f1');
    final f2 = await bulk.get('f2');
    expect(f1.balance, 0);
    expect(f1.restMovedAt, isNotNull);
    expect(f1.archivedAt, isNull);
    expect(f2.balance, 0);
    expect(f2.archivedAt, isNotNull);
    expect((await bulk.listBulkCustomers()).single.openOrders, 1);
    final report = await bulk.report(from: today.start, to: today.end);
    expect(report.orderCount, 2);
    expect(report.itemsTotalMinorUnits, br(1071600));
    expect(report.unpaidBalanceMinorUnits, 0);

    // ቀሪ እቃ, stock, average cost and the workers.
    final waiting = (await pickups.listWaiting()).single;
    expect(waiting.saleId, 's4');
    expect(waiting.lines.single.waitingMilliunits, 2000);
    expect(f2.hasPickupLeft, isTrue);
    expect(
      f2.takes
          .where((t) => t.kind == 'LATER')
          .fold<int>(0, (s, t) => s + t.quantityMilliunits),
      100000,
    );
    expect(
      f2.lines.singleWhere((l) => l.productId == 'zeyt').cancelledMilliunits,
      4000,
    );
    expect(await soldFromStock('sugar'), 86);
    expect(await soldFromStock('duket'), 27);
    expect(await soldFromStock('zeyt'), 107);
    final sugar = (await db.query('products', where: "id = 'sugar'")).single;
    expect(sugar['avg_cost_mm'], br(4250) * 1000);
    expect(await workers.balance(), br(600));
  }

  test('Every screen shows the same day', everyNumber);

  test('Buying 10 sugar and voiding it changes no number', () async {
    final purchases = SqfliteDirectPurchaseRepository(db);
    final bought = await purchases.createPurchase(
      storeId: 'store-1',
      paymentMethod: 'CASH',
      userId: owner,
      lines: [
        DirectPurchaseLineInput(
          productId: 'sugar',
          quantityMilliunits: 10000,
          unitCostMinorUnits: br(5000),
        ),
      ],
    );
    expect(await workers.balance(), br(900));
    expect(await soldFromStock('sugar'), 76);
    await purchases.voidPurchase(
      bought.id,
      reason: 'entered twice',
      userId: owner,
    );
    await everyNumber();
  });

  // I3: UPDATE_ROUND6_DAY=1 rewrites the day's outbox that round6_test.sql
  // replays on an empty server. The register is closed before the push.
  if (Platform.environment['UPDATE_ROUND6_DAY'] == '1') {
    test('write the sync fixture', () async {
      await shifts.closeShift(
        await shifts.ensureActiveShift(owner),
        br(635280),
        userId: owner,
      );
      final entries = await SqfliteSyncOutboxRepository(db).pending();
      await File('../backend/supabase/tests/round6_day.json').writeAsString(
        const JsonEncoder.withIndent(' ').convert([
          for (final e in entries)
            {
              'type': e.entityType,
              'id': e.entityId,
              'actor': ActorGrantStore.actorIdOf(e) ?? owner,
              'payload': e.payload,
            },
        ]),
      );
    });
  }
}
