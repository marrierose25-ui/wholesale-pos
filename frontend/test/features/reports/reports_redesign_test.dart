import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/reports/reports_screen.dart';

import '../../helpers/sale_fixtures.dart';

class _SpyReporting extends SqfliteReportingRepository {
  _SpyReporting(super.db);
  int profitSummaryCalls = 0;
  int profitByDayCalls = 0;
  int itemProfitCalls = 0;
  int inventoryValueCalls = 0;
  int stockLossesCalls = 0;

  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) {
    profitSummaryCalls += 1;
    return super.profitSummary(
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
    return super.profitByDay(from: from, to: to, userId: userId);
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
    return super.itemProfit(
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
    return super.inventoryValue(storeId: storeId, userId: userId);
  }

  @override
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  }) {
    stockLossesCalls += 1;
    return super.stockLosses(from: from, to: to, userId: userId);
  }
}

class _SpySales extends SqfliteSaleRepository {
  _SpySales(super.db);
  int getSalesCalls = 0;

  @override
  Future<List<Sale>> getSales({
    String? userId,
    String? searchQuery,
    DateRange? period,
    String? status,
    int? limit,
  }) {
    getSalesCalls += 1;
    return super.getSales(
      userId: userId,
      searchQuery: searchQuery,
      period: period,
      status: status,
      limit: limit,
    );
  }
}

class _SpyCredit extends SqfliteCreditRepository {
  _SpyCredit(super.db);
  int listRepaymentsCalls = 0;

  @override
  Future<List<CreditRepayment>> listRepayments({String? customerId}) {
    listRepaymentsCalls += 1;
    return super.listRepayments(customerId: customerId);
  }
}

Finder tabFinder(String label) => find.descendant(
  of: find.byType(AppPillBar),
  matching: find.text(label),
);

