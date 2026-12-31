import 'dart:convert';
import '../support/rights_people.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/audit/audit_log_screen.dart';
import 'package:wholesale_pos_app/features/auth/login_screen.dart';
import 'package:wholesale_pos_app/features/licensing/activation_screen.dart';
import 'package:wholesale_pos_app/features/reports/reports_screen.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';
import 'package:wholesale_pos_app/features/dashboard/dashboard_screen.dart';
import 'package:wholesale_pos_app/features/users/user_management_screen.dart';
import 'package:wholesale_pos_app/features/dashboard/sales_by_day_screen.dart';
import 'package:wholesale_pos_app/features/register/register_screen.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_preview_screen.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_history_screen.dart';
import 'package:wholesale_pos_app/features/customers/customers_screen.dart';
import 'package:wholesale_pos_app/features/inventory/inventory_conflicts_screen.dart';
import 'package:wholesale_pos_app/features/inventory/inventory_screen.dart';
import 'package:wholesale_pos_app/features/inventory/item_detail_screen.dart';
import 'package:wholesale_pos_app/features/inventory/product_wizard.dart';
import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';
import 'package:wholesale_pos_app/features/inventory/stock_operations_screen.dart';
import 'package:wholesale_pos_app/features/inventory/stores_screen.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';
import 'package:wholesale_pos_app/features/purchasing/new_purchase_screen.dart';
import 'package:wholesale_pos_app/features/register/register_history_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/picklist_detail_screen.dart';

// Companion to theme_device_matrix_test.dart: the screens that matrix does
// not reach (inventory, purchasing, credit, customers, stock operations,
// stores, register history, the product wizard, picklist detail) at
// small-phone, phone, tablet and desktop sizes, light and dark. Rows carry
// long names, multi-unit products and credit balances, because overflows
// hide in populated rows. Any RenderFlex overflow or other framework
// exception fails the case.
const List<Size> _sizes = [
  Size(320, 568),
  Size(390, 844),
  Size(768, 1024),
  Size(1280, 800),
];

const _longName = 'Super Sugar 1kg (bulk carton pack, imported, premium)';

