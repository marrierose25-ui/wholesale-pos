import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';
import 'package:wholesale_pos_app/features/customers/customers_screen.dart';
import 'package:wholesale_pos_app/features/inventory/inventory_conflicts_screen.dart';
import 'package:wholesale_pos_app/features/inventory/inventory_screen.dart';
import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';
import 'package:wholesale_pos_app/features/inventory/stores_screen.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';
import 'package:wholesale_pos_app/features/register/register_screen.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';
import 'package:wholesale_pos_app/features/salesman/salesman_screen.dart';
import 'package:wholesale_pos_app/features/settings/settings_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';

import 'package:wholesale_pos_app/features/warehouse/warehouse_history_screen.dart';
import 'package:wholesale_pos_app/core/history/history_screen.dart';
import '../../helpers/sale_fixtures.dart';
import '../../support/rights_people.dart';

/// Item 7: a button is there only for someone who may use it, on the pages the
/// screen matrix does not cover, for the owner, the five people and one more
/// who has to ask, on a phone and on a computer.
User _u(String id, String role, List<String> rights) => User(
  id: id,
  username: id,
  passwordHash: 'x',
  salt: 'x',
  role: role,
  permissions: rights,
);

final _owner = _u('owner', 'OWNER', const []);
final _kim = _u('kim', 'CASHIER', [
  for (final page in kRightPages.keys)
    if (page != 'settings' && page != 'customers' && page != 'warehouse') page,
  ...kWarehouseTicks,
  for (final rule in kRightRules)
    if (!kWarehouseTicks.contains(rule.key))
      '${rule.key}:${rule.canAsk ? 'ask' : 'yes'}',
  'rights:2',
]);
final _people = [_owner, abel, dawit, musa, hana, sami, _kim];

class _Page {
  _Page(this.tester, this.phone, this.user);
  final WidgetTester tester;
  final bool phone;
  final User user;

