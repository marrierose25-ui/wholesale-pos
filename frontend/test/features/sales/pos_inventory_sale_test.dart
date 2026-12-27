import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart'
    show CloudInventoryConflictException;
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

import '../../helpers/sale_fixtures.dart';

// POS ↔ inventory widget coverage for the single-screen New Sale checkout:
// a store must be picked before anything can be sold, product search is
// scoped to that store, picked lines are cleared when the store changes,
// and every posted line carries the real product id + stockStoreId. There
// is no free-text "manual" line anymore — new sales are inventory-only.
void main() {
  final owner = User(
    id: 'u-1',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  final now = DateTime(2026, 1, 1);

  PosSellableStore store(String id, String name) =>
      PosSellableStore(id: id, name: name);

  Product product(
    String id,
    String name, {
    String unit = 'kg',
    int price = 120000,
    int cost = 90000,
  }) => Product(
    id: id,
    name: name,
    code: '',
    unit: unit,
    sellingPriceMinorUnits: price,
    boughtPriceMinorUnits: cost,
    createdAt: now,
    updatedAt: now,
  );

  PosInventoryProductMatch match(
    Product p, {
    required String storeId,
    required String storeName,
    int onHand = 12500,
  }) => PosInventoryProductMatch(
    product: p,
    storeId: storeId,
    storeName: storeName,
    onHandMilliunits: onHand,
  );

  Widget host({
    required _FakeSales sales,
    _FakeShifts? shifts,
    FakePosInventoryRepository? inventory,
    FakeCreditRepository? credit,
    GlobalKey<SalesScreenState>? key,
    void Function()? onSaleCompleted,
  }) => MaterialApp(
    home: Scaffold(
      body: SalesScreen(
        key: key,
        saleRepository: sales,
        shiftRepository: shifts ?? _FakeShifts(),
        inventoryRepository: inventory ?? FakePosInventoryRepository(),
        creditRepository: credit ?? FakeCreditRepository(),
        deviceId: 'test-device',
        currentUser: owner,
        onSaleCompleted: onSaleCompleted ?? () {},
      ),
    ),
  );

  Future<void> pumpFrames(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  /// Lets the 300ms picker-search debounce plus the fake's async gap elapse.
  Future<void> settleSearch(WidgetTester tester) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await tester.pump();
    await pumpFrames(tester, 3);
  }

  /// The POS tab is the sale form itself now; just let it settle.
  Future<void> openSaleForm(WidgetTester tester) async {
    await pumpFrames(tester, 8);
  }

  /// Phone redesign (Dec 2026): a picked line opens in a sheet with its unit,
  /// quantity and price; on a computer they stay in the row.
  Finder lineFields() {
    final sheet = find.descendant(
      of: find.byType(KitDialog),
      matching: find.byType(KitTextField),
    );
    return sheet.evaluate().isEmpty ? find.byType(KitTextField) : sheet;
  }

  Future<void> closeLine(WidgetTester tester) async {
    final done = find.widgetWithText(BusyButton, 'Done');
    if (done.evaluate().isEmpty) return;
    await tester.tap(done);
    await pumpFrames(tester, 20);
  }

  /// Picks a store on the KitSelect identified by 'pos_store_select'. When
  /// lines are already picked the control asks for confirmation; the helper
  /// confirms so the scenario can switch stores mid-sale.
  Future<void> pickStore(WidgetTester tester, String name) async {
    await closeLine(tester);
    final select = tester.widget<KitSelect<String>>(
      find.byKey(const Key('pos_store_select')),
    );
    KitOption<String>? picked;
    for (final o in select.options) {
      if (o.label == name) picked = o;
    }
    if (picked == null) {
      fail('Store "$name" is not offered by the sale form');
    }
    select.onChanged?.call(picked.value);
    await pumpFrames(tester, 8);
    final confirm = find.text('Change store');
    if (confirm.evaluate().isNotEmpty) {
      await tester.tap(confirm.last);
      await pumpFrames(tester, 8);
    }
  }

  /// Types into the item search row and picks the first result. Results are
  /// already store-scoped by the screen.
  Future<void> pickProduct(WidgetTester tester, String name) async {
    await tester.enterText(
      find.widgetWithText(
        TextField,
        'Scan barcode or type item name, code or SKU',
      ),
      name,
    );
    await settleSearch(tester);
    debugPrint(
      'RESULT_0: ${find.byKey(const ValueKey('item_search_result_0')).evaluate().length} RESULTS_TEXT: ${find.text(name).evaluate().length}',
    );
    await tester.tap(find.byKey(const ValueKey('item_search_result_0')));
    await pumpFrames(tester, 8);
  }

  /// The picked line's quantity and price are the first two KitTextFields
  /// on the cart step.
  Future<void> enterQuantity(WidgetTester tester, String value) async {
    await tester.enterText(lineFields().first, value);
    await pumpFrames(tester, 3);
  }

  Future<void> enterPrice(WidgetTester tester, String value) async {
    await tester.enterText(lineFields().at(1), value);
    await pumpFrames(tester, 3);
  }

  Future<void> pickCustomer(WidgetTester tester, String name) async {
    await closeLine(tester);
    await tester.enterText(
      find.byKey(const Key('customer_search_field')),
      name,
    );
    await pumpFrames(tester, 10);
    await tester.tap(find.text(name).last);
    await pumpFrames(tester, 10);
  }

  Future<void> enterReason(WidgetTester tester, String value) async {
    await tester.enterText(find.byKey(const Key('pos_note')), value);
    await pumpFrames(tester, 3);
  }

  /// Fills store + product + quantity + price + method + optional note, then
  /// taps Complete sale and polls until the fake repository has the sale.
  Future<void> completeSale(
    WidgetTester tester, {
    required String storeName,
    required String productName,
    String quantity = '1',
    String price = '1200',
    String method = 'Cash',
    String? reason,
  }) async {
    await pickStore(tester, storeName);
    await pickProduct(tester, productName);
    await enterQuantity(tester, quantity);
    await enterPrice(tester, price);
    await tester.pump();
    await pickCustomer(tester, 'Berari');
    // Cart step -> payment step.
    await tester.tap(find.widgetWithText(BusyButton, 'Next: payment').last);
    await pumpFrames(tester, 8);
    // Split tender: Cash/Bank pay the full total through that tender;
    // anything else leaves the fields empty so the whole bill becomes
    // customer credit.
    final total = double.parse(price) * double.parse(quantity);
    final totalText = total == total.roundToDouble()
        ? total.toStringAsFixed(0)
        : total.toString();
    if (method == 'Cash') {
      await tester.enterText(find.byKey(const Key('pos_cash')), totalText);
    } else if (method == 'Bank') {
      await tester.enterText(find.byKey(const Key('pos_bank')), totalText);
    }
    await pumpFrames(tester, 3);
    if (reason != null) await enterReason(tester, reason);
    await tester.tap(find.widgetWithText(BusyButton, 'Complete sale').last);
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  group('store selection', () {
    testWidgets('refresh preserves an unchosen store and replaces a removed one', (tester) async {
      final key = GlobalKey<SalesScreenState>();
      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main'), store('s-2', 'Branch')];
      await tester.runAsync(() async {
        await tester.pumpWidget(host(sales: _FakeSales(), inventory: inventory, key: key));
        await pumpFrames(tester);
        await key.currentState!.refresh();
        await pumpFrames(tester);
        final field = find.byKey(const Key('pos_store_select'));
        expect(tester.widget<KitSelect<String>>(field).value, isNull);
        await tester.tap(field);
        await pumpFrames(tester);
        await tester.tap(find.text('Branch').last);
        await pumpFrames(tester);
        inventory.stores.removeWhere((s) => s.id == 's-2');
        await key.currentState!.refresh();
        await pumpFrames(tester);
        expect(tester.widget<KitSelect<String>>(field).value, 's-1');
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('failed refresh keeps the cart', (tester) async {
      final key = GlobalKey<SalesScreenState>();
      final inventory = _FailingStores()
        ..stores = [store('s-1', 'Main')]
        ..results['s-1'] = [match(product('p-1', 'Sugar'), storeId: 's-1', storeName: 'Main')];
      await tester.runAsync(() async {
        await tester.pumpWidget(host(sales: _FakeSales(), inventory: inventory, key: key));
        await pumpFrames(tester);
        await pickStore(tester, 'Main');
        await pickProduct(tester, 'Sugar');
        await enterQuantity(tester, '2');
        inventory.fail = true;
        await key.currentState!.refresh();
        await pumpFrames(tester);
        expect(find.textContaining('Sugar'), findsWidgets);
        expect(find.text('Retry'), findsNothing);
        expect(tester.widget<KitTextField>(lineFields().first).controller.text, '2');
      });
      expect(tester.takeException(), isNull);
    });
    testWidgets('refresh lists new stores and preserves the cart', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final key = GlobalKey<SalesScreenState>();
      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store')]
        ..results['s-1'] = [
          match(
            product('p-1', 'Sugar'),
            storeId: 's-1',
            storeName: 'Main Store',
          ),
        ];
      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory, key: key),
        );
        await pumpFrames(tester);
        inventory.stores.add(store('s-2', 'Branch'));
        await key.currentState!.refresh();
        await pumpFrames(tester);
        final field = find.byKey(const Key('pos_store_select'));
        expect(
          tester.widget<KitSelect<String>>(field).options.map((o) => o.value),
          contains('s-2'),
        );
        await tester.tap(field);
        await pumpFrames(tester);
        await tester.tap(find.text('Branch').last);
        await pumpFrames(tester);
        expect(tester.widget<KitSelect<String>>(field).value, 's-2');
        await tester.tap(field);
        await pumpFrames(tester);
        await tester.tap(find.text('Main Store').last);
        await pumpFrames(tester);
        await pickProduct(tester, 'Sugar');
        await enterQuantity(tester, '2');
        inventory.stores.add(store('s-3', 'Third'));
        await key.currentState!.refresh();
        await pumpFrames(tester);
        expect(tester.widget<KitSelect<String>>(field).value, 's-1');
        expect(find.textContaining('Sugar'), findsWidgets);
        expect(
          tester
              .widget<KitTextField>(lineFields().first)
              .controller
              .text,
          '2',
        );
      });
      expect(tester.takeException(), isNull);
    });
    testWidgets('no store is pre-selected and nothing can be sold yet', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store'), store('s-2', 'Branch')];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);

        // Two sellable stores leave the choice open: the control shows its
        // hint, not a chosen store, and the item row stays disabled.
        final storeSelect = tester.widget<KitSelect<String>>(
          find.byKey(const Key('pos_store_select')),
        );
        expect(storeSelect.value, isNull);
        expect(storeSelect.hint, 'Choose store');
        expect(find.text('Choose a store first.'), findsOneWidget);

        // No catalogue load happens until a store exists.
        expect(inventory.searches, isEmpty);

        // Next stays disabled; the empty cart is the first thing to fix.
        expect(
          tester
              .widget<BusyButton>(
                find.widgetWithText(BusyButton, 'Next: payment').last,
              )
              .onPressed,
          isNull,
        );
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('picking a store loads its own catalogue', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final sugar = product('p-1', 'Sugar 1kg', unit: 'kg', price: 120000);
      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store'), store('s-2', 'Branch')]
        ..results['s-1'] = [
          match(sugar, storeId: 's-1', storeName: 'Main Store'),
        ]
        ..results['s-2'] = [
          match(
            product('p-2', 'Sugar 5kg', unit: 'bag', price: 550000),
            storeId: 's-2',
            storeName: 'Branch',
          ),
        ];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);

        await pickStore(tester, 'Main Store');

        // The item row waits for a query; nothing loads until then.
        expect(find.text('Choose a store first.'), findsNothing);
        expect(inventory.searches, isEmpty);
        await tester.enterText(
          find.widgetWithText(
            TextField,
            'Scan barcode or type item name, code or SKU',
          ),
          'sugar',
        );
        await settleSearch(tester);

        // The search is scoped to s-1.
        expect(inventory.searches, hasLength(1));
        expect(inventory.searches.single.storeId, 's-1');
        expect(inventory.searches.single.query, 'sugar');
        expect(find.text('Sugar 1kg'), findsOneWidget);
        expect(find.text('Sugar 5kg'), findsNothing);
        // Stock and price are shown; never the cost price.
        expect(find.textContaining('12.5 kg'), findsOneWidget);
        // B1, whole amounts omit cents.
        expect(find.textContaining('1,200'), findsOneWidget);
        expect(find.textContaining('900'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('product search inside the picker is scoped to the store', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final sugar = product('p-1', 'Sugar 1kg', unit: 'kg', price: 120000);
      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store'), store('s-2', 'Branch')]
        ..results['s-1'] = [
          match(sugar, storeId: 's-1', storeName: 'Main Store'),
        ]
        ..results['s-2'] = [
          match(
            product('p-2', 'Sugar 5kg', unit: 'bag', price: 550000),
            storeId: 's-2',
            storeName: 'Branch',
          ),
        ];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);
        await pickStore(tester, 'Main Store');
        await tester.enterText(
          find.widgetWithText(
            TextField,
            'Scan barcode or type item name, code or SKU',
          ),
          'sugar',
        );
        await settleSearch(tester);

        expect(inventory.searches.last.storeId, 's-1');
        expect(inventory.searches.last.query, 'sugar');
        expect(find.textContaining('Sugar 1kg'), findsWidgets);
        expect(find.text('Sugar 5kg'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('changing the store clears every picked line', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store'), store('s-2', 'Branch')]
        ..results['s-1'] = [
          match(
            product('p-1', 'Sugar 1kg'),
            storeId: 's-1',
            storeName: 'Main Store',
          ),
        ]
        ..results['s-2'] = [
          match(
            product('p-2', 'Sugar 5kg', unit: 'bag'),
            storeId: 's-2',
            storeName: 'Branch',
          ),
        ];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);
        await pickStore(tester, 'Main Store');
        await pickProduct(tester, 'Sugar 1kg');
        await enterQuantity(tester, '2');
        expect(find.textContaining('Sugar 1kg'), findsWidgets);

        // Switch stores mid-sale: the picked product and quantity are gone —
        // nothing may silently sell the old store's stock.
        await pickStore(tester, 'Branch');
        expect(find.text('Sugar 1kg'), findsNothing);
      });
    });

    testWidgets('no warehouse workflow is exposed in the sale form', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store')];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);

        expect(find.textContaining('arehouse'), findsNothing);
        expect(find.textContaining('picklist'), findsNothing);
        expect(find.textContaining('Picklist'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('with no sellable store the form explains instead of selling', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(
            sales: _FakeSales(),
            inventory: FakePosInventoryRepository()..stores = [],
          ),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);

        expect(find.text('No store sells from POS yet'), findsOneWidget);
        expect(find.byKey(const Key('pos_complete_sale')), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });
  });

  group('sale posting', () {
    testWidgets(
      'a picked product posts with its real id, store, negotiated price and '
      'quantity — and the reason rides on the first line',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final sugar = product(
          'p-1',
          'Sugar 1kg',
          unit: 'kg',
          price: 120000,
          cost: 95000,
        );
        final inventory = FakePosInventoryRepository()
          ..stores = [store('s-1', 'Main Store')]
          ..results['s-1'] = [
            match(sugar, storeId: 's-1', storeName: 'Main Store'),
          ];
        final sales = _FakeSales();

        await tester.runAsync(() async {
          await tester.pumpWidget(host(sales: sales, inventory: inventory));
          await pumpFrames(tester);
          await openSaleForm(tester);
          await completeSale(
            tester,
            storeName: 'Main Store',
            productName: 'Sugar 1kg',
            quantity: '2',
            price: '1150',
            method: 'Cash',
            reason: 'Wholesale drop',
          );
        });

        expect(sales.saved, hasLength(1));
        final sale = sales.saved.single;
        expect(sale.paymentMethod, 'CASH');
        expect(sale.items, hasLength(1));
        final item = sale.items.single;
        expect(item.productId, 'p-1');
        expect(item.stockStoreId, 's-1');
        expect(item.productNameSnapshot, 'Sugar 1kg');
        // Negotiated price, not the catalogue default.
        expect(item.unitPriceSnapshotMinorUnits, 115000);
        expect(item.quantityText, '2 kg');
        expect(item.billingQuantityMilliunits, 2000);
        expect(item.lineTotalMinorUnits, 230000);
        expect(sale.subtotalMinorUnits, 230000);
        expect(sale.totalMinorUnits, 230000);
        expect(item.notes, 'Wholesale drop');
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'a carton+piece product sells pieces: unit chip, derived price and '
      'factor snapshot',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final now = DateTime(2026, 1, 1);
        final oil = Product(
          id: 'p-oil',
          name: 'Cooking Oil',
          code: '',
          unit: 'Carton',
          packUnits: const [
            ProductPackUnit(unit: 'Piece', factorMilliunits: 6000),
          ],
          sellingPriceMinorUnits: 120000, // 1,200.00 Br per carton
          boughtPriceMinorUnits: 90000,
          createdAt: now,
          updatedAt: now,
        );
        final inventory = FakePosInventoryRepository()
          ..stores = [store('s-1', 'Main Store')]
          ..results['s-1'] = [
            match(oil, storeId: 's-1', storeName: 'Main Store'),
          ];
        final sales = _FakeSales();

        await tester.runAsync(() async {
          await tester.pumpWidget(host(sales: sales, inventory: inventory));
          await pumpFrames(tester);
          await openSaleForm(tester);
          await pickStore(tester, 'Main Store');
          await pickProduct(tester, 'Cooking Oil');

          // A multi-unit item requires an explicit unit.
          final unitSelect = tester.widget<KitSelect<int>>(
            find.byType(KitSelect<int>),
          );
          expect(unitSelect.value, isNull);
          expect(find.text('Pick the unit of Cooking Oil to go on.'), findsWidgets);
          expect(tester.widget<BusyButton>(
            find.widgetWithText(BusyButton, 'Next: payment').last,
          ).onPressed, isNull);
          expect([
            for (final o in unitSelect.options) o.label,
          ], containsAll(['Carton', 'Piece']));
          unitSelect.onChanged?.call(1);
          await pumpFrames(tester, 5);

          // Whole prices have no decimal fraction.
          expect(
            tester
                .widget<KitTextField>(lineFields().at(1))
                .controller
                .text,
            '200',
          );

          await enterQuantity(tester, '3');
          await pickCustomer(tester, 'Berari');
          await tester.tap(
            find.widgetWithText(BusyButton, 'Next: payment').last,
          );
          await pumpFrames(tester, 8);
          // 3 pieces × 200.00 = 600.00 tendered in cash.
          await tester.enterText(find.byKey(const Key('pos_cash')), '600');
          await enterReason(tester, 'Piece sale');
          await tester.tap(
            find.widgetWithText(BusyButton, 'Complete sale').last,
          );
          for (var i = 0; i < 50; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump(const Duration(milliseconds: 20));
          }
        });

        expect(sales.saved, hasLength(1));
        final item = sales.saved.single.items.single;
        expect(item.productId, 'p-oil');
        expect(item.stockStoreId, 's-1');
        // Billed in Piece: factor 1000, 3 piece-milliunits = 3000.
        expect(item.unitFactorMilliunits, 1000);
        expect(item.billingQuantityMilliunits, 3000);
        expect(item.unitPriceSnapshotMinorUnits, 20000);
        expect(item.quantityText, '3 Piece');
        expect(item.lineTotalMinorUnits, 60000);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('a single-unit product shows no unit picker', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store')]
        ..results['s-1'] = [
          match(
            product('p-1', 'Sugar 1kg', unit: 'kg'),
            storeId: 's-1',
            storeName: 'Main Store',
          ),
        ];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);
        await pickStore(tester, 'Main Store');
        await pickProduct(tester, 'Sugar 1kg');

        // Changed (phone redesign): the line's sheet names the unit beside
        // the stock and offers nothing to choose.
        expect(
          find.descendant(
            of: find.byType(KitDialog),
            matching: find.textContaining('kg'),
          ),
          findsWidgets,
        );
        expect(find.byType(KitSelect<int>), findsNothing);
        expect(find.text('Unit'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('Next stays disabled until store, line and customer are '
        'valid, then the payment step is ready', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store')]
        ..results['s-1'] = [
          match(
            product('p-1', 'Sugar 1kg'),
            storeId: 's-1',
            storeName: 'Main Store',
          ),
        ];

      bool nextEnabled() =>
          tester
              .widget<BusyButton>(
                find.widgetWithText(BusyButton, 'Next: payment').last,
              )
              .onPressed !=
          null;

      bool completeEnabled() =>
          tester
              .widget<BusyButton>(
                find.widgetWithText(BusyButton, 'Complete sale').last,
              )
              .onPressed !=
          null;

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);
        expect(nextEnabled(), isFalse);

        await pickStore(tester, 'Main Store');
        expect(nextEnabled(), isFalse);

        await pickProduct(tester, 'Sugar 1kg');
        await enterQuantity(tester, '2');
        await enterPrice(tester, '1150');
        // No customer yet, so Next stays disabled.
        expect(nextEnabled(), isFalse);
        await pickCustomer(tester, 'Berari');
        // Now store + line + customer are valid, so Next unlocks.
        expect(nextEnabled(), isTrue);

        await tester.tap(find.widgetWithText(BusyButton, 'Next: payment').last);
        await pumpFrames(tester, 5);

        await tester.enterText(find.byKey(const Key('pos_cash')), '2300');
        await pumpFrames(tester, 3);
        await enterReason(tester, 'Walk-in');
        await pumpFrames(tester, 5);
        expect(completeEnabled(), isTrue);
        expect(find.text('2,300 Br'), findsWidgets);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('a quantity above the store stock blocks posting', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = FakePosInventoryRepository()
        ..stores = [store('s-1', 'Main Store')]
        ..results['s-1'] = [
          // 12.5 units on hand.
          match(
            product('p-1', 'Sugar 1kg'),
            storeId: 's-1',
            storeName: 'Main Store',
            onHand: 12500,
          ),
        ];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);
        await pickStore(tester, 'Main Store');
        await pickProduct(tester, 'Sugar 1kg');
        await enterQuantity(tester, '20');
        await enterPrice(tester, '100');
        await pickCustomer(tester, 'Berari');

        expect(
          tester
              .widget<BusyButton>(
                find.widgetWithText(BusyButton, 'Next: payment').last,
              )
              .onPressed,
          isNull,
        );
        expect(find.textContaining('Not enough Sugar 1kg'), findsOneWidget);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'a preserved inventory-conflicted sale is not shown as a failed sale',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final inventory = FakePosInventoryRepository()
          ..stores = [store('s-1', 'Main Store')]
          ..results['s-1'] = [
            match(
              product('p-1', 'Sugar 1kg'),
              storeId: 's-1',
              storeName: 'Main Store',
            ),
          ];
        final sales = _FakeSales()
          ..saveError = CloudInventoryConflictException(
            saleId: 'server-sale-1',
            inventoryStatus: 'CONFLICT',
            conflictIds: const ['conflict-1'],
          );
        var completionCount = 0;

        await tester.runAsync(() async {
          await tester.pumpWidget(
            host(
              sales: sales,
              inventory: inventory,
              onSaleCompleted: () => completionCount++,
            ),
          );
          await pumpFrames(tester);
          await openSaleForm(tester);
          await completeSale(
            tester,
            storeName: 'Main Store',
            productName: 'Sugar 1kg',
          );
        });

        expect(sales.saved, isEmpty);
        expect(completionCount, 1);
        expect(
          find.textContaining('stock deduction needs owner review'),
          findsOneWidget,
        );
        expect(find.textContaining('Failed to save sale'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  testWidgets('Home/Giveaway needs a reason and costs nothing', (
    tester,
  ) async {
    final sales = _FakeSales();
    final sugar = product('p-1', 'Sugar');
    final inventory = FakePosInventoryRepository()
      ..stores = [store('s-1', 'Main')]
      ..results['s-1'] = [match(sugar, storeId: 's-1', storeName: 'Main')];
    final credit = FakeCreditRepository();
    for (final (id, name) in [
      ('walk-in', 'Berari'),
      ('giveaway', 'Home/Giveaway'),
    ]) {
      await credit.saveCustomer(
        PosCustomer(id: id, name: name, createdAt: now, updatedAt: now),
      );
    }
    await tester.runAsync(() async {
      await tester.pumpWidget(
        host(sales: sales, inventory: inventory, credit: credit),
      );
      await openSaleForm(tester);
      await pickStore(tester, 'Main');
      await pickProduct(tester, 'Sugar');
      await enterQuantity(tester, '2');
      await pickCustomer(tester, 'Home/Giveaway');
      final next = find.widgetWithText(BusyButton, 'Next: payment').last;
      await tester.ensureVisible(next);
      await pumpFrames(tester, 3);
      await tester.tap(next);
      await pumpFrames(tester, 8);

      expect(find.text('Paid on top (optional)'), findsOneWidget);
      expect(find.text('On loan'), findsNothing);
      expect(find.byKey(const Key('pos_collect_later')), findsNothing);
      expect(find.text('Normal price'), findsOneWidget);
      expect(find.text('To pay'), findsOneWidget);
      expect(
        find.text('Write the reason to complete the sale.'),
        findsOneWidget,
      );
      final done = find.widgetWithText(BusyButton, 'Complete sale').last;
      await tester.ensureVisible(done);
      await pumpFrames(tester, 3);
      await tester.tap(done);
      await pumpFrames(tester, 5);
      expect(sales.saved, isEmpty);

      await enterReason(tester, 'home');
      await tester.ensureVisible(done);
      await pumpFrames(tester, 3);
      await tester.tap(done);
      await pumpFrames(tester, 25);
    });
    // No "price below cost" question came in between (R4).
    final sale = sales.saved.single;
    expect(sale.customerId, 'giveaway');
    expect(sale.totalMinorUnits, 0);
    expect(sale.payments, isEmpty);
    expect(sale.collectLater, isFalse);
    expect(sale.items.single.unitPriceSnapshotMinorUnits, 0);
    expect(sale.items.single.notes, 'home');
  });

  testWidgets('Home/Giveaway may pay something on top, into a bank', (
    tester,
  ) async {
    bankListLoader = () async => ['CBE', 'Awash'];
    addTearDown(() => bankListLoader = null);
    final sales = _FakeSales();
    final sugar = product('p-1', 'Sugar');
    final inventory = FakePosInventoryRepository()
      ..stores = [store('s-1', 'Main')]
      ..results['s-1'] = [match(sugar, storeId: 's-1', storeName: 'Main')];
    final credit = FakeCreditRepository();
    for (final (id, name) in [
      ('walk-in', 'Berari'),
      ('giveaway', 'Home/Giveaway'),
    ]) {
      await credit.saveCustomer(
        PosCustomer(id: id, name: name, createdAt: now, updatedAt: now),
      );
    }
    await tester.runAsync(() async {
      await tester.pumpWidget(
        host(sales: sales, inventory: inventory, credit: credit),
      );
      await openSaleForm(tester);
      await pickStore(tester, 'Main');
      await pickProduct(tester, 'Sugar');
      await enterQuantity(tester, '2');
      await pickCustomer(tester, 'Home/Giveaway');
      final next = find.widgetWithText(BusyButton, 'Next: payment').last;
      await tester.ensureVisible(next);
      await pumpFrames(tester, 3);
      await tester.tap(next);
      await pumpFrames(tester, 8);

      await tester.enterText(find.byKey(const Key('pos_cash')), '50');
      await tester.enterText(find.byKey(const Key('pos_bank')), '30');
      await pumpFrames(tester, 5);
      final done = find.widgetWithText(BusyButton, 'Complete sale').last;
      await enterReason(tester, 'home');
      await tester.ensureVisible(done);
      await pumpFrames(tester, 3);
      await tester.tap(done);
      await pumpFrames(tester, 5);
      expect(sales.saved, isEmpty);
      expect(
        find.text('Choose which bank the money went into.'),
        findsOneWidget,
      );
      await tester.ensureVisible(find.byKey(const Key('bank_picker')));
      await tester.tap(find.byKey(const Key('bank_picker')));
      await pumpFrames(tester, 8);
      await tester.tap(find.text('CBE').last);
      await pumpFrames(tester, 8);
      await tester.ensureVisible(done);
      await pumpFrames(tester, 3);
      await tester.tap(done);
      await pumpFrames(tester, 25);
    });
    final sale = sales.saved.single;
    expect(sale.customerId, 'giveaway');
    expect(sale.totalMinorUnits, 8000);
    expect(sale.paymentMethod, 'MIXED');
    expect(
      [for (final p in sale.payments) (p.method, p.amountMinorUnits, p.bankName)],
      [('CASH', 5000, null), ('BANK', 3000, 'CBE')],
    );
    final line = sale.items.single;
    expect(line.lineTotalMinorUnits, 8000);
    expect(line.unitPriceSnapshotMinorUnits, 4000);
    expect(line.notes, 'home');
  });

  testWidgets('leaving Home/Giveaway empties the money boxes', (
    tester,
  ) async {
    final inventory = FakePosInventoryRepository()
      ..stores = [store('s-1', 'Main')]
      ..results['s-1'] = [
        match(product('p-1', 'Sugar'), storeId: 's-1', storeName: 'Main'),
      ];
    final credit = FakeCreditRepository();
    for (final (id, name) in [
      ('walk-in', 'Berari'),
      ('giveaway', 'Home/Giveaway'),
    ]) {
      await credit.saveCustomer(
        PosCustomer(id: id, name: name, createdAt: now, updatedAt: now),
      );
    }
    await tester.runAsync(() async {
      await tester.pumpWidget(
        host(sales: _FakeSales(), inventory: inventory, credit: credit),
      );
      await openSaleForm(tester);
      await pickStore(tester, 'Main');
      await pickProduct(tester, 'Sugar');
      await pickCustomer(tester, 'Home/Giveaway');
      await tester.tap(find.text('Change').first);
      await pumpFrames(tester, 5);
      await pickCustomer(tester, 'Berari');
      await enterQuantity(tester, '1');
      final next = find.widgetWithText(BusyButton, 'Next: payment').last;
      await tester.ensureVisible(next);
      await pumpFrames(tester, 3);
      await tester.tap(next);
      await pumpFrames(tester, 8);
      for (final key in ['pos_cash', 'pos_bank']) {
        expect(
          tester.widget<TextField>(find.byKey(Key(key))).controller!.text,
          isEmpty,
        );
      }
    });
  });
}

class _FailingStores extends FakePosInventoryRepository {
  bool fail = false;
  @override
  Future<List<PosSellableStore>> getSellableStores() async {
    if (fail) throw Exception('Store lookup failed');
    return super.getSellableStores();
  }
}

class _FakeSales implements SaleRepository {
  final List<Sale> saved = [];
  Object? saveError;

  @override
  Future<void> saveSale(Sale sale) async {
    if (saveError != null) throw saveError!;
    saved.add(sale);
  }

  @override
  Future<String> nextReceiptNumber({String? userId}) async => 'R-0001';

  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) async => {};

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused in POS inventory test');
}

class _FakeShifts implements ShiftRepository {
  @override
  Future<Shift> ensureActiveShift(String cashierId, {String? userId}) async =>
      Shift(
        id: 'shift-1',
        cashierId: cashierId,
        openingCashMinorUnits: 0,
        status: 'OPEN',
        openedAt: DateTime(2026),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused in POS inventory test');
}