void main() {
  late Database db;
  late _SpyReporting reporting;
  late _SpySales sales;
  late _SpyCredit credit;
  late SqfliteDirectPurchaseRepository directPurchases;
  late SqflitePurchaseReceiptRepository receipts;
  late SqfliteInventoryRepository inventory;
  late SqfliteStockOperationsRepository stockOps;
  late SqfliteProductRepository products;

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
    permissions: const [
      'dashboard',
      'reports',
      'history',
      'pos',
      'inventory',
      'purchased',
    ],
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': nowIso,
    });
    await db.insert('users', {
      'id': 'u-cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'permissions':
          '["dashboard","reports","history","pos","inventory","purchased"]',
      'created_at': nowIso,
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
      'name': 'Abebe Kebede',
      'phone': '+251 911 111 111',
      'created_at': nowIso,
    });

    sales = _SpySales(db);
    await sales.saveSale(
      Sale(
        id: 'sale-cash',
        receiptNumber: 'REC-1',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 20000,
        discountMinorUnits: 0,
        totalMinorUnits: 20000,
        amountPaidMinorUnits: 20000,
        changeMinorUnits: 0,
        createdAt: now,
        items: [
          sellableSaleItem(
            id: 'item-1',
            saleId: 'sale-cash',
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
        id: 'sale-loan',
        receiptNumber: 'REC-2',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerName: 'Abebe Kebede',
        customerId: 'cust-1',
        paymentMethod: 'LOAN',
        subtotalMinorUnits: 10000,
        discountMinorUnits: 0,
        totalMinorUnits: 10000,
        amountPaidMinorUnits: 10000,
        changeMinorUnits: 0,
        createdAt: now,
        payments: [
          SalePayment(
            id: 'pay-1',
            saleId: 'sale-loan',
            method: 'LOAN',
            amountMinorUnits: 10000,
            createdAt: now,
          ),
        ],
        items: [
          sellableSaleItem(
            id: 'item-2',
            saleId: 'sale-loan',
            productId: 'prod-1',
            productName: 'Sugar 1kg',
            unitPriceMinorUnits: 10000,
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 10000,
          ),
        ],
      ),
    );

    credit = _SpyCredit(db);
    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'cust-1',
      cashMinorUnits: 5000,
      bankMinorUnits: 0,
      shiftId: 'shift-1',
      createdBy: 'u-owner',
      createdAt: now,
    );

    directPurchases = SqfliteDirectPurchaseRepository(db);
    await directPurchases.createPurchase(
      storeId: 'store-1',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 5000,
          unitCostMinorUnits: 4000,
        ),
      ],
      userId: 'u-owner',
    );

    stockOps = SqfliteStockOperationsRepository(db);
    await stockOps.postAdjustment(
      storeId: 'store-1',
      productId: 'prod-1',
      deltaMilliunits: -1000,
      reason: 'Damaged',
      userId: 'u-owner',
    );

    receipts = SqflitePurchaseReceiptRepository(db);
    inventory = SqfliteInventoryRepository(db);
    products = SqfliteProductRepository(db);
    reporting = _SpyReporting(db);
  });

  tearDown(() async {
    AppDesign.setMode(Brightness.dark);
    await db.close();
  });

  Widget screen(User user) => MaterialApp(
    theme: AppTheme.light(),
    home: ReportsScreen(
      saleRepository: sales,
      reporting: reporting,
      directPurchases: directPurchases,
      purchaseReceipts: receipts,
      inventory: inventory,
      stockOperations: stockOps,
      credit: credit,
      products: products,
      currentUser: user,
    ),
  );

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });
  }

  Future<void> pumpReports(
    WidgetTester tester,
    User user, {
    Size size = const Size(1280, 1600),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(screen(user));
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });
  }

  testWidgets('every tab renders its KPIs and lists lazily from the repository', (
    tester,
  ) async {
    await pumpReports(tester, owner);
    expect(find.byType(AppPillBar), findsOneWidget);
    for (final tab in const [
      'Sales',
      'Purchases',
      'Inventory',
      'Profit & loss',
      'Credit',
    ]) {
      expect(tabFinder(tab), findsOneWidget, reason: 'missing tab $tab');
    }

    // Sales is the first tab and loads on open; profitSummary runs for the
    // owner Profit KPI card (current + previous period), but profitByDay does
    // not load until the Profit & loss tab is opened.
    expect(
      find.descendant(
        of: find.byType(KpiLetterTile),
        matching: find.text('Revenue'),
      ),
      findsOneWidget,
    );
    expect(find.text('Sales count'), findsOneWidget);
    expect(find.text('Top customer'), findsOneWidget);
    expect(find.text('By product'), findsOneWidget);
    expect(find.text('By cashier'), findsOneWidget);
    // 200.00 cash + 100.00 loan = 300.00 total.
    expect(find.text('300.00 Br'), findsWidgets);
    expect(reporting.profitSummaryCalls, 2);
    expect(reporting.profitByDayCalls, 0);

    // Purchases loads on first open.
    await tester.tap(tabFinder('Purchases'));
    await settle(tester);
    expect(find.text('Total purchased'), findsOneWidget);
    expect(find.text('Average purchase'), findsOneWidget);
    expect(find.text('By product'), findsOneWidget);

    // Inventory loads on first open (with cost_profit figures).
    await tester.tap(tabFinder('Inventory'));
    await settle(tester);
    expect(find.text('Stock value'), findsOneWidget);
    expect(find.text('Items low'), findsOneWidget);
    expect(find.text('Slow movers'), findsWidgets);
    expect(find.text('By product'), findsOneWidget);

    // Profit & loss loads on first open (profitSummary was already called
    // twice for the Sales tab's Profit KPI card; switching adds 2 more).
    await tester.tap(tabFinder('Profit & loss'));
    await settle(tester);
    expect(find.text('Revenue'), findsWidgets);
    expect(find.text('COGS'), findsOneWidget);
    expect(find.text('Stock loss'), findsOneWidget);
    expect(find.text('Net profit'), findsWidgets);
    expect(find.text('By day'), findsOneWidget);
    expect(find.text('By item'), findsOneWidget);
    expect(find.text('Stock losses'), findsOneWidget);
    expect(reporting.profitSummaryCalls, 4);
    expect(reporting.profitByDayCalls, 1);
    expect(reporting.itemProfitCalls, 1);
    expect(reporting.stockLossesCalls, 1);

    // Switching back does not reload (kept until the period changes).
    final salesCallsBeforeReturn = sales.getSalesCalls;
    await tester.tap(tabFinder('Sales'));
    await settle(tester);
    expect(sales.getSalesCalls, salesCallsBeforeReturn);
    await tester.tap(tabFinder('Profit & loss'));
    await settle(tester);
    expect(reporting.profitSummaryCalls, 4);

    // Credit loads on first open.
    await tester.tap(tabFinder('Credit'));
    await settle(tester);
    expect(find.text('Owed now'), findsOneWidget);
    expect(find.text('1 customer owing'), findsOneWidget);
    expect(find.text('By customer'), findsOneWidget);
    // 100.00 loan - 50.00 repaid = 50.00 owed.
    expect(find.text('50.00 Br'), findsWidgets);
  });

  testWidgets('Profit & Loss is hidden without cost_profit and profit '
      'methods are never called', (tester) async {
    await pumpReports(tester, cashierNoCosts);
    expect(find.text('Profit & loss'), findsNothing);
    for (final tab in const ['Sales', 'Purchases', 'Inventory', 'Credit']) {
      expect(tabFinder(tab), findsOneWidget, reason: 'missing tab $tab');
      await tester.ensureVisible(tabFinder(tab));
      await tester.pumpAndSettle();
      await tester.tap(tabFinder(tab));
      await settle(tester);
      expect(tester.takeException(), isNull);
    }
    expect(find.text('Stock value'), findsNothing);
    expect(find.text('Highest value item'), findsNothing);
    expect(reporting.profitSummaryCalls, 0);
    expect(reporting.profitByDayCalls, 0);
    expect(reporting.itemProfitCalls, 0);
    expect(reporting.inventoryValueCalls, 0);
    expect(reporting.stockLossesCalls, 0);
  });

  testWidgets('a period change reloads only the visible tab', (tester) async {
    await pumpReports(tester, owner);
    // Sales fetches current and previous period for the comparison delta.
    expect(sales.getSalesCalls, 2);

    // Open Credit once so it has cached data (Credit also loads current +
    // previous period sales to compute loaned totals).
    await tester.tap(tabFinder('Credit'));
    await settle(tester);
    expect(credit.listRepaymentsCalls, 1);
    final salesAfterCredit = sales.getSalesCalls;
    expect(salesAfterCredit, 4);

    // Back to Sales: cached, no reload.
    await tester.tap(tabFinder('Sales'));
    await settle(tester);
    expect(sales.getSalesCalls, salesAfterCredit);

    // Change the period while Sales is visible: Sales reloads, Credit does not.
    await tester.tap(find.byType(PeriodButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Yesterday'));
    await settle(tester);
    expect(sales.getSalesCalls, greaterThan(salesAfterCredit));
    expect(credit.listRepaymentsCalls, 1);

    // Credit reloads when next opened because the period changed.
    await tester.tap(tabFinder('Credit'));
    await settle(tester);
    expect(credit.listRepaymentsCalls, 2);
  });

  testWidgets('lays out at 360 px without overflow on every tab', (
    tester,
  ) async {
    await pumpReports(tester, owner, size: const Size(360, 800));
    expect(tester.takeException(), isNull);
    for (final tab in const ['Purchases', 'Inventory', 'Profit & loss', 'Credit']) {
      await tester.ensureVisible(tabFinder(tab));
      await tester.pumpAndSettle();
      await tester.tap(tabFinder(tab));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'overflow on $tab');
    }
  });
}
