import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudInventoryConflictException;
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

// POS ↔ inventory widget coverage: the New Sale dialog must require an
// explicit store pick before catalogue search, scope every search to that
// store, lock name/unit once a suggestion is chosen, keep the price
// negotiable, and still allow a fully manual line (productId 'MANUAL', no
// stockStoreId) — including when no direct-deduction store exists.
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
    _FakePosInventory? inventory,
    void Function()? onSaleCompleted,
  }) => MaterialApp(
    home: Scaffold(
      body: SalesScreen(
        saleRepository: sales,
        shiftRepository: shifts ?? _FakeShifts(),
        inventoryRepository: inventory,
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

  /// Lets the 300ms search debounce plus the fake's async gap elapse.
  Future<void> settleSearch(WidgetTester tester) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await tester.pump();
    await pumpFrames(tester, 3);
  }

  Future<void> openDialog(WidgetTester tester) async {
    await tester.tap(find.byIcon(CupertinoIcons.plus));
    await pumpFrames(tester);
  }

  /// Picks a store in the "Sell from store" dropdown.
  Future<void> pickStore(WidgetTester tester, String name) async {
    await tester.tap(find.byType(DropdownButtonFormField<PosSellableStore>));
    await pumpFrames(tester, 3);
    // .last — the offstage menu-measurement copy matches find.text too.
    await tester.tap(find.text(name).last);
    await pumpFrames(tester, 3);
  }

  /// Drives step 1 (fields + Next) and step 2 (Cash + reason + Complete),
  /// then polls until the fake repository has the sale.
  Future<void> completeSale(WidgetTester tester) async {
    await tester.tap(find.text('Next'));
    await pumpFrames(tester);
    await tester.tap(find.text('Cash'));
    await pumpFrames(tester);
    await tester.enterText(
      find.widgetWithText(TextField, 'Reason / Reference'),
      'Walk-in customer',
    );
    await tester.pump();
    await tester.tap(find.text('Complete'));
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  group('store selection', () {
    testWidgets('no store is pre-selected, even when only one exists', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = _FakePosInventory()
        ..stores = [store('s-1', 'Main Store')];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openDialog(tester);
        await pumpFrames(tester, 5);

        // The dropdown shows its hint, not a chosen store.
        expect(find.text('Select a store (optional)'), findsOneWidget);
        expect(find.text('Main Store'), findsNothing);

        // Typing a name must NOT search while no store is picked.
        await tester.enterText(find.widgetWithText(TextField, 'Name'), 'sugar');
        await settleSearch(tester);
        expect(inventory.searches, isEmpty);
        expect(find.textContaining('in stock'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('product search is scoped to the selected store', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final sugar = product('p-1', 'Sugar 1kg', unit: 'kg', price: 120000);
      final inventory = _FakePosInventory()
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
        await openDialog(tester);
        await pumpFrames(tester, 5);

        await pickStore(tester, 'Main Store');
        await tester.enterText(find.widgetWithText(TextField, 'Name'), 'sugar');
        await settleSearch(tester);

        expect(inventory.searches, hasLength(1));
        expect(inventory.searches.single.storeId, 's-1');
        expect(inventory.searches.single.query, 'sugar');
        expect(find.text('Sugar 1kg'), findsOneWidget);
        expect(find.text('Sugar 5kg'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('changing the store refreshes the suggestions', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = _FakePosInventory()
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
        await openDialog(tester);
        await pumpFrames(tester, 5);

        await pickStore(tester, 'Main Store');
        await tester.enterText(find.widgetWithText(TextField, 'Name'), 'sugar');
        await settleSearch(tester);
        expect(find.text('Sugar 1kg'), findsOneWidget);

        await pickStore(tester, 'Branch');
        await settleSearch(tester);

        expect(inventory.searches.last.storeId, 's-2');
        expect(find.text('Sugar 5kg'), findsOneWidget);
        expect(find.text('Sugar 1kg'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });

    testWidgets('no warehouse workflow is exposed in the sale dialog', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = _FakePosInventory()
        ..stores = [store('s-1', 'Main Store')];

      await tester.runAsync(() async {
        await tester.pumpWidget(
          host(sales: _FakeSales(), inventory: inventory),
        );
        await pumpFrames(tester);
        await openDialog(tester);
        await pumpFrames(tester, 5);

        expect(find.textContaining('arehouse'), findsNothing);
        expect(find.textContaining('picklist'), findsNothing);
        expect(find.textContaining('Picklist'), findsNothing);
      });
      expect(tester.takeException(), isNull);
    });
  });

  group('inventory-linked sale', () {
    testWidgets(
      'suggestion fills name/unit/price, locks them, keeps price editable, '
      'and the sale carries the real product id and stockStoreId',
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
        final inventory = _FakePosInventory()
          ..stores = [store('s-1', 'Main Store')]
          ..results['s-1'] = [
            match(sugar, storeId: 's-1', storeName: 'Main Store'),
          ];
        final sales = _FakeSales();

        await tester.runAsync(() async {
          await tester.pumpWidget(host(sales: sales, inventory: inventory));
          await pumpFrames(tester);
          await openDialog(tester);
          await pumpFrames(tester, 5);

          await pickStore(tester, 'Main Store');
          await tester.enterText(
            find.widgetWithText(TextField, 'Name'),
            'sugar',
          );
          await settleSearch(tester);

          // Suggestion row shows name, unit, catalogue price and stock —
          // never the purchase/cost price.
          expect(find.text('Sugar 1kg'), findsWidgets);
          expect(find.textContaining('kg ·'), findsWidgets);
          expect(find.textContaining('1,200.00 Br'), findsWidgets);
          expect(find.textContaining('12.5 kg in stock'), findsOneWidget);
          expect(find.textContaining('950.00 Br'), findsNothing);
          expect(find.textContaining('950'), findsNothing);

          await tester.tap(find.text('Sugar 1kg').last);
          await pumpFrames(tester, 3);

          // Name and unit lock to the catalogue values; price stays editable.
          final nameField = tester.widget<TextField>(
            find.widgetWithText(TextField, 'Name'),
          );
          final unitField = tester.widget<TextField>(
            find.widgetWithText(TextField, 'Unit'),
          );
          final priceField = tester.widget<TextField>(
            find.widgetWithText(TextField, 'Price (Br)'),
          );
          expect(nameField.readOnly, isTrue);
          expect(unitField.readOnly, isTrue);
          expect(priceField.readOnly, isFalse);
          expect(nameField.controller!.text, 'Sugar 1kg');
          expect(unitField.controller!.text, 'kg');
          // Catalogue price prefilled: 1200.00 Br -> 120000 minor units.
          expect(priceField.controller!.text, '1200.00');

          // Negotiate the price, then finish the sale.
          await tester.enterText(
            find.widgetWithText(TextField, 'Price (Br)'),
            '1150',
          );
          await tester.enterText(
            find.widgetWithText(TextField, 'Quantity'),
            '2',
          );
          await tester.pump();
          await completeSale(tester);
        });

        expect(sales.saved, hasLength(1));
        final item = sales.saved.single.items.single;
        expect(item.productId, 'p-1');
        expect(item.stockStoreId, 's-1');
        expect(item.productNameSnapshot, 'Sugar 1kg');
        // Negotiated price, not the catalogue default.
        expect(item.unitPriceSnapshotMinorUnits, 115000);
        expect(item.quantityText, '2 kg');
        expect(item.lineTotalMinorUnits, 230000);
      },
    );
  });

  group('manual sale', () {
    testWidgets('works with stores available but none selected: MANUAL id, no '
        'stockStoreId, free-text unit', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = _FakePosInventory()
        ..stores = [store('s-1', 'Main Store')];
      final sales = _FakeSales();

      await tester.runAsync(() async {
        await tester.pumpWidget(host(sales: sales, inventory: inventory));
        await pumpFrames(tester);
        await openDialog(tester);
        await pumpFrames(tester, 5);

        // No store picked, no suggestion tapped — a plain manual line.
        await tester.enterText(
          find.widgetWithText(TextField, 'Name'),
          'Loose candies',
        );
        await tester.enterText(find.widgetWithText(TextField, 'Quantity'), '3');
        await tester.enterText(find.widgetWithText(TextField, 'Unit'), 'pack');
        await tester.enterText(
          find.widgetWithText(TextField, 'Price (Br)'),
          '50',
        );
        await tester.pump();
        await completeSale(tester);
      });

      expect(sales.saved, hasLength(1));
      final item = sales.saved.single.items.single;
      expect(item.productId, 'MANUAL');
      expect(item.stockStoreId, isNull);
      expect(item.quantityText, '3 pack');
    });

    testWidgets(
      'a preserved inventory-conflicted sale is not shown as a failed sale',
      (tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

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
              onSaleCompleted: () => completionCount++,
            ),
          );
          await pumpFrames(tester);
          await openDialog(tester);
          await pumpFrames(tester, 3);

          await tester.enterText(
            find.widgetWithText(TextField, 'Name'),
            'Loose candies',
          );
          await tester.enterText(
            find.widgetWithText(TextField, 'Quantity'),
            '2',
          );
          await tester.enterText(
            find.widgetWithText(TextField, 'Unit'),
            'pack',
          );
          await tester.enterText(
            find.widgetWithText(TextField, 'Price (Br)'),
            '50',
          );
          await tester.pump();
          await completeSale(tester);
        });

        expect(sales.saved, isEmpty);
        expect(completionCount, 1);
        expect(
          find.textContaining(
            'Sale R-0001 was recorded, but its stock deduction needs owner review.',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Failed to save sale'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('works when no direct-deduction store exists at all', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final inventory = _FakePosInventory()..stores = [];
      final sales = _FakeSales();

      await tester.runAsync(() async {
        await tester.pumpWidget(host(sales: sales, inventory: inventory));
        await pumpFrames(tester);
        await openDialog(tester);
        await pumpFrames(tester, 5);

        expect(find.text('No stores — manual sales only'), findsOneWidget);

        await tester.enterText(
          find.widgetWithText(TextField, 'Name'),
          'Misc charge',
        );
        await tester.enterText(find.widgetWithText(TextField, 'Quantity'), '1');
        await tester.enterText(find.widgetWithText(TextField, 'Unit'), 'piece');
        await tester.enterText(
          find.widgetWithText(TextField, 'Price (Br)'),
          '25',
        );
        await tester.pump();
        await completeSale(tester);
      });

      expect(sales.saved, hasLength(1));
      final item = sales.saved.single.items.single;
      expect(item.productId, 'MANUAL');
      expect(item.stockStoreId, isNull);
      expect(item.quantityText, '1 piece');
    });

    testWidgets('the four old unit choices are gone; units are free text', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await tester.pumpWidget(host(sales: _FakeSales()));
        await pumpFrames(tester);
        await openDialog(tester);
        await pumpFrames(tester);

        for (final old in ['Karton', 'Kuntal', 'Derzen', 'Fre']) {
          expect(find.text(old), findsNothing, reason: '$old still offered');
        }
        // Unit is an editable text field, not a dropdown.
        final unitField = tester.widget<TextField>(
          find.widgetWithText(TextField, 'Unit'),
        );
        expect(unitField.readOnly, isFalse);
        expect(unitField.controller!.text, isEmpty);
      });
      expect(tester.takeException(), isNull);
    });
  });
}

class _FakePosInventory implements PosInventoryRepository {
  List<PosSellableStore> stores = [];
  Object? storeError;
  Object? searchError;
  final Map<String, List<PosInventoryProductMatch>> results = {};
  final List<({String storeId, String query})> searches = [];

  @override
  Future<List<PosSellableStore>> getSellableStores() async {
    if (storeError != null) throw storeError!;
    return stores;
  }

  @override
  Future<List<PosInventoryProductMatch>> searchProducts({
    required String storeId,
    required String query,
    int limit = 20,
  }) async {
    searches.add((storeId: storeId, query: query));
    if (searchError != null) throw searchError!;
    return results[storeId] ?? const [];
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
