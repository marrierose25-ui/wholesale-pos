import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/dashboard/dashboard_screen.dart';

import '../../helpers/sale_fixtures.dart';

class _SpyReporting implements ReportingRepository {
  @override
  Future<List<String>> wrongNumbers({required String userId}) async => [];

  final ReportingRepository inner;
  int profitSummaryCalls = 0;
  int profitByDayCalls = 0;
  int itemProfitCalls = 0;
  int inventoryValueCalls = 0;
  int stockLossesCalls = 0;
  final List<DateRange> statsPeriods = [];

  _SpyReporting(this.inner);

  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) {
    if (period != null) statsPeriods.add(period);
    return inner.getDashboardStats(userId: userId, period: period);
  }

  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) => inner.getRevenueTrend(period, userId: userId);

  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) => inner.getAuditLogs(userId: userId, limit: limit);

  @override
  Future<int> getTodayRevenue({String? userId}) =>
      inner.getTodayRevenue(userId: userId);

  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) => inner.getProductSalesSummary(userId: userId, period: period);

  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) => inner.getCashierPerformance(userId: userId, period: period);

  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) {
    profitSummaryCalls += 1;
    return inner.profitSummary(
      from: from,
      to: to,
      productId: productId,
      userId: userId,
    );
  }

  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) {
    profitByDayCalls += 1;
    return inner.profitByDay(from: from, to: to, userId: userId);
  }

  @override
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  }) {
    itemProfitCalls += 1;
    return inner.itemProfit(
      from: from,
      to: to,
      limit: limit,
      sort: sort,
      userId: userId,
    );
  }

  @override
  Future<InventoryValue> inventoryValue({String? storeId, String? userId}) {
    inventoryValueCalls += 1;
    return inner.inventoryValue(storeId: storeId, userId: userId);
  }

  @override
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  }) {
    stockLossesCalls += 1;
    return inner.stockLosses(from: from, to: to, userId: userId);
  }
}