  Future<void> settle([int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> show(Widget home) async {
    await tester.pumpWidget(MaterialApp(key: UniqueKey(), home: home));
    await settle(12);
  }

  /// Taps it if it is there.
  Future<bool> tap(Finder finder) async {
    if (finder.evaluate().isEmpty) return false;
    await tester.ensureVisible(finder.last);
    await tester.pump();
    await tester.tap(finder.last);
    await settle();
    return true;
  }

  /// A button on the page, or a row of one of its ⋯ menus.
  void offers(String label, bool there) {
    final inMenu = find
        .byType(MoreMenu)
        .evaluate()
        .any((e) => (e.widget as MoreMenu).items.any((i) => i.label == label));
    expect(
      inMenu || find.text(label).evaluate().isNotEmpty,
      there,
      reason: '${user.username}: $label',
    );
  }

  Future<void> back() async =>
      tap(find.byKey(const ValueKey('app-top-bar-back')));

  void sees(Finder finder, bool there, String what) => expect(
    finder,
    there ? findsWidgets : findsNothing,
    reason: '${user.username}: $what',
  );

}

void main() {
  late Database db;
  late SqfliteSalesmanRepository salesman;
  late SqfliteBulkOrderRepository bulk;
  late SqflitePicklistRepository lists;
  final now = DateTime.now();
  final stamp = now.toIso8601String();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    salesman = SqfliteSalesmanRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    lists = SqflitePicklistRepository(db);
    for (final u in _people) {
      await db.insert('users', {
        'id': u.id,
        'username': u.username,
        'password_hash': 'x',
        'salt': 'x',
        'role': u.role,
        'permissions': jsonEncode(u.permissions),
        'is_active': 1,
        'created_at': stamp,
      });
    }
    await db.insert('shifts', {
      'id': 'shift',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 10000000,
      'opened_at': stamp,
      'status': 'OPEN',
    });
    await db.insert('stores', {
      'id': 'store',
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('products', {
      'id': 'product',
      'name': 'Cement',
      'code': 'CEM',
      'unit': 'bag',
      'selling_price_minor_units': 5000,
      'avg_cost_mm': 1000,
      'is_active': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('store_inventory', {
      'id': 'stock',
      'store_id': 'store',
      'product_id': 'product',
      'on_hand_milliunits': 500000,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('pos_customers', {
      'id': 'customer',
      'name': 'Almaz',
      'created_at': stamp,
      'updated_at': stamp,
    });
  });
  tearDown(() => db.close());

  /// Runs [body] for every person at a phone and a computer width.
  void forEveryone(
    String name,
    Future<void> Function() seed,
    Future<void> Function(_Page page, User user) body,
  ) {
    for (final width in [400.0, 1400.0]) {
      testWidgets('who may do what: $name at $width', (tester) async {
        tester.view.physicalSize = Size(width, 2400); // lazy lists build all
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.runAsync(() async {
          await seed();
          for (final user in _people) {
            await body(_Page(tester, width < 600, user), user);
          }
        });
      });
    }
  }

  // --- Salesman -----------------------------------------------------------

  forEveryone(
    'Salesman',
    () async {
      final item = await salesman.saveItem(
        name: 'Sosi',
        unit: 'carton',
        boughtPriceMinorUnits: 90000,
        sellingPriceMinorUnits: 100000,
        quantityMilliunits: 400000,
        userId: 'owner',
      );
      Future<String> sale(String customer) => salesman.saveSale(
        itemId: item,
        customerName: customer,
        quantityMilliunits: 10000,
        unitPriceMinorUnits: 100000,
        userId: 'owner',
      );
      // Waiting for release.
      await sale('Aster');
      // Given, with one payment the owner took and one waiting.
      final given = await sale('Biruk');
      await salesman.release(given, userId: 'owner');
      await salesman.give(given, userId: 'owner');
      await salesman.pay(
        given,
        cashMinor: 100000,
        bankMinor: 0,
        userId: 'owner',
      );
      await salesman.pay(
        given,
        cashMinor: 50000,
        bankMinor: 0,
        userId: 'kim',
      );
    },
    (page, user) async {
      await page.show(
        SalesmanScreen(repository: salesman, currentUser: user),
      );
      page.sees(
        find.byKey(const ValueKey('salesman_new_item')),
        user.mayDo('salesman_items'),
        'New item',
      );
      await page.tap(find.text('Sosi'));
      page.sees(
        find.byKey(const ValueKey('salesman_add_customer')),
        user.mayDo('salesman_sell'),
        'Add customer',
      );
      page.offers('Adjustment', user.mayDo('salesman_items'));
      page.offers('Edit item', user.mayDo('salesman_items'));
      await page.tap(find.text('Aster'));
      page.offers('Edit', user.mayDo('salesman_edit'));
      page.offers('Cancel sale', user.mayDo('salesman_cancel'));
      page.offers('Undo give', false);
      await page.back();
      await page.tap(find.text('Biruk'));
      page.offers(
        'Mark as paid',
        user.mayDo('salesman_paid') || user.mayAsk('salesman_paid'),
      );
      page.offers('Approve', user.mayDo('approve_requests'));
      page.offers('Reject', user.mayDo('approve_requests'));
      page.sees(
        find.widgetWithText(BusyButton, 'Undo'),
        user.mayDo('salesman_undo'),
        'Undo payment',
      );
      page.offers('Return', user.mayDo('salesman_undo'));
      page.offers('Undo give', user.mayDo('give_undo'));
    },
  );

  // --- Faktur -------------------------------------------------------------

  Future<BulkOrder> faktur(
    String id, {
    bool release = true,
    int workers = 0,
  }) async {
    await bulk.save(
      order: BulkOrder(
        id: id,
        customerId: 'customer',
        storeId: 'store',
        createdBy: 'owner',
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'line-$id',
            orderId: id,
            lineNo: 1,
            productId: 'product',
            productNameSnapshot: 'Cement',
            unitLabel: 'bag',
            quantityMilliunits: 15000,
            listPriceMinorUnits: 5000,
            unitPriceMinorUnits: 5000,
            workersPriceMinorUnits: workers,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: 'owner',
    );
    if (release) await bulk.release(id, userId: 'owner');
    return bulk.get(id);
  }

  Future<void> cityCustomer() async {
    final city = await bulk.saveCity(name: 'Jigjiga', userId: 'owner');
    await bulk.addBulkCustomer('customer', cityId: city.id, userId: 'owner');
  }

  forEveryone('Faktur list', cityCustomer, (page, user) async {
    final manages = user.mayDo('faktur_customers');
    await page.show(
      BulkOrdersScreen(
        repository: bulk,
        currentUser: user,
        creditRepository: SqfliteCreditRepository(db),
        posInventory: SqfliteInventoryRepository(db),
      ),
    );
    page.sees(find.byKey(const Key('bulk_add_city')), manages, 'Add city');
    page.offers('Rename', manages);
    page.offers('Delete', manages);
    await page.tap(find.text('Jigjiga'));
    expect(find.text('Almaz'), findsWidgets);
    page.offers('Add customer', manages);
    page.offers('Move to another city', manages);
    page.offers('Remove from faktur', manages);
  });

  late BulkOrder fresh, released, waiting, done;
  forEveryone(
    'Faktur page',
    () async {
      await cityCustomer();
      fresh = await faktur('fresh', release: false);
      released = await faktur('released');
      await faktur('waiting');
      await bulk.take(
        lineId: 'line-waiting',
        quantityMilliunits: 5000,
        userId: 'owner',
      );
      await bulk.leaveForPickup(orderId: 'waiting', userId: 'owner');
      await bulk.payFaktur(
        orderId: 'waiting',
        cashMinor: 10000,
        bankMinor: 0,
        full: false,
        userId: 'owner',
      );
      waiting = await bulk.get('waiting');
      await faktur('done');
      await bulk.take(
        lineId: 'line-done',
        quantityMilliunits: 15000,
        userId: 'owner',
      );
      done = await bulk.get('done');
    },
    (page, user) async {
      Future<void> open(BulkOrder order) => page.show(
        BulkOrderEditorScreen(
          repository: bulk,
          currentUser: user,
          creditRepository: SqfliteCreditRepository(db),
          posInventory: SqfliteInventoryRepository(db),
          order: order,
        ),
      );
      bool may(String a) => user.mayDo(a);

      await open(fresh);
      page.offers('Release', may('faktur_release'));
      page.offers('Mark paid', may('faktur_paid'));
      page.offers('Cancel faktur', may('faktur_cancel'));
      page.offers('Rest moved to a new faktur', may('faktur_rest_moved'));
      page.offers('Change price', may('faktur_price'));
      page.offers('Cancel untaken…', may('faktur_cancel'));
      page.offers(
        'Edit quantity',
        user.role == 'OWNER' || user.can('bulk_orders'),
      );

      await open(released);
      page.offers('Remove release', may('faktur_unrelease'));

      await open(waiting);
      page.sees(
        find.byTooltip('Undo payment'),
        may('faktur_undo_paid'),
        'Undo payment',
      );
      final refunds =
          may('pickup_refund') ||
          user.mayAsk('pickup_refund') ||
          (user.can('bulk_orders') &&
              !user.permissions.any((p) => p.startsWith('pickup_refund:')));
      page.offers('Undo give', may('give_undo'));
      page.offers('Cancel untaken…', may('faktur_cancel') || refunds);

      await open(done);
      page.offers('Save to history', may('faktur_archive'));
    },
  );

  // --- Register -----------------------------------------------------------

  forEveryone(
    'Register',
    () async {
      await SqfliteShiftRepository(db).addCashMovement(
        'shift',
        'DEPOSIT',
        100000,
        'Change for the morning',
        userId: 'owner',
      );
      // Fakturs given in full earn the workers their pay.
      await cityCustomer();
      await faktur('paid-work', workers: 100);
      await bulk.take(
        lineId: 'line-paid-work',
        quantityMilliunits: 15000,
        userId: 'owner',
      );
      // A payment waiting for a yes.
      final item = await salesman.saveItem(
        name: 'Sosi',
        unit: 'carton',
        boughtPriceMinorUnits: 90000,
        sellingPriceMinorUnits: 100000,
        quantityMilliunits: 400000,
        userId: 'owner',
      );
      final sale = await salesman.saveSale(
        itemId: item,
        customerName: 'Biruk',
        quantityMilliunits: 10000,
        unitPriceMinorUnits: 100000,
        userId: 'owner',
      );
      await salesman.release(sale, userId: 'owner');
      await salesman.pay(sale, cashMinor: 50000, bankMinor: 0, userId: 'kim');
    },
    (page, user) async {
      final backend = NativeBackend(
        db: db,
        deviceId: 'device',
        users: SqfliteUserRepository(db),
      );
      SyncOutbox.signedInUserId = user.id;
      await page.show(
        RegisterScreen(
          currentUser: user,
          shiftRepository: backend.shifts,
          saleRepository: backend.sales,
          creditRepository: backend.credit,
          workersPayRepository: backend.workersPay,
          salesman: salesman,
          onShiftUpdated: () {},
        ),
      );
      page.offers('+ Cash in', user.mayDo('cash_in'));
      page.offers('− Cash out', user.mayDo('cash_out'));
      page.offers('Approve', user.mayDo('approve_requests'));
      page.offers('Reject', user.mayDo('approve_requests'));

      final workers = page.phone
          ? find.text("Workers' pay")
          : find.textContaining("Workers' pay");
      if (await page.tap(workers)) {
        page.offers('Pay workers', user.mayDo('pay_workers'));
        await page.tap(find.text('Close'));
        await page.tap(find.text('Back'));
      }

      await page.show(
        RegisterScreen(
          currentUser: user,
          shiftRepository: backend.shifts,
          saleRepository: backend.sales,
          onShiftUpdated: () {},
        ),
      );
      final opened = await page.tap(find.text('Change for the morning'));
      // Someone without the Register page is refused the whole drawer.
      expect(
        opened,
        user.role == 'OWNER' || user.can('register'),
        reason: user.username,
      );
      page.offers(
        'Void cash in',
        opened && (user.mayDo('cash_void') || user.mayAsk('cash_void')),
      );
      SyncOutbox.signedInUserId = null;
    },
  );

  // --- Customers, Settings ------------------------------------------------

  forEveryone('Customer editor', () async {}, (page, user) async {
    SyncOutbox.signedInUserId = user.id;
    await page.show(
      CustomersScreen(
        creditRepository: SqfliteCreditRepository(db),
        currentUser: user,
      ),
    );
    await page.tap(find.text('Almaz'));
    page.offers('Save', user.mayDo('customer_save'));
    page.offers(
      'Delete',
      user.mayDo('customer_save') && user.mayDo('customer_delete'),
    );
    SyncOutbox.signedInUserId = null;
  });

  forEveryone('Settings', () async {}, (page, user) async {
    await page.show(
      SettingsScreen(
        currentUser: user,
        backend: NativeBackend(
          db: db,
          deviceId: 'device',
          users: SqfliteUserRepository(db),
        ),
        isDarkMode: false,
        onToggleTheme: () {},
        onLogout: () {},
      ),
    );
    page.offers('Shop details', user.mayDo('shop_details'));
    page.offers('Banks', user.mayDo('banks'));
    page.offers('Export Data (Backup)', user.mayDo('backup'));
  });

  // --- Inventory, Stores, Purchased ---------------------------------------

  forEveryone('Inventory and Stores', () async {
    // The only store cannot be deleted, so there are two.
    await db.insert('stores', {
      'id': 'store-2',
      'name': 'Second',
      'pos_direct_deduction': 0,
      'created_at': stamp,
      'updated_at': stamp,
    });
  }, (page, user) async {
    final backend = NativeBackend(
      db: db,
      deviceId: 'device',
      users: SqfliteUserRepository(db),
    );
    await page.show(
      InventoryScreen(
        repository: backend.inventory!,
        currentUser: user,
        conflictRepository: backend.inventoryConflicts,
        stockOperationsRepository: backend.stockOperations,
        productRepository: backend.products,
      ),
    );
    page.offers('Inventory conflicts', user.mayDo('conflicts'));

    await page.show(
      InventoryConflictsScreen(
        repository: backend.inventoryConflicts!,
        currentUser: user,
      ),
    );
    page.sees(
      find.text('Only the owner can review inventory conflicts.'),
      !user.mayDo('conflicts'),
      'conflicts refused',
    );

    await page.show(
      InventoryScreen(
        repository: backend.inventory!,
        currentUser: user,
        productRepository: backend.products,
      ),
    );
    await page.tap(find.byTooltip('More'));
    expect(await page.tap(find.text('Stores')), isTrue);
    page.offers('Rename', user.mayDo('store_edit'));
    page.offers('Delete store', user.mayDo('store_edit'));
    // The first store sells in POS, the second does not.
    page.offers('Turn off POS deduction', user.mayDo('store_switches'));
    page.offers('Turn on POS deduction', user.mayDo('store_switches'));
  });

  forEveryone(
    'Purchase',
    () async {
      await SqfliteDirectPurchaseRepository(db).createPurchase(
        storeId: 'store',
        paymentMethod: 'BANK',
        notes: 'Cement lorry',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'product',
            quantityMilliunits: 5000,
            unitCostMinorUnits: 1000,
          ),
        ],
        userId: 'owner',
      );
    },
    (page, user) async {
      await page.show(
        PurchasedScreen(
          directPurchaseRepository: SqfliteDirectPurchaseRepository(db),
          productRepository: SqfliteProductRepository(db),
          inventoryRepository: SqfliteInventoryRepository(db),
          currentUser: user,
        ),
      );
      // A phone lists the days first.
      if (page.phone) await page.tap(find.textContaining('Today'));
      expect(
        await page.tap(find.textContaining('Cement')),
        isTrue,
        reason: '${user.username}: ${[for (final e in find.byType(Text).evaluate()) (e.widget as Text).data]}',
      );
      page.offers('Void purchase', user.mayDo('purchase_void'));
      page.offers(
        'Ask to void',
        !user.mayDo('purchase_void') && user.mayAsk('purchase_void'),
      );
      final edits = user.mayDo('purchase_edit') || user.mayDo('purchase_lower');
      page.offers('Edit purchase', edits);
      page.offers(
        'Ask to make it smaller',
        !edits && user.mayAsk('purchase_lower'),
      );
    },
  );

  // --- Warehouse ----------------------------------------------------------

  forEveryone(
    'Warehouse',
    () async {
      await cityCustomer();
      await faktur('order');
      await bulk.take(
        lineId: 'line-order',
        quantityMilliunits: 5000,
        userId: 'owner',
      );
      await lists.createPicklist(
        Picklist(
          id: 'pick',
          customerName: 'Abdi',
          status: Picklist.statusPending,
          createdBy: 'owner',
          createdAt: now,
          updatedAt: now,
        ),
        [
          PicklistItem(
            id: 'entry',
            picklistId: 'pick',
            productName: 'Sugar',
            requestedQty: 5,
            takenQty: 2,
            updatedAt: now,
          ),
        ],
      );
    },
    (page, user) async {
      Future<void> open() => page.show(
        WarehouseScreen(
          repository: lists,
          bulkOrders: bulk,
          currentUser: user,
        ),
      );
      final undo = user.mayDo('give_undo');
      final delete = user.mayDo('list_delete');

      await open();
      if (await page.tap(find.text('Abdi'))) {
        page.offers('Delete entry', delete);
        page.offers('Delete list', delete);
        page.offers('Undo give', undo);
        page.offers('Undo all gives', undo);
      } else {
        // Only Musa, Sami, Kim and the owner work in the warehouse.
        expect(user.id, isIn(['abel', 'dawit', 'hana']));
      }

      await open();
      if (await page.tap(find.textContaining('Faktur'))) {
        await page.tap(find.text('Jigjiga'));
        expect(await page.tap(find.text('Almaz')), isTrue, reason: user.id);
        page.offers('Undo give', undo);
        page.offers('Undo all gives', undo);
      } else {
        expect(user.id, isIn(['abel', 'dawit', 'hana']));
      }

      await page.show(
        WarehouseHistoryScreen(
          repository: lists,
          bulkOrders: bulk,
          currentUser: user,
        ),
      );
      await page.tap(find.textContaining('Today'));
      expect(await page.tap(find.textContaining('Abdi')), isTrue);
      page.offers('Undo give', undo);
      page.offers('Undo all gives', undo);
    },
  );

  // --- Pickups hand-over ---------------------------------------------------

  forEveryone('Pickup undo', () async {}, (page, user) async {
    final repository = _Pickups(
      WaitingPickupOrder(
        saleId: 'sale',
        receiptNumber: 'R1',
        customerName: 'Abdi',
        saleDate: now,
        waitingItemCount: 1,
        lines: const [
          WaitingPickupLine(
            saleItemId: 'item',
            productName: 'Sugar',
            orderedMilliunits: 5000,
            collectedMilliunits: 2000,
            cancelledMilliunits: 0,
            waitingMilliunits: 3000,
          ),
        ],
      ),
    );
    await page.show(
      PickupDetailScreen(
        order: repository.order,
        repository: repository,
        currentUser: user,
        swapLauncher: (
          _, {
          required order,
          required cancelMilliunits,
          required refundMinor,
        }) async {},
      ),
    );
    page.offers('Undo hand-over…', user.mayDo('give_undo'));
    page.offers('Swap item…', user.mayDo('pickup_swap'));

    await page.show(
      HistoryScreen(
        title: 'History',
        source: PickupHistorySource(repository, currentUser: user),
        searchHint: 'Search',
        emptyText: 'Nothing',
      ),
    );
    await page.tap(find.textContaining('Today'));
    expect(await page.tap(find.textContaining('Abdi')), isTrue);
    page.offers('Undo hand-over', user.mayDo('give_undo'));
  });

  // --- POS -----------------------------------------------------------------

  forEveryone(
    'POS',
    () async {
      await db.insert('devices', {
        'id': 'device',
        'name': 'Till',
        'platform': 'Windows',
      });
    },
    (page, user) async {
      SyncOutbox.signedInUserId = user.id;
      final tester = page.tester;
      final inventory = FakePosInventoryRepository()
        ..stores = [PosSellableStore(id: 'store', name: 'Store')]
        ..results['store'] = [
          PosInventoryProductMatch(
            product: Product(
              id: 'product',
              name: 'Cement',
              code: '',
              unit: 'bag',
              sellingPriceMinorUnits: 5000,
              boughtPriceMinorUnits: 0,
              createdAt: now,
              updatedAt: now,
            ),
            storeId: 'store',
            storeName: 'Store',
            onHandMilliunits: 100000,
          ),
        ];
      await page.show(
        Scaffold(
          body: SalesScreen(
            saleRepository: SqfliteSaleRepository(db),
            shiftRepository: SqfliteShiftRepository(db),
            inventoryRepository: inventory,
            creditRepository: SqfliteCreditRepository(db),
            deviceId: 'device',
            currentUser: user,
            onSaleCompleted: () {},
          ),
        ),
      );
      await page.tap(find.byKey(const Key('pos_store_select')));
      await page.tap(find.text('Store'));
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('pos_search_store')),
          matching: find.byType(TextField),
        ),
        'Cement',
      );
      await page.settle(12);
      await page.tap(find.text('Cement'));
      final price = find.byWidgetPredicate(
        (w) => w is KitTextField && w.hint == '–',
      );
      expect(price, findsWidgets, reason: user.id);
      expect(
        tester.widget<KitTextField>(price.first).readOnly,
        !user.mayDo('price_change'),
        reason: '${user.id}: price',
      );
      await tester.enterText(
        find.descendant(
          of: find.byWidgetPredicate((w) => w is KitTextField && w.hint == '0'),
          matching: find.byType(TextField),
        ),
        '2',
      );
      final customer = find.byKey(const Key('customer_search_field'));
      await tester.enterText(customer, 'Give');
      await page.settle();
      page.sees(
        find.textContaining('Giveaway'),
        user.mayDo('giveaway'),
        'Giveaway customer',
      );
      // Selling on loan: nothing is paid now.
      await tester.enterText(customer, 'Almaz');
      await page.settle();
      await page.tap(find.text('Almaz'));
      expect(
        await page.tap(find.text('Next: payment')),
        isTrue,
        reason: user.id,
      );
      await tester.enterText(find.byKey(const Key('pos_cash')), '0');
      await tester.enterText(find.byKey(const Key('pos_note')), 'On loan');
      await page.settle();
      // The phone's button sits in the bottom bar, without the key.
      final complete = tester.widget<BusyButton>(
        find.byWidgetPredicate(
          (w) => w is BusyButton && w.label == 'Complete sale',
        ),
      );
      expect(
        complete.onPressed != null,
        user.mayDo('sell_loan'),
        reason: '${user.id}: sell on loan',
      );
      SyncOutbox.signedInUserId = null;
    },
  );
}

class _Pickups implements PickupRepository {
  _Pickups(this.order);
  final WaitingPickupOrder order;

  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) async => [
    order,
  ];
  @override
  Future<List<WaitingPickupOrder>> listDone({
    String? search,
    DateTime? from,
  }) async => [order];
  @override
  Future<List<PickupHistoryRow>> listHistory({required String saleId}) async =>
      const [];
  @override
  Future<List<PickupRefund>> listRefunds({
    required DateTime from,
    required DateTime to,
  }) async => const [];
  @override
  Future<List<PickupRefund>> listFakturRefunds({
    String? orderId,
    DateTime? from,
    DateTime? to,
  }) async => const [];
  @override
  Future<List<PickupWarehouseStore>> listWarehouseStores() async => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused pickup method');
}