void main() {
  late Database db;
  late User owner;
  late Product product;
  late Picklist picklist;
  late List<Store> stores;
  late WaitingPickupOrder pickupOrder;
  late BulkOrder bulkOrder;
  late RegisterDay registerDay;
  late Sale sale1;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner-with-a-rather-long-username',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'test-device',
      'name': 'Front Counter Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 5000,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': _longName,
      'code': 'SUGAR-1KG-BULK-CARTON-XYZ',
      'category': 'Groceries and household staples',
      'unit': 'Carton',
      'pack_units_json':
          '[{"unit":"Packet","factor_milliunits":12000},'
          '{"unit":"Piece","factor_milliunits":10000}]',
      'selling_price_minor_units': 123456789,
      'bought_price_minor_units': 98765432,
      'created_at': now,
      'updated_at': now,
    });
    for (final s in [
      ('store-1', 'Main Store on Churchill Avenue'),
      ('store-2', 'Merkato Branch Warehouse Number Two'),
    ]) {
      await db.insert('stores', {
        'id': s.$1,
        'name': s.$2,
        'pos_direct_deduction': 1,
        'created_at': now,
        'updated_at': now,
      });
    }
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 1234567000,
      'reorder_milliunits': 2000000,
      'created_at': now,
      'updated_at': now,
    });

    owner = User(
      id: 'u-owner',
      username: 'owner-with-a-rather-long-username',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );

    final credit = SqfliteCreditRepository(db);
    await credit.saveCustomer(
      PosCustomer(
        id: 'cust-1',
        name: 'Abebe Kebede Wholesale Merchant and Sons PLC',
        phone: '+251 911 111 111',
        createdAt: DateTime.now(),
      ),
    );
    await SqfliteSaleRepository(db).saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-000000001',
        cashierId: 'u-owner',
        deviceId: 'test-device',
        shiftId: 'shift-1',
        customerName: 'Abebe Kebede Wholesale Merchant and Sons PLC',
        customerId: 'cust-1',
        paymentMethod: 'LOAN',
        subtotalMinorUnits: 123456789,
        discountMinorUnits: 0,
        totalMinorUnits: 123456789,
        amountPaidMinorUnits: 123456789,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'item-1',
            saleId: 'sale-1',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: _longName,
            unitPriceSnapshotMinorUnits: 123456789,
            quantityText: '1',
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 123456789,
          ),
        ],
      ),
    );

    // A collect-later sale with nothing taken yet, so the Pickups screens
    // render a populated waiting order at every matrix size.
    await SqfliteSaleRepository(db).saveSale(
      Sale(
        id: 'sale-cl',
        receiptNumber: 'REC-000000002',
        cashierId: 'u-owner',
        deviceId: 'test-device',
        shiftId: 'shift-1',
        customerName: 'Abebe Kebede Wholesale Merchant and Sons PLC',
        customerId: 'cust-1',
        paymentMethod: 'LOAN',
        collectLater: true,
        subtotalMinorUnits: 617283945,
        discountMinorUnits: 0,
        totalMinorUnits: 617283945,
        amountPaidMinorUnits: 617283945,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'item-cl',
            saleId: 'sale-cl',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: _longName,
            unitPriceSnapshotMinorUnits: 123456789,
            quantityText: '5',
            billingQuantityMilliunits: 5000,
            lineTotalMinorUnits: 617283945,
            takeNowBillingMilliunits: 0,
          ),
        ],
      ),
    );

    final suppliers = SqfliteSupplierRepository(db);
    final supplier = await suppliers.createSupplier(
      name: 'Ethiopian Sugar Corporation Import and Distribution',
      phone: '+251 911 222 333',
      userId: 'u-owner',
    );
    final orders = SqflitePurchaseOrderRepository(db);
    final order = await orders.createOrder(
      supplierId: supplier.id,
      storeId: 'store-1',
      lines: const [
        PurchaseOrderLineInput(
          productId: 'prod-1',
          orderedMilliunits: 9999000,
          unitCostMinorUnits: 98765432,
        ),
      ],
      userId: 'u-owner',
    );
    await orders.submitOrder(id: order.id, userId: 'u-owner');
    await SqfliteDirectPurchaseRepository(db).createPurchase(
      storeId: 'store-2',
      paymentMethod: 'BANK',
      notes: 'Paid by transfer to the supplier account at the main branch',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 5000,
          unitCostMinorUnits: 98765432,
        ),
      ],
      userId: 'u-owner',
    );
    await SqfliteStockOperationsRepository(db).postAdjustment(
      storeId: 'store-1',
      productId: 'prod-1',
      deltaMilliunits: -3000,
      reason: 'Damaged in transit, water leak in the delivery truck',
      userId: 'u-owner',
    );

    await db.insert('picklists', {
      'id': 'pl-1',
      'customer_name': 'Abebe Kebede Wholesale Merchant and Sons PLC',
      'status': 'PENDING',
      'created_by': 'u-owner',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('picklist_items', {
      'id': 'pli-1',
      'picklist_id': 'pl-1',
      'product_name': _longName,
      'requested_qty': 500,
      'taken_qty': 120,
      'unit': 'Carton',
      'unit_price_minor_units': 123456789,
      'line_total_minor_units': 61728394500,
      'updated_at': now,
    });

    product = (await SqfliteProductRepository(db).getById('prod-1'))!;
    stores = await SqfliteInventoryRepository(db).getStores();
    pickupOrder = (await SqflitePickupRepository(db).listWaiting()).single;

    // A checked, released bulk order so both bulk screens render populated
    // rows at every matrix size.
    final bulk = SqfliteBulkOrderRepository(db);
    final orderNow = DateTime.now();
    // Bulk orders need a customer on the bulk-order list.
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'cust-1',
      'added_by': 'u-owner',
      'created_at': orderNow.toIso8601String(),
      'updated_at': orderNow.toIso8601String(),
    });
    await bulk.save(
      order: BulkOrder(
        id: 'bo-1',
        customerId: 'cust-1',
        storeId: 'store-1',
        createdBy: 'u-owner',
        createdAt: orderNow,
        updatedAt: orderNow,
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
            createdAt: orderNow,
            updatedAt: orderNow,
          ),
        ],
      ),
      userId: 'u-owner',
    );
    await bulk.release('bo-1', userId: 'u-owner');
    bulkOrder = await bulk.get('bo-1');
    // A credit with a photo and a debit so the register screens show
    // populated movement cards.
    final shifts = SqfliteShiftRepository(db);
    await shifts.addCashMovement(
      'shift-1',
      'DEPOSIT',
      1250000,
      'Owner topped up the drawer for change in the morning',
      userId: 'u-owner',
      photo: 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    );
    await shifts.addCashMovement(
      'shift-1',
      'WITHDRAWAL',
      300000,
      'Lunch and transport for the loading workers',
      userId: 'u-owner',
    );
    final today = DateTime.now();
    registerDay = await shifts.getRegisterDay(
      DateTime(today.year, today.month, today.day),
      userId: 'u-owner',
    );
    sale1 = (await SqfliteSaleRepository(db).getSales(userId: 'u-owner'))
        .firstWhere((s) => s.id == 'sale-1');
    picklist = Picklist.fromMap(
      (await db.query(
        'picklists',
        where: 'id = ?',
        whereArgs: ['pl-1'],
      )).single,
    );
  });

  tearDown(() async {
    AppDesign.setMode(Brightness.dark);
    await db.close();
  });

  final screens = <String, Widget Function()>{
    'Inventory': () => InventoryScreen(
      repository: SqfliteInventoryRepository(db),
      currentUser: owner,
      stockOperationsRepository: SqfliteStockOperationsRepository(db),
      productRepository: SqfliteProductRepository(db),
      purchaseOrderRepository: SqflitePurchaseOrderRepository(db),
      directPurchaseRepository: SqfliteDirectPurchaseRepository(db),
    ),
    'Item detail': () => ItemDetailScreen(
      product: product,
      repository: SqfliteInventoryRepository(db),
      stockOperationsRepository: SqfliteStockOperationsRepository(db),
      productRepository: SqfliteProductRepository(db),
      purchaseOrderRepository: SqflitePurchaseOrderRepository(db),
      directPurchaseRepository: SqfliteDirectPurchaseRepository(db),
      currentUser: owner,
    ),
    'Product wizard (edit)': () => ProductWizard(
      repository: SqfliteInventoryRepository(db),
      stores: stores,
      onFinished: (_) {},
      existingProduct: product,
      productRepository: SqfliteProductRepository(db),
    ),
    'Product wizard (new)': () => ProductWizard(
      repository: SqfliteInventoryRepository(db),
      stores: stores,
      onFinished: (_) {},
    ),
    'Purchased': () => PurchasedScreen(
      directPurchaseRepository: SqfliteDirectPurchaseRepository(db),
      productRepository: SqfliteProductRepository(db),
      inventoryRepository: SqfliteInventoryRepository(db),
      currentUser: owner,
    ),
    'New purchase': () => NewPurchaseScreen(
      productRepository: SqfliteProductRepository(db),
      inventoryRepository: SqfliteInventoryRepository(db),
      repository: SqfliteDirectPurchaseRepository(db),
      userId: 'u-owner',
    ),
    'Stock operations': () => StockOperationsScreen(
      repository: SqfliteStockOperationsRepository(db),
      inventoryRepository: SqfliteInventoryRepository(db),
      currentUser: owner,
    ),
    'Stores': () => StoresScreen(
      repository: SqfliteInventoryRepository(db),
      canManagePosDeduction: true,
      currentUserId: 'u-owner',
    ),
    'Inventory conflicts': () => InventoryConflictsScreen(
      repository: NativeBackend(
        db: db,
        deviceId: 'test-device',
        users: SqfliteUserRepository(db),
      ).inventoryConflicts!,
      currentUser: owner,
    ),
    'Customers': () => CustomersScreen(
      creditRepository: SqfliteCreditRepository(db),
      currentUser: owner,
    ),
    'Users': () => UserManagementScreen(
      userRepository: SqfliteUserRepository(db),
      currentUser: owner,
    ),
    'Dashboard': () => DashboardScreen(
      saleRepository: SqfliteSaleRepository(db),
      currentUser: owner,
      creditRepository: SqfliteCreditRepository(db),
    ),
    'New sale': () => SalesScreen(
      saleRepository: SqfliteSaleRepository(db),
      shiftRepository: SqfliteShiftRepository(db),
      inventoryRepository: SqfliteInventoryRepository(db),
      creditRepository: SqfliteCreditRepository(db),
      deviceId: 'test-device',
      currentUser: owner,
    ),
    'Register history': () => RegisterHistoryScreen(
      shiftRepository: SqfliteShiftRepository(db),
      saleRepository: SqfliteSaleRepository(db),
      currentUser: owner,
      creditRepository: SqfliteCreditRepository(db),
      onPrintDayReport: (_, _) {},
    ),
    'Pickups': () => PickupsScreen(
      repository: SqflitePickupRepository(db),
      currentUser: owner,
      swapLauncher: (
        _, {
        required order,
        required cancelMilliunits,
        required refundMinor,
      }) async {},
    ),
    'Pickup detail': () => PickupDetailScreen(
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
    'Bulk orders': () => BulkOrdersScreen(
      repository: SqfliteBulkOrderRepository(db),
      currentUser: owner,
      creditRepository: SqfliteCreditRepository(db),
      posInventory: SqfliteInventoryRepository(db),
    ),
    'Bulk order': () => BulkOrderEditorScreen(
      repository: SqfliteBulkOrderRepository(db),
      currentUser: owner,
      creditRepository: SqfliteCreditRepository(db),
      posInventory: SqfliteInventoryRepository(db),
      order: bulkOrder,
    ),
    'Warehouse': () => WarehouseScreen(
      repository: SqflitePicklistRepository(db),
      currentUser: owner,
    ),
    'New bulk order': () => BulkOrderEditorScreen(
      repository: SqfliteBulkOrderRepository(db),
      currentUser: owner,
      creditRepository: SqfliteCreditRepository(db),
      posInventory: SqfliteInventoryRepository(db),
    ),
    'Picklist detail': () => PicklistDetailScreen(
      repository: SqflitePicklistRepository(db),
      picklist: picklist,
    ),
    'Sales history': () => SalesByDayScreen(
      saleRepository: SqfliteSaleRepository(db),
      currentUser: owner,
      onSaleVoided: () {},
    ),
    'POS': () => SalesScreen(
      saleRepository: SqfliteSaleRepository(db),
      shiftRepository: SqfliteShiftRepository(db),
      inventoryRepository: SqfliteInventoryRepository(db),
      creditRepository: SqfliteCreditRepository(db),
      deviceId: 'test-device',
      currentUser: owner,
      onSaleCompleted: () {},
    ),
    'Register day': () => RegisterDayScreen(
      day: registerDay,
      shiftRepository: SqfliteShiftRepository(db),
      saleRepository: SqfliteSaleRepository(db),
      currentUser: owner,
      creditRepository: SqfliteCreditRepository(db),
    ),
    'Register': () => RegisterScreen(
      currentUser: owner,
      shiftRepository: SqfliteShiftRepository(db),
      saleRepository: SqfliteSaleRepository(db),
      creditRepository: SqfliteCreditRepository(db),
      inventoryRepository: SqfliteInventoryRepository(db),
      onShiftUpdated: () {},
      onPrintDayReport: (_, _) {},
    ),
    'Sale preview': () => SalePreviewScreen(
      sale: sale1,
      deps: SaleScreensDeps(
        sales: SqfliteSaleRepository(db),
        currentUser: owner,
        credit: SqfliteCreditRepository(db),
        pickups: SqflitePickupRepository(db),
        inventory: SqfliteInventoryRepository(db),
      ),
    ),
    'Warehouse history': () => WarehouseHistoryScreen(
      repository: SqflitePicklistRepository(db),
      showMoney: true,
    ),
    'Audit log': () => AuditLogScreen(
      saleRepository: SqfliteSaleRepository(db),
      currentUser: owner,
    ),
    // Auth frame and the eight-tab reports screen.
    'Login': () => LoginScreen(
      userRepository: SqfliteUserRepository(db),
      onLoginSuccess: (_) {},
      shopNameLoader: () async => 'Test Shop',
    ),
    'Activation': () => ActivationScreen(
      onActivated: () {},
      hardwareIdProvider: () async => 'fp-r3-matrix',
      showCodeEntry: true,
    ),
    'Reports': () => ReportsScreen(
      saleRepository: SqfliteSaleRepository(db),
      currentUser: owner,
      reporting: SqfliteReportingRepository(db),
      shiftRepository: SqfliteShiftRepository(db),
      pickups: SqflitePickupRepository(db),
      bulkOrders: SqfliteBulkOrderRepository(db),
    ),
  };

  // Spec 7: for each of the five people, a "No" button is not there, an "Ask"
  // one says so, a "Yes" one is there. The owner row is the control.
  final buttons = <(String, bool, String, String?, List<String>)>[
    // page, inside the ⋯ menu, label, label when asking, rights
    ('Customers', false, 'New customer', null, ['customer_save']),
    ('Register', false, '+ Cash in', null, ['cash_in']),
    ('Register', false, '− Cash out', null, ['cash_out']),
    ('Inventory', false, 'New item', null, ['item_add']),
    ('Item detail', false, 'Edit item', null, ['item_edit', 'item_price']),
    ('Item detail', true, 'Delete item', null, ['item_delete']),
    ('Purchased', false, 'New purchase', null, ['purchase_add']),
    ('Stock operations', false, 'Transfer', null, ['stock_move']),
    (
      'Stock operations',
      false,
      'Adjust',
      'Adjust',
      ['stock_raise', 'stock_lower'],
    ),
    ('Stock operations', false, 'Stocktake', null, ['stocktake']),
    ('Pickup detail', false, 'Refund', 'Ask to refund', ['pickup_refund']),
    ('Pickup detail', true, 'Swap item…', null, ['pickup_swap']),
    (
      'Sale preview',
      true,
      'Edit items',
      'Ask to make it smaller',
      ['sale_edit', 'sale_lower'],
    ),
    (
      'Sale preview',
      true,
      'Return items',
      'Ask to return items',
      ['sale_return'],
    ),
    // Asking for a void keeps the button of today.
    ('Sale preview', true, 'Void sale', 'Void sale', ['sale_void']),
  ];
  for (final width in [400.0, 1400.0]) {
    for (final page in {for (final b in buttons) b.$1}) {
      testWidgets('who may do what: $page at $width', (tester) async {
        tester.view.physicalSize = Size(width, 2000); // lazy lists build all
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        final boss = owner;
        // Repositories look the signed-in person up.
        await tester.runAsync(() async {
          for (final p in [abel, dawit, musa, hana, sami]) {
            await db.insert('users', {
              'id': p.id,
              'username': p.username,
              'password_hash': 'x',
              'salt': 'y',
              'role': p.role,
              'permissions': jsonEncode(p.permissions),
              'created_at': DateTime.now().toIso8601String(),
            });
          }
        });
        Future<void> settle() => tester.runAsync(() async {
          for (var i = 0; i < 6; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await tester.pump(const Duration(milliseconds: 40));
          }
        });
        Finder button(String label) =>
            find.text(label).evaluate().isNotEmpty
            ? find.text(label)
            : find.byTooltip(label);
        for (final person in [boss, abel, dawit, musa, hana, sami]) {
          owner = person;
          await tester.pumpWidget(
            MaterialApp(key: UniqueKey(), home: screens[page]!()),
          );
          await settle();
          var menuOpen = false;
          for (final (at, inMenu, label, askLabel, keys) in buttons) {
            if (at != page) continue;
            // A wide item page keeps "Edit item" in the menu too.
            if ((inMenu || (label == 'Edit item' && width > 600)) &&
                !menuOpen) {
              final more = find.byTooltip('More');
              if (more.evaluate().isNotEmpty) {
                await tester.tap(more.last);
                await settle();
              }
              menuOpen = true;
            }
            final yes = keys.any(person.mayDo);
            final asks = !yes && askLabel != null && keys.any(person.mayAsk);
            final who = '${person.username}: $label';
            expect(
              button(label),
              yes || (askLabel == label && asks) ? findsWidgets : findsNothing,
              reason: who,
            );
            if (askLabel != null && askLabel != label) {
              expect(
                button(askLabel),
                asks ? findsWidgets : findsNothing,
                reason: '$who (ask)',
              );
            }
          }
        }
      });
    }
  }

  final cases = <(Brightness, Size, double)>[
    for (final brightness in [Brightness.light, Brightness.dark])
      for (final size in _sizes) (brightness, size, 1.0),
    // Larger system text on a mainstream phone.
    (Brightness.light, const Size(390, 844), 1.3),
  ];
  for (final (brightness, size, textScale) in cases) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';
    {
      final label =
          '${size.width.toInt()}x${size.height.toInt()}'
          '${textScale == 1.0 ? '' : ' text x$textScale'}';
      group('$mode $label', () {
        for (final entry in screens.entries) {
          testWidgets(entry.key, (tester) async {
            tester.view.physicalSize = size;
            tester.view.devicePixelRatio = 1.0;
            addTearDown(tester.view.reset);
            AppDesign.setMode(brightness);
            await tester.runAsync(() async {
              await tester.pumpWidget(
                MaterialApp(
                  theme: brightness == Brightness.dark
                      ? AppTheme.dark()
                      : AppTheme.light(),
                  builder: textScale == 1.0
                      ? null
                      : (context, child) => MediaQuery(
                          data: MediaQuery.of(
                            context,
                          ).copyWith(textScaler: TextScaler.linear(textScale)),
                          child: child!,
                        ),
                  home: entry.value(),
                ),
              );
              for (var i = 0; i < 6; i++) {
                await Future<void>.delayed(const Duration(milliseconds: 40));
                await tester.pump(const Duration(milliseconds: 40));
              }
            });
            expect(
              tester.takeException(),
              isNull,
              reason: '${entry.key} overflowed or threw at $label ($mode)',
            );
            expect(
              find.textContaining('Exception'),
              findsNothing,
              reason: '${entry.key} showed raw error text at $label ($mode)',
            );
          });
        }
      });
    }
  }
}