void main() {
  late Database db;
  late _SpyReporting spy;
  late SqfliteSaleRepository sales;
  late SqfliteCreditRepository credit;
  late SqfliteStockOperationsRepository stockOps;

  final owner = User(
    id: 'u-owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );
  final cashierNoCosts = User(
    id: 'u-cashier',
    username: 'cashier',
    passwordHash: 'x',
    salt: 'y',
    role: 'CASHIER',
    permissions: const ['dashboard', 'reports', 'history', 'pos'],
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('users', {
      'id': 'u-cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'permissions': '["dashboard","reports","history","pos"]',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar 1kg',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    // A known average cost so cost-aware tiles have a real figure.
    await db.update(
      'products',
      {'avg_cost_mm': 5000},
      where: 'id = ?',
      whereArgs: ['prod-1'],
    );
    // Profit tracking started well before the seeded sales.
    await db.update(
      'settings',
      {'value': '2020-01-01T00:00:00.000'},
      where: 'key = ?',
      whereArgs: ['profit_tracking_started_at'],
    );
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': now,
    });

    sales = SqfliteSaleRepository(db);
    final today = DateTime.now();
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-1',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerName: 'Abebe',
        customerId: 'cust-1',
        paymentMethod: 'LOAN',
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
            method: 'LOAN',
            amountMinorUnits: 20000,
            createdAt: today,
          ),
        ],
        items: [
          sellableSaleItem(
            id: 'item-1',
            saleId: 'sale-1',
            productId: 'prod-1',
            productName: 'Sugar 1kg',
            unitPriceMinorUnits: 10000,
            billingQuantityMilliunits: 2000,
            lineTotalMinorUnits: 20000,
          ),
        ],
      ),
    );
    await sales.saveSale(
      Sale(
        id: 'sale-2',
        receiptNumber: 'REC-2',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 30000,
        discountMinorUnits: 0,
        totalMinorUnits: 30000,
        amountPaidMinorUnits: 30000,
        changeMinorUnits: 0,
        createdAt: today,
        items: [
          sellableSaleItem(
            id: 'item-2',
            saleId: 'sale-2',
            productId: 'prod-1',
            productName: 'Sugar 1kg',
            unitPriceMinorUnits: 10000,
            billingQuantityMilliunits: 3000,
            lineTotalMinorUnits: 30000,
          ),
        ],
      ),
    );

    credit = SqfliteCreditRepository(db);
    stockOps = SqfliteStockOperationsRepository(db);
    spy = _SpyReporting(SqfliteReportingRepository(db));
  });

  tearDown(() async {
    AppDesign.setMode(Brightness.dark);
    await db.close();
  });

  Widget dashboard(User user) => MaterialApp(
    theme: AppTheme.light(),
    home: DashboardScreen(
      saleRepository: sales,
      reporting: spy,
      creditRepository: credit,
      stockOperationsRepository: stockOps,
      currentUser: user,
    ),
  );

  Future<void> pumpDashboard(
    WidgetTester tester,
    User user, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(dashboard(user));
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
      // Let the dashboard's async load (stats + cost figures) finish while
      // real async work is still allowed.
      await Future<void>.delayed(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
    });
  }

  // Phone redesign (Dec 2026): on a phone Revenue, the profit and the chart
  // are one big block; a computer keeps the five tiles.
  for (final size in const [Size(390, 844), Size(1280, 900)]) {
    testWidgets('owner sees the full KPI grid, chart and top items '
        '(${size.width.toInt()})', (tester) async {
      final phone = size.width < 600;
      await pumpDashboard(tester, owner, size: size);
      // Wait for the cost-aware load to finish: the Net profit tile appears
      // only after profitSummary/itemProfit/inventoryValue have run.
      await tester.runAsync(() async {
        for (var i = 0; i < 50; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump(const Duration(milliseconds: 100));
          if (spy.profitSummaryCalls > 0) break;
        }
      });
      expect(tester.takeException(), isNull);

      final tileLabels = {
        for (final tile in tester.widgetList<KpiLetterTile>(find.byType(KpiLetterTile)))
          tile.label,
      };
      expect(
        tileLabels,
        {
          if (!phone) ...['Revenue', 'Net profit'],
          'Total asset',
          'Cash collected',
          'Bank collected',
        },
      );
      if (phone) {
        expect(find.text('Revenue'), findsOneWidget);
        expect(find.textContaining(' · profit '), findsOneWidget);
      }
      for (final removed in const [
        'Credit given',
        'Credit collected',
        'Stock loss',
        'Low stock',
      ]) {
        expect(find.text(removed), findsNothing, reason: 'removed $removed');
      }
      expect(find.byType(PeriodButton), findsOneWidget);
      // Revenue = cash collected (the 30,000 cash sale; the loan is credit).
      expect(find.text('300'), findsWidgets);
      expect(spy.profitSummaryCalls, greaterThan(0));
      expect(spy.itemProfitCalls, greaterThan(0));
      expect(spy.inventoryValueCalls, greaterThan(0));
      expect(spy.stockLossesCalls, 0);

      await tester.scrollUntilVisible(
        find.byType(BestDayBars),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.byType(BestDayBars), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Top items'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Top items'), findsOneWidget);
      expect(find.text('Sugar 1kg'), findsWidgets);
    });
  }

  testWidgets('without cost_profit the profit tiles are absent and the '
      'profit methods are never called', (tester) async {
    await pumpDashboard(tester, cashierNoCosts);
    expect(tester.takeException(), isNull);

    final tileLabels = {
      for (final tile in tester.widgetList<KpiLetterTile>(find.byType(KpiLetterTile)))
        tile.label,
    };
    expect(
      tileLabels,
      {'Cash collected', 'Bank collected'},
    );
    expect(find.text('Revenue'), findsOneWidget);
    expect(find.textContaining('profit'), findsNothing);
    await tester.scrollUntilVisible(
      find.byType(BestDayBars),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.byType(BestDayBars), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Top items'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Top items'), findsOneWidget);
    for (final label in const [
      'Margin %',
      'Stock loss',
      'Net profit',
      'Total asset',
      'Low stock',
    ]) {
      expect(find.text(label), findsNothing, reason: 'unexpected $label');
    }
    expect(spy.profitSummaryCalls, 0);
    expect(spy.profitByDayCalls, 0);
    expect(spy.itemProfitCalls, 0);
    expect(spy.inventoryValueCalls, 0);
    expect(spy.stockLossesCalls, 0);
  });

  testWidgets('changing the period reloads with the new range', (tester) async {
    await pumpDashboard(tester, owner);
    final before = spy.statsPeriods.length;
    expect(before, greaterThan(0));

    await tester.tap(find.byType(PeriodButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yesterday'));
    await tester.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });
    expect(spy.statsPeriods.length, greaterThan(before));
    final yesterday = DateRange.yesterday();
    expect(
      spy.statsPeriods.any(
        (p) => p.start == yesterday.start && p.end == yesterday.end,
      ),
      isTrue,
    );
    expect(find.text('Yesterday'), findsWidgets);
  });

  testWidgets('lays out at 360 px and desktop without overflow', (
    tester,
  ) async {
    for (final size in const [Size(360, 800), Size(1280, 800)]) {
      await pumpDashboard(tester, owner, size: size);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
