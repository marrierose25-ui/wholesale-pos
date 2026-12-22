import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/features/register/register_history_screen.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';
import 'package:wholesale_pos_app/features/reports/reports_screen.dart';
import 'package:wholesale_pos_app/features/sales/sale_details.dart';

import '../../helpers/sale_fixtures.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

const _longName = 'Super Sugar 1kg (bulk carton pack, imported, premium)';

void main() {
  late Database db;
  late User owner;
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
  late Sale cashSale;
  late WaitingPickupOrder pickupOrder;
  late BulkOrder bulkOrder;

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });
  }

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
      productName: _longName,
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
    owner = User(
      id: 'u-owner',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );

    final sales = SqfliteSaleRepository(db);
    cashSale = Sale(
      id: 'sale-cash',
      receiptNumber: 'REC-1',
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
          saleId: 'sale-cash',
          method: 'LOAN',
          amountMinorUnits: 10000,
          createdAt: now,
        ),
      ],
      items: [
        sellableSaleItem(
          id: 'item-1',
          saleId: 'sale-cash',
          productId: 'prod-1',
          productName: _longName,
          unitPriceMinorUnits: 10000,
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 10000,
        ),
      ],
    );
    await sales.saveSale(cashSale);

    final collectLater = Sale(
      id: 'sale-cl',
      receiptNumber: 'REC-2',
      cashierId: 'u-owner',
      deviceId: 'device-1',
      shiftId: 'shift-1',
      customerName: 'Abebe Kebede',
      customerId: 'cust-1',
      paymentMethod: 'LOAN',
      collectLater: true,
      subtotalMinorUnits: 50000,
      discountMinorUnits: 0,
      totalMinorUnits: 50000,
      amountPaidMinorUnits: 50000,
      changeMinorUnits: 0,
      createdAt: now,
      items: [
        SaleItem(
          id: 'item-cl',
          saleId: 'sale-cl',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: _longName,
          unitPriceSnapshotMinorUnits: 10000,
          quantityText: '5',
          billingQuantityMilliunits: 5000,
          lineTotalMinorUnits: 50000,
          takeNowBillingMilliunits: 0,
        ),
      ],
    );
    await sales.saveSale(collectLater);
    pickupOrder = (await SqflitePickupRepository(db).listWaiting()).single;

    final credit = SqfliteCreditRepository(db);
    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'cust-1',
      cashMinorUnits: 5000,
      bankMinorUnits: 0,
      shiftId: 'shift-1',
      createdBy: 'u-owner',
      createdAt: now,
    );
    await SqfliteDirectPurchaseRepository(db).createPurchase(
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
    await SqfliteStockOperationsRepository(db).postAdjustment(
      storeId: 'store-1',
      productId: 'prod-1',
      deltaMilliunits: -1000,
      reason: 'Damaged',
      userId: 'u-owner',
    );

    final bulk = SqfliteBulkOrderRepository(db);
    // Round 4: I1 - bulk orders need a customer on the bulk-order list.
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'cust-1',
      'added_by': 'u-owner',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await bulk.save(
      order: BulkOrder(
        id: 'bo-1',
        customerId: 'cust-1',
        storeId: 'store-1',
        createdBy: 'u-owner',
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'bol-1',
            orderId: 'bo-1',
            lineNo: 1,
            productId: 'prod-1',
            productNameSnapshot: _longName,
            quantityMilliunits: 5000,
            listPriceMinorUnits: 123456789,
            unitPriceMinorUnits: 110000000,
            workersPriceMinorUnits: 5000000,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: 'u-owner',
    );
    await bulk.markPaidStep('bo-1', userId: 'u-owner');
    await bulk.release('bo-1', userId: 'u-owner');
    bulkOrder = await bulk.get('bo-1');
  });

  tearDown(() async {
    await db.close();
  });

  Widget app(Widget home) => MaterialApp(theme: AppTheme.light(), home: home);

  testWidgets('PrintActions appears on the bulk order detail', (tester) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      app(
        BulkOrderEditorScreen(
          repository: SqfliteBulkOrderRepository(db),
          currentUser: owner,
          creditRepository: SqfliteCreditRepository(db),
          posInventory: SqfliteInventoryRepository(db),
          order: bulkOrder,
        ),
      ),
    );
    await settle(tester);
    expect(find.byType(MoreMenu), findsWidgets, reason: 'Round 3 moves print actions into the ⋮ menu');
  });

  testWidgets('PrintActions appears on sale details', (tester) async {
    await tester.pumpWidget(
      app(
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSaleDetails(
                context: context,
                sale: cashSale,
                repository: SqfliteSaleRepository(db),
                currentUser: owner,
                creditRepository: SqfliteCreditRepository(db),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(MoreMenu), findsWidgets, reason: 'Round 3 moves print actions into the ⋮ menu');
  });

  testWidgets('PrintActions appears on Pickups detail', (tester) async {
    await tester.pumpWidget(
      app(
        PickupDetailScreen(
          order: pickupOrder,
          repository: SqflitePickupRepository(db),
          currentUser: owner,
          swapLauncher: (
            _, {
            required order,
            required cancelMilliunits,
            required refundMinor,
          }) async {},
        ),
      ),
    );
    await settle(tester);
    expect(find.byType(MoreMenu), findsWidgets, reason: 'Round 3 moves print actions into the ⋮ menu');
  });

  testWidgets('PrintActions appears on a HistoryTable screen', (tester) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      app(
        RegisterHistoryScreen(
          shiftRepository: SqfliteShiftRepository(db),
          saleRepository: SqfliteSaleRepository(db),
          creditRepository: SqfliteCreditRepository(db),
          currentUser: owner,
          onPrintDayReport: (_, _) {},
        ),
      ),
    );
    await settle(tester);
    expect(find.byType(MoreMenu), findsWidgets, reason: 'Round 3 moves print actions into the ⋮ menu');
  });

  testWidgets(
    'Reports tab print model has no profit columns without canSeeCosts',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final reporting = SqfliteReportingRepository(db);
      Widget reports(User user) => app(
        ReportsScreen(
          saleRepository: SqfliteSaleRepository(db),
          reporting: reporting,
          directPurchases: SqfliteDirectPurchaseRepository(db),
          purchaseReceipts: SqflitePurchaseReceiptRepository(db),
          inventory: SqfliteInventoryRepository(db),
          stockOperations: SqfliteStockOperationsRepository(db),
          credit: SqfliteCreditRepository(db),
          products: SqfliteProductRepository(db),
          bulkOrders: SqfliteBulkOrderRepository(db),
          shiftRepository: SqfliteShiftRepository(db),
          currentUser: user,
        ),
      );

      await tester.pumpWidget(reports(owner));
      await settle(tester);
      expect(find.byTooltip('Monthly report'), findsOneWidget);
      expect(find.byType(MoreMenu), findsWidgets, reason: 'Round 3 moves print actions into the ⋮ menu');
      final ownerState = tester.state<ReportsScreenState>(
        find.byType(ReportsScreen),
      );
      final ownerModel = ownerState.buildCurrentTabPrintModel()!;
      expect(ownerModel.tiles, isNotEmpty);
      expect(ownerModel.sections, isNotEmpty);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(reports(cashierNoCosts));
      await settle(tester);
      expect(find.byTooltip('Monthly report'), findsNothing);
      await tester.tap(
        find.descendant(
          of: find.byType(AppPillBar),
          matching: find.text('Inventory'),
        ),
      );
      await settle(tester);
      final cashierState = tester.state<ReportsScreenState>(
        find.byType(ReportsScreen),
      );
      final model = cashierState.buildCurrentTabPrintModel()!;
      expect(model.allColumns, isNot(contains('Avg cost')));
      expect(model.allColumns, isNot(contains('Value')));
      expect(model.allColumns, isNot(contains('Cost')));
      expect(model.allColumns, isNot(contains('Profit')));
      expect(model.allColumns, isNot(contains('Net profit')));
    },
  );
}
