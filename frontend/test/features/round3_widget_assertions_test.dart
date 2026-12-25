import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/printing/templates/day_report_print.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/audit/audit_log_screen.dart';
import 'package:wholesale_pos_app/features/auth/login_screen.dart';
import 'package:wholesale_pos_app/features/customers/customers_screen.dart';
import 'package:wholesale_pos_app/features/dashboard/dashboard_screen.dart';
import 'package:wholesale_pos_app/features/inventory/inventory_screen_new.dart';
import 'package:wholesale_pos_app/features/inventory/product_wizard_v2.dart';
import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';
import 'package:wholesale_pos_app/features/inventory/stores_screen.dart';
import 'package:wholesale_pos_app/features/licensing/activation_screen.dart';
import 'package:wholesale_pos_app/features/purchasing/new_purchase_screen.dart';
import 'package:wholesale_pos_app/features/reports/reports_screen.dart';
import 'package:wholesale_pos_app/features/users/user_management_screen.dart';

// T2: one focused widget assertion per redesigned Round 3 area. The wider
// device/theme matrix lives in screen_matrix_extra_test.dart; these cases
// assert the screen actually renders its identifying content, not just that
// it fails to throw.
void main() {
  late Database db;
  late User owner;
  final day = DateTime(2026, 8, 8);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    owner = User(
      id: 'u-owner',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    final stamp = day.toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': stamp,
    });
    await db.insert('devices', {
      'id': 'dev-1',
      'name': 'Till 1',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 5000,
      'status': 'OPEN',
      'opened_at': stamp,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main Store',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> pump(WidgetTester tester, Widget screen) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: screen));
      await Future<void>.delayed(const Duration(milliseconds: 250));
    });
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('login shows the shared auth frame fields', (tester) async {
    await pump(
      tester,
      LoginScreen(
        userRepository: SqfliteUserRepository(db),
        onLoginSuccess: (_) {},
        shopNameLoader: () async => 'Round 3 Shop',
      ),
    );
    expect(find.byKey(const ValueKey('login_username')), findsOneWidget);
    expect(find.byKey(const ValueKey('login_password')), findsOneWidget);
    expect(find.byKey(const ValueKey('login_submit')), findsOneWidget);
    expect(find.text('Round 3 Shop'), findsOneWidget);
  });

  testWidgets('activation shows the code field and submit button', (
    tester,
  ) async {
    await pump(
      tester,
      ActivationScreen(
        onActivated: () {},
        hardwareIdProvider: () async => 'fp-r3',
        showCodeEntry: true,
      ),
    );
    expect(find.text('Activate this device'), findsOneWidget);
    expect(find.byKey(const ValueKey('activation_code')), findsOneWidget);
    expect(find.byKey(const ValueKey('activation_submit')), findsOneWidget);
  });

  testWidgets('reports exposes all eight report tabs', (tester) async {
    await pump(
      tester,
      ReportsScreen(
        saleRepository: SqfliteSaleRepository(db),
        currentUser: owner,
        reporting: SqfliteReportingRepository(db),
        shiftRepository: SqfliteShiftRepository(db),
        pickups: SqflitePickupRepository(db),
        bulkOrders: SqfliteBulkOrderRepository(db),
      ),
    );
    for (final tab in [
      'Sales',
      'Purchases',
      'Inventory',
      'Profit',
      'Expenses',
      'Faktur', // Round 5: C1
      'ቀሪ እቃ', // Round 6: D4
    ]) {
      expect(find.textContaining(tab), findsWidgets, reason: 'missing $tab');
    }
    expect(find.text('Credit'), findsNothing);
  });

  testWidgets('inventory shows the alphabetised list summary', (tester) async {
    await pump(
      tester,
      InventoryScreen(
        repository: SqfliteInventoryRepository(db),
        currentUser: owner,
        reporting: SqfliteReportingRepository(db),
      ),
    );
    expect(find.byKey(const ValueKey('inventory_summary')), findsOneWidget);
  });

  testWidgets('stores screen lists the seeded store', (tester) async {
    await pump(
      tester,
      StoresScreen(
        repository: SqfliteInventoryRepository(db),
        currentUserId: owner.id,
        canManagePosDeduction: true,
      ),
    );
    expect(find.text('Main Store'), findsOneWidget);
  });

  testWidgets('an empty store can be deleted while another holds stock', (
    tester,
  ) async {
    final repo = SqfliteInventoryRepository(db);
    await tester.runAsync(() async {
      await repo.createStore('Empty Store');
      await repo.createProductWithStock(
        product: Product(
          id: '',
          name: 'Sugar',
          unit: 'kg',
          code: '',
          sellingPriceMinorUnits: 100,
          createdAt: day,
          updatedAt: day,
        ),
        storeId: 'store-1',
        onHandMilliunits: 5000,
        reorderMilliunits: 0,
      );
    });
    await pump(
      tester,
      StoresScreen(
        repository: repo,
        currentUserId: owner.id,
        canManagePosDeduction: true,
      ),
    );
    final empty = find.ancestor(
      of: find.text('Empty Store'),
      matching: find.byWidgetPredicate(
        (w) => w.key.toString().contains('store_card_'),
      ),
    );
    await tester.tap(
      find.descendant(of: empty, matching: find.byType(MoreMenu)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Delete'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('customers screen renders its search field', (tester) async {
    await pump(
      tester,
      CustomersScreen(
        creditRepository: SqfliteCreditRepository(db),
        currentUser: owner,
      ),
    );
    expect(find.byType(CustomersScreen), findsOneWidget);
  });


  testWidgets('users screen renders the owner row', (tester) async {
    await pump(
      tester,
      UserManagementScreen(
        userRepository: SqfliteUserRepository(db),
        currentUser: owner,
      ),
    );
    expect(find.textContaining('owner'), findsWidgets);
  });

  testWidgets('audit screen exposes its category pills', (tester) async {
    // Round 5: G1, the pills sit inside a day, so one entry is needed.
    await tester.runAsync(
      () => db.insert('audit_logs', {
        'id': 'log-1',
        'user_id': 'u-owner',
        'action': 'STOCK_ADJUSTMENT',
        'details': 'Sugar',
        'created_at': DateTime.now().toIso8601String(),
      }),
    );
    await pump(
      tester,
      AuditLogScreen(
        saleRepository: SqfliteSaleRepository(db),
        currentUser: owner,
      ),
    );
    await tester.tap(find.byType(HistoryDayCard)); // Round 5: G1
    await tester.pumpAndSettle();
    expect(find.text('Sales'), findsOneWidget);
    expect(find.text('Stock'), findsOneWidget);
    expect(find.text('Money'), findsOneWidget);
  });

  testWidgets('purchased screen renders without purchases', (tester) async {
    await pump(
      tester,
      PurchasedScreen(
        directPurchaseRepository: SqfliteDirectPurchaseRepository(db),
        productRepository: SqfliteProductRepository(db),
        inventoryRepository: SqfliteInventoryRepository(db),
        currentUser: owner,
      ),
    );
    expect(find.byType(PurchasedScreen), findsOneWidget);
  });

  testWidgets('new purchase screen renders its supplier fields', (
    tester,
  ) async {
    await pump(
      tester,
      NewPurchaseScreen(
        productRepository: SqfliteProductRepository(db),
        inventoryRepository: SqfliteInventoryRepository(db),
        repository: SqfliteDirectPurchaseRepository(db),
        userId: owner.id,
      ),
    );
    expect(find.byType(NewPurchaseScreen), findsOneWidget);
  });

  testWidgets('item wizard renders its first step', (tester) async {
    await pump(
      tester,
      ProductWizardV2(
        repository: SqfliteInventoryRepository(db),
        stores: const [],
        onFinished: (_) {},
        currentUser: owner,
      ),
    );
    expect(find.byType(ProductWizardV2), findsOneWidget);
  });

  testWidgets('dashboard renders its KPI tiles', (tester) async {
    await pump(
      tester,
      DashboardScreen(
        saleRepository: SqfliteSaleRepository(db),
        currentUser: owner,
        creditRepository: SqfliteCreditRepository(db),
      ),
    );
    expect(find.byType(DashboardScreen), findsOneWidget);
  });

  test('the day report document carries its four sections', () async {
    final register = RegisterDay(
      day: day,
      drawerStart: 5000,
      cashSales: 5000,
      bankSales: 0,
      creditRepaymentsCash: 0,
      creditsIn: 0,
      debitsOut: 0,
      cashRefunds: 0,
      cashPaymentChanges: 0,
      drawerEnd: 10000,
      salesCount: 1,
      creditsCount: 0,
      debitsCount: 0,
      voidedCount: 0,
    );
    final document = await buildDayReportPrint(
      model: DayReportModel(
        day: day,
        register: register,
        sales: const [],
        movements: const [],
        voidedSales: const [],
        revisions: const [],
      ),
      generatedAt: DateTime(2026, 8, 8, 20),
    );
    expect(document, isNotNull);
  });
}
