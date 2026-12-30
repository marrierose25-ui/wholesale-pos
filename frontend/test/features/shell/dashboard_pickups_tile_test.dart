import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/app_shell.dart';
import 'package:wholesale_pos_app/core/backend/app_backend.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';
import 'package:wholesale_pos_app/main.dart';

import '../../helpers/sale_fixtures.dart';

class _MemorySession implements SessionStore {
  SessionData? _data;
  @override
  Future<void> clear() async => _data = null;
  @override
  Future<SessionData?> load() async => _data;
  @override
  Future<void> save(SessionData session) async => _data = session;
}

class _FakePickups implements PickupRepository {
  _FakePickups(this.order);
  final WaitingPickupOrder order;

  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) async =>
      [order];
  @override
  Future<List<WaitingPickupOrder>> listDone({String? search, DateTime? from}) async =>
      const [];
  @override
  Future<List<PickupHistoryRow>> listHistory({required String saleId}) async =>
      const [];
  @override
  Future<List<PickupRefund>> listRefunds({
    required DateTime from,
    required DateTime to,
  }) async => const [];
  @override
  Future<List<PickupWarehouseStore>> listWarehouseStores() async => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused pickup method');
}

class _FakePicklists implements PicklistRepository {
  @override
  Future<List<Picklist>> getPicklists({String? status}) async => const [];
  @override
  Future<List<PicklistItem>> getItems(String picklistId) async => const [];
  @override
  Future<List<PicklistCustomer>> getCustomers() async => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused picklist method');
}

class _StubProducts implements ProductRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused product method');
}

class _StubSales implements SaleRepository {
  @override
  Future<List<Sale>> getSales({
    String? userId,
    String? searchQuery,
    DateRange? period,
    String? status,
    int? limit,
  }) async => const [];
  @override
  Future<List<Sale>> getRecentSales({String? userId, int limit = 5}) async =>
      const [];
  @override
  Future<List<VoidRequest>> getPendingVoidRequests({String? userId}) async =>
      const [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused sale method');
}

class _StubShifts implements ShiftRepository {
  final Shift _shift = Shift(
    id: 'shift-1',
    cashierId: 'owner-1',
    openingCashMinorUnits: 0,
    status: 'OPEN',
    openedAt: DateTime(2026, 1, 1),
  );
  @override
  Future<Shift?> getActiveShift({String? userId}) async => _shift;
  @override
  Future<Shift> ensureActiveShift(String cashierId, {String? userId}) async =>
      _shift;
  @override
  Future<Map<String, int>> getRegisterSnapshot(
    DateRange day, {
    String? userId,
  }) async => const {};
  @override
  Future<List<CashMovement>> getCashMovements({
    String? userId,
    String? shiftId,
    DateRange? period,
  }) async => const [];
  @override
  Future<List<CashMovement>> getPendingCashMovementVoids({String? userId}) async =>
      const [];
  @override
  Future<Map<String, int>> getShiftSummary(Shift shift, {String? userId}) async =>
      const {};
  @override
  Future<List<Shift>> getShiftHistory({
    String? userId,
    DateRange? period,
    String? status,
  }) async => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused shift method');
}

class _StubUsers implements UserRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused user method');
}

class _StubReporting implements ReportingRepository {
  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) async => const [];
  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) async => const {
    'revenue': 0,
    'sales_count': 0,
    'cash_revenue': 0,
    'bank_revenue': 0,
    'average_sale': 0,
    'expected_cash': 0,
    'is_shift_open': 0,
    'void_count': 0,
    'pending_void_requests': 0,
  };
  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) async => const [];
  @override
  Future<int> getTodayRevenue({String? userId}) async => 0;
  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) async => const [];
  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) async => const [];
  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async => const ProfitSummary(
    revenueMinor: 0,
    costMinor: null,
    grossProfitMinor: null,
    stockLossMinor: 0,
    netProfitMinor: null,
    marginBasisPoints: null,
    salesCount: 0,
    missingCostLines: 0,
    trackingStartedAt: null,
  );
  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async => const [];
  @override
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  }) async => const [];
  @override
  Future<InventoryValue> inventoryValue({
    String? storeId,
    String? userId,
  }) async => const InventoryValue(
    totalValueMinor: 0,
    itemCount: 0,
    missingCostItems: 0,
  );
  @override
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  }) async => const [];
}

class _FakeBackend extends AppBackend {
  _FakeBackend(this.order);
  final WaitingPickupOrder order;
  final _MemorySession _session = _MemorySession();
  final Map<String, String> _settings = {};
  late final PickupRepository pickupsRepo = _FakePickups(order);

  @override
  ProductRepository get products => _StubProducts();
  @override
  SaleRepository get sales => _StubSales();
  @override
  UserRepository get users => _StubUsers();
  @override
  ShiftRepository get shifts => _StubShifts();
  @override
  ReportingRepository? get reporting => _StubReporting();
  @override
  PicklistRepository? get picklists => _FakePicklists();
  @override
  PickupRepository? get pickups => pickupsRepo;
  @override
  SessionStore get session => _session;
  @override
  String get deviceId => 'web-device';
  @override
  Future<String?> getSetting(String key) async => _settings[key];
  @override
  Future<void> setSetting(String key, String value) async {
    _settings[key] = value;
  }

