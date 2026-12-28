import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/printing/monthly_report_loader.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/dashboard/dashboard_screen.dart';
import 'package:wholesale_pos_app/features/dashboard/sales_by_day_screen.dart';
import 'package:wholesale_pos_app/features/reports/reports_screen.dart';

import '../../helpers/sale_fixtures.dart';

Finder tabFinder(String label) => find.descendant(
  of: find.byType(AppPillBar),
  matching: find.text(label),
);

void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqflitePickupRepository pickups;
  late SqfliteReportingRepository reporting;
  late User owner;
  final today = DateTime.now();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final nowIso = today.toIso8601String();
    owner = User(
      id: 'u-owner',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': nowIso,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    // A worker opened the drawer; the owner's refund still comes out of it.
    await db.insert('users', {
      'id': 'u-worker',
      'username': 'worker',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'created_at': nowIso,
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-worker',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': nowIso,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar 1kg',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    await db.update(
      'products',
      {'avg_cost_mm': 5000000},
      where: 'id = ?',
      whereArgs: ['prod-1'],
    );
    await db.update(
      'settings',
      {'value': '2020-01-01T00:00:00.000'},
      where: 'key = ?',
      whereArgs: ['profit_tracking_started_at'],
    );
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': nowIso,
    });
    sales = SqfliteSaleRepository(db);
    pickups = SqflitePickupRepository(db);
    reporting = SqfliteReportingRepository(db);
  });

  tearDown(() async => db.close());

  Future<void> seedSale(String method) async {
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-1',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerName: 'Abebe',
        customerId: method == 'LOAN' ? 'cust-1' : null,
        paymentMethod: method,
        collectLater: true,
        subtotalMinorUnits: 20000,
        discountMinorUnits: 0,
        totalMinorUnits: 20000,
        amountPaidMinorUnits: 20000,
        changeMinorUnits: 0,
        createdAt: today,
        payments: [
          SalePayment(
            id: 'pay-1',
            saleId: 'sale-1',
            method: method,
            amountMinorUnits: 20000,
            createdAt: today,
          ),
        ],
        items: [
          SaleItem(
            id: 'item-1',
            saleId: 'sale-1',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar 1kg',
            unitPriceSnapshotMinorUnits: 10000,
            quantityText: '2',
            billingQuantityMilliunits: 2000,
            lineDiscountMinorUnits: 0,
            lineTotalMinorUnits: 20000,
            takeNowBillingMilliunits: 0,
          ),
        ],
      ),
    );
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 40; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await tester.pump(const Duration(milliseconds: 80));
      }
    });
  }

  Future<void> expectEverywhere({
    required WidgetTester tester,
    required String method,
    required int cashExpected,
  }) async {
    await tester.runAsync(() async {
      await seedSale(method);
      final refund = await pickups.cancelRemainder(
        saleId: 'sale-1',
        cancelMilliunits: {'item-1': 400},
        refundMethod: method,
        userId: 'u-owner',
      );
      expect(refund, 4000);

      final day = DateRange(
        start: DateTime(today.year, today.month, today.day),
        end: DateTime(today.year, today.month, today.day + 1),
      );
      final stats = await reporting.getDashboardStats(
        userId: owner.id,
        period: day,
      );
      expect(stats['revenue'], 16000);
      expect(stats['cash_revenue'], cashExpected);
      expect(stats['bank_revenue'], 0);

      final trend = await reporting.getRevenueTrend(day, userId: owner.id);
      expect(
        trend.fold<int>(0, (s, r) => s + ((r['total'] as num?)?.toInt() ?? 0)),
        16000,
      );
      final products = await reporting.getProductSalesSummary(
        userId: owner.id,
        period: day,
      );
      expect(
        (products.single['total_revenue'] as num?)?.toInt(),
        16000,
      );
      final profit = await reporting.profitSummary(
        from: day.start,
        to: day.end,
        userId: owner.id,
      );
      expect(profit.revenueMinor, 16000);

      final monthly = await loadMonthlyReport(
        month: today,
        currentUser: owner,
        reporting: reporting,
        saleRepository: sales,
      );
      expect(monthly.summary.revenueMinor, 16000);
      expect(monthly.summary.cashMinor, cashExpected);
      expect(monthly.summary.creditMinor, method == 'LOAN' ? 16000 : 0);
    });

    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: DashboardScreen(
          saleRepository: sales,
          reporting: reporting,
          currentUser: owner,
        ),
      ),
    );
    await settle(tester);
    expect(find.text('160'), findsWidgets);

    await tester.pumpWidget(
      MaterialApp(
        home: ReportsScreen(
          saleRepository: sales,
          reporting: reporting,
          currentUser: owner,
        ),
      ),
    );
    await settle(tester);
    expect(find.text('160'), findsWidgets);
    await tester.tap(tabFinder('Profit & loss'));
    await settle(tester);
    expect(find.text('160'), findsWidgets);

    await tester.pumpWidget(
      MaterialApp(
        home: SalesByDayScreen(saleRepository: sales, currentUser: owner),
      ),
    );
    await settle(tester);
    expect(find.textContaining('160'), findsWidgets);
    expect(
      find.textContaining(method == 'LOAN' ? 'Loan 160' : 'Cash 160'),
      findsWidgets,
    );
  }

  testWidgets('20,000 loan sale refunded 4,000 off the loan shows 16,000',
      (tester) async {
    await expectEverywhere(
      tester: tester,
      method: 'LOAN',
      cashExpected: 0,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('20,000 cash sale refunded 4,000 by cash shows 16,000',
      (tester) async {
    await expectEverywhere(
      tester: tester,
      method: 'CASH',
      cashExpected: 16000,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a faktur counts in Reports > Sales as on the Dashboard', (
    tester,
  ) async {
    final bulk = SqfliteBulkOrderRepository(db);
    await tester.runAsync(() async {
      await seedSale('CASH');
      final now = DateTime.now();
      final city = await bulk.saveCity(name: 'Jigjiga', userId: owner.id);
      await bulk.addBulkCustomer('cust-1', cityId: city.id, userId: owner.id);
      await bulk.save(
        userId: owner.id,
        order: BulkOrder(
          id: 'faktur-1',
          customerId: 'cust-1',
          storeId: 'store-1',
          createdBy: owner.id,
          createdAt: now,
          updatedAt: now,
          lines: [
            BulkOrderLine(
              id: 'line-1',
              orderId: 'faktur-1',
              lineNo: 1,
              productId: 'prod-1',
              productNameSnapshot: 'Sugar 1kg',
              unitFactorMilliunits: 1000,
              quantityMilliunits: 5000,
              listPriceMinorUnits: 10000,
              unitPriceMinorUnits: 10000,
              workersPriceMinorUnits: 100,
              createdAt: now,
              updatedAt: now,
            ),
          ],
        ),
      );
      final day = DateRange(
        start: DateTime(now.year, now.month, now.day),
        end: DateTime(now.year, now.month, now.day + 1),
      );
      final stats = await reporting.getDashboardStats(
        userId: owner.id,
        period: day,
      );
      expect(stats['revenue'], 70000);
      expect(stats['sales_count'], 2);
    });

    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: ReportsScreen(
          saleRepository: sales,
          reporting: reporting,
          bulkOrders: bulk,
          currentUser: owner,
        ),
      ),
    );
    await settle(tester);
    expect(find.text('700'), findsWidgets);
    // The average of the two, and the profit (now both without "Br").
    expect(find.text('350'), findsNWidgets(2));
    // How customers paid: the sale in cash, the faktur as its own part.
    expect(find.text('Cash 200'), findsOneWidget);
    expect(find.text('Loan 0'), findsOneWidget);
    expect(find.text('Faktur 500'), findsOneWidget);

    // What a faktur still owes is on the faktur itself, never in Reports.
    await tester.ensureVisible(find.text('Faktur'));
    await tester.pump();
    await tester.tap(find.text('Faktur'));
    await settle(tester);
    expect(find.text('Items total'), findsOneWidget);
    expect(find.text('Unpaid balance'), findsNothing);
    expect(find.text('Balance'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
