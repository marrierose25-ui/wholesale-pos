import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudInventoryConflictException;
import 'package:pos_core/pos_core.dart';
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
    void Function()? onSaleCompleted,
  }) => MaterialApp(
    home: Scaffold(
      body: SalesScreen(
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

  /// Taps the POS "+" and waits for the store list to load.
  Future<void> openSaleForm(WidgetTester tester) async {
    await tester.tap(find.byIcon(CupertinoIcons.plus));
    await pumpFrames(tester, 8);
  }

  /// Picks a store in the "Selling Store" sheet. Taps the house icon on the
  /// store row — its label changes once a store is picked, the icon does not.
  Future<void> pickStore(WidgetTester tester, String name) async {
    await tester.tap(find.byIcon(CupertinoIcons.house).first);
    await pumpFrames(tester, 10);
    await tester.tap(find.text(name).last);
    await pumpFrames(tester, 8);
  }

  /// Opens the product picker on the first line and taps [name].
  Future<void> pickProduct(WidgetTester tester, String name) async {
    await tester.tap(find.text('Select Item').first);
    await pumpFrames(tester, 10);
    await tester.tap(find.text(name).last);
    await pumpFrames(tester, 5);
  }

  Future<void> enterQuantity(WidgetTester tester, String value) async {
    await tester.enterText(
      find.widgetWithText(TextField, '0.0').first,
      value,
    );
    await tester.pump();
  }

  Future<void> enterPrice(WidgetTester tester, String value) async {
    await tester.enterText(
      find.widgetWithText(TextField, 'Price').first,
      value,
    );
    await tester.pump();
  }

  Future<void> enterReason(WidgetTester tester, String value) async {
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is this sale being recorded?'),
      value,
    );
    await tester.pump();
  }

  /// Fills store + product + quantity + price + method + reason, then taps
  /// Complete Sale and polls until the fake repository has the sale.
  Future<void> completeSale(
    WidgetTester tester, {
    required String storeName,
    required String productName,
    String quantity = '1',
    String price = '1200',
    String method = 'Cash',
    String reason = 'Walk-in customer',
  }) async {
    await pickStore(tester, storeName);
    await pickProduct(tester, productName);
    await enterQuantity(tester, quantity);
    await enterPrice(tester, price);
    await tester.pump();
    // Step 1 → step 2: payment fields and the reason live on the second
    // screen now.
    await tester.tap(find.text('Next'));
    await pumpFrames(tester, 5);
    // Split tender: 'Cash'/'Bank' pay the full total through that tender;
    // 'Loan' (or anything else) leaves the fields empty so the whole bill
    // becomes customer credit.
    final total = double.parse(price) * double.parse(quantity);
    final totalText = total == total.roundToDouble()
        ? total.toStringAsFixed(0)
        : total.toString();
    if (method == 'Cash') {
      await tester.enterText(
        find.widgetWithText(TextField, 'Cash received'),
        totalText,
      );
    } else if (method == 'Bank') {
      await tester.enterText(
        find.widgetWithText(TextField, 'Bank transfer'),
        totalText,
      );
    }
    await tester.pump();
    await enterReason(tester, reason);
    await tester.tap(find.text('Complete Sale'));
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  group('store selection', () {
    testWidgets('no store is pre-selected and nothing can be sold yet', (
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

        // The store row shows its hint, not a chosen store, and the items
        // area explains that a store must come first.
        expect(find.text('Select Store'), findsOneWidget);
        expect(
          find.text('Select a store first — only its stocked products can be sold.'),
          findsOneWidget,
        );
        expect(find.text('Select Item'), findsNothing);

        // No catalogue load happens until a store exists.
        expect(inventory.searches, isEmpty);

        // Next stays disabled; the empty cart is the first thing to fix.
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, 'Next'))
              .onPressed,
          isNull,
        );
        expect(find.text('Add at least one item.'), findsOneWidget);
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

        // The store's catalogue loaded scoped to s-1 with an empty query.
        expect(inventory.searches, hasLength(1));
        expect(inventory.searches.single.storeId, 's-1');
        expect(inventory.searches.single.query, '');

        // The item row is now interactive.
        expect(find.text('Select Item'), findsOneWidget);

        // The picker sheet lists only this store's products.
        await tester.tap(find.text('Select Item').first);
        await pumpFrames(tester, 3);
        expect(find.text('Sugar 1kg'), findsOneWidget);
        expect(find.text('Sugar 5kg'), findsNothing);
        // Stock and price are shown; never the cost price.
        expect(find.textContaining('12.5 kg in stock'), findsOneWidget);
        expect(find.textContaining('1,200.00 Br'), findsOneWidget);
        expect(find.textContaining('900.00 Br'), findsNothing);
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
        await tester.tap(find.text('Select Item').first);
        await pumpFrames(tester, 10);

        await tester.enterText(
          find.byKey(const Key('product_picker_search')),
          'sugar',
        );
        await settleSearch(tester);

        expect(inventory.searches.last.storeId, 's-1');
        expect(inventory.searches.last.query, 'sugar');
        expect(find.text('Sugar 1kg'), findsWidgets);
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
        expect(find.text('Sugar 1kg'), findsWidgets);

        // Switch stores mid-sale: the picked product and quantity are gone —
        // nothing may silently sell the old store's stock.
        await pickStore(tester, 'Branch');
        expect(find.text('Select Item'), findsOneWidget);
        expect(find.text('Sugar 1kg'), findsNothing);
        expect(
          tester.widget<TextField>(
            find.widgetWithText(TextField, '0.0').first,
          ).controller!.text,
          isEmpty,
        );
        expect(inventory.searches.last.storeId, 's-2');
      });
      expect(tester.takeException(), isNull);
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

        expect(
          find.textContaining('No store is enabled for POS sales yet'),
          findsOneWidget,
        );
        expect(find.text('Complete Sale'), findsNothing);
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
            ProductPackUnit(
              unit: 'Piece',
              factorMilliunits: 6000,
            ),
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

          // The unit chip defaults to the biggest unit and is tappable.
          expect(find.text('Carton'), findsOneWidget);
          await tester.tap(find.text('Carton').first);
          await pumpFrames(tester, 5);
          // The anchored unit menu lists every configured unit.
          expect(find.text('Piece'), findsOneWidget);
          expect(find.textContaining('Biggest unit'), findsOneWidget);
          await tester.tap(find.text('Piece').last);
          await pumpFrames(tester, 5);

          // Auto price re-derived: 1,200.00 / 6 = 200.00 per piece.
          expect(
            tester
                .widget<TextField>(
                  find.widgetWithText(TextField, 'Price').first,
                )
                .controller!
                .text,
            '200.00',
          );

          await enterQuantity(tester, '3');
          await tester.tap(find.text('Next'));
          await pumpFrames(tester, 5);
          // 3 pieces × 200.00 = 600.00 tendered in cash.
          await tester.enterText(
            find.widgetWithText(TextField, 'Cash received'),
            '600',
          );
          await enterReason(tester, 'Piece sale');
          await tester.tap(find.text('Complete Sale'));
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

        // Unit chip renders the unit but tapping it opens no unit sheet.
        expect(find.text('kg'), findsOneWidget);
        await tester.tap(find.text('kg').first);
        await pumpFrames(tester, 5);
        expect(find.textContaining('Sell Sugar 1kg as'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('Next stays disabled until store, line and customer are '
        'valid, then Complete Sale needs a reason', (tester) async {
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

      bool buttonEnabled(String label) =>
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, label))
              .onPressed !=
          null;

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openSaleForm(tester);
        expect(buttonEnabled('Next'), isFalse);
        expect(find.text('Add at least one item.'), findsOneWidget);

        await pickStore(tester, 'Main Store');
        expect(buttonEnabled('Next'), isFalse);

        await pickProduct(tester, 'Sugar 1kg');
        await enterQuantity(tester, '2');
        await enterPrice(tester, '1150');
        // Walk-in customer is preselected, so a valid line unlocks Next.
        expect(buttonEnabled('Next'), isTrue);

        await tester.tap(find.text('Next'));
        await pumpFrames(tester, 5);

        expect(buttonEnabled('Complete Sale'), isFalse);
        expect(find.text('Enter a reason for this sale.'), findsOneWidget);

        await tester.enterText(
          find.widgetWithText(TextField, 'Cash received'),
          '2300',
        );
        await tester.pump();
        await enterReason(tester, 'Walk-in');
        expect(buttonEnabled('Complete Sale'), isTrue);
        expect(find.text('2,300.00 Br'), findsWidgets);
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

        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, 'Next'))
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
          find.textContaining(
            'stock deduction needs owner review',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Failed to save sale'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });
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