  @override
  Widget settingsScreen({
    required User currentUser,
    required VoidCallback onLogout,
    required bool isDarkMode,
    required VoidCallback onToggleTheme,
  }) => const SizedBox.shrink();
}

WaitingPickupOrder _order() => WaitingPickupOrder(
  saleId: 'sale-1',
  receiptNumber: 'R-1',
  customerName: 'Abebe Kebede',
  customerId: 'cust-1',
  saleDate: DateTime(2026, 11, 10),
  waitingItemCount: 1,
  lines: const [
    WaitingPickupLine(
      saleItemId: 'item-1',
      productName: 'Sugar 50kg',
      orderedMilliunits: 10000,
      collectedMilliunits: 0,
      cancelledMilliunits: 0,
      waitingMilliunits: 10000,
      revenueMinorUnits: 20000,
    ),
  ],
);

void main() {
  Future<void> frames(WidgetTester tester, [int n = 25]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  testWidgets('native shell: Dashboard ቀሪ እቃ tile opens Warehouse on ቀሪ እቃ '
      'and the owner sees Swap', (tester) async {
    late Database db;
    final owner = User(
      id: 'owner-1',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    await tester.runAsync(() async {
      db = await LocalDatabase.openInMemory();
      final now = DateTime.now();
      final stamp = now.toIso8601String();
      await db.insert('users', {
        'id': 'owner-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'y',
        'role': 'OWNER',
        'created_at': stamp,
      });
      await db.insert('devices', {
        'id': 'device-1',
        'name': 'Till',
        'platform': 'Windows',
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': 'owner-1',
        'opening_cash_minor_units': 0,
        'status': 'OPEN',
        'opened_at': stamp,
      });
      await seedSellableStock(
        db,
        storeId: 'store-1',
        productId: 'prod-1',
        productName: 'Sugar 50kg',
        sellingPriceMinorUnits: 10000,
        onHandMilliunits: 100000,
      );
      await db.insert('pos_customers', {
        'id': 'cust-1',
        'name': 'Abebe Kebede',
        'created_at': stamp,
      });
      await SqfliteSaleRepository(db).saveSale(
        Sale(
          id: 'sale-1',
          receiptNumber: 'R-1',
          cashierId: 'owner-1',
          deviceId: 'device-1',
          shiftId: 'shift-1',
          customerId: 'cust-1',
          customerName: 'Abebe Kebede',
          collectLater: true,
          subtotalMinorUnits: 20000,
          discountMinorUnits: 0,
          totalMinorUnits: 20000,
          amountPaidMinorUnits: 20000,
          changeMinorUnits: 0,
          createdAt: now,
          items: [
            SaleItem(
              id: 'item-1',
              saleId: 'sale-1',
              productId: 'prod-1',
              stockStoreId: 'store-1',
              productNameSnapshot: 'Sugar 50kg',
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
    });
    addTearDown(() async {
      await tester.runAsync(() => db.close());
    });
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: MainLayout(
            db: db,
            productRepository: SqfliteProductRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            userRepository: SqfliteUserRepository(db),
            shiftRepository: SqfliteShiftRepository(db),
            deviceId: 'device-1',
            currentUser: owner,
            onLogout: () {},
            isDarkMode: true,
            onToggleTheme: () {},
          ),
        ),
      );
      await frames(tester, 30);
    });

    expect(find.byKey(const ValueKey('dash_waiting_pickup')), findsOneWidget);
    expect(find.text('ቀሪ እቃ'), findsWidgets);

    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('dash_waiting_pickup')));
      await frames(tester, 30);
    });
    expect(find.byType(PickupsScreen), findsOneWidget);
    expect(find.text('Abebe Kebede'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.text('Abebe Kebede'));
      await frames(tester, 25);
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
    });
    expect(find.text('Swap item…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('web shell: Dashboard ቀሪ እቃ tile opens Warehouse on ቀሪ እቃ '
      'and the owner sees Swap', (tester) async {
    final owner = User(
      id: 'owner-1',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    final backend = _FakeBackend(_order());
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: MainScaffold(
          backend: backend,
          currentUser: owner,
          onLogout: () {},
          isDarkMode: true,
          onToggleTheme: () {},
        ),
      ),
    );
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(find.byKey(const ValueKey('dash_waiting_pickup')), findsOneWidget);
    expect(find.text('ቀሪ እቃ'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('dash_waiting_pickup')));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(PickupsScreen), findsOneWidget);
    expect(find.text('Abebe Kebede'), findsOneWidget);

    await tester.tap(find.text('Abebe Kebede'));
    for (var i = 0; i < 25; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.text('Swap item…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
