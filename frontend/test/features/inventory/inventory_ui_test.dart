import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/inventory/inventory_screen.dart';
import 'package:wholesale_pos_app/features/inventory/product_wizard.dart';
import 'package:wholesale_pos_app/features/inventory/stores_screen.dart';

/// In-memory [InventoryRepository] for widget tests: same contract the
/// SQLite and cloud implementations honour, minus persistence.
class FakeInventoryRepository implements InventoryRepository {
  @override
  Future<void> renameStore(String id, String name) async {}

  final List<Store> stores = [];
  final List<InventoryItem> items = [];
  int createCalls = 0;
  bool failCreate = false;
  Future<void>? createGate;
  Product? lastCreatedProduct;

  @override
  Future<List<Store>> getStores() async => List.of(stores);

  @override
  Future<void> createStore(String name) async {
    final now = DateTime.now();
    stores.add(
      Store(
        id: 'store-${stores.length + 1}',
        name: name.trim(),
        createdAt: now,
        updatedAt: now,
      ),
    );
  }

  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {
    final index = stores.indexWhere((store) => store.id == id);
    if (index < 0) throw Exception('Store not found.');
    final store = stores[index];
    stores[index] = Store(
      id: store.id,
      name: store.name,
      posDirectDeduction: enabled,
      autoPicklist: store.autoPicklist,
      deletedAt: store.deletedAt,
      createdAt: store.createdAt,
      updatedAt: DateTime.now(),
    );
  }

  @override
  Future<void> setStoreAutoPicklist(String id, bool enabled) async {
    final index = stores.indexWhere((store) => store.id == id);
    if (index < 0) throw Exception('Store not found.');
    final store = stores[index];
    stores[index] = Store(
      id: store.id,
      name: store.name,
      posDirectDeduction: store.posDirectDeduction,
      autoPicklist: enabled,
      deletedAt: store.deletedAt,
      createdAt: store.createdAt,
      updatedAt: DateTime.now(),
    );
  }

  @override
  Future<void> deleteStore(String id) async {
    stores.removeWhere((s) => s.id == id);
  }

  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async {
    return List.of(items);
  }

  @override
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async {
    // For the fake, ignore cursor and just return all items
    return (List.of(items), null);
  }

  @override
  Future<void> createProductWithStock({
    required Product product,
    required String storeId,
    required int onHandMilliunits,
    required int reorderMilliunits,
  }) async {
    createCalls++;
    lastCreatedProduct = product;
    if (createGate != null) await createGate;
    if (failCreate) throw Exception('duplicate product name');
    final now = DateTime.now();
    items.add(
      InventoryItem(
        product: Product(
          id: product.id,
          name: product.name,
          code: product.code,
          unit: product.unit,
          sellingPriceMinorUnits: product.sellingPriceMinorUnits,
          boughtPriceMinorUnits: product.boughtPriceMinorUnits,
          imageData: product.imageData,
          createdAt: now,
          updatedAt: now,
        ),
        stocks: [
          StoreStock(
            storeId: storeId,
            storeName: stores
                .firstWhere((s) => s.id == storeId, orElse: () => stores.first)
                .name,
            onHandMilliunits: onHandMilliunits,
            reorderMilliunits: reorderMilliunits,
          ),
        ],
      ),
    );
  }

  @override
  Future<void> createProductWithStockMulti({
    required Product product,
    required List<MultiStoreStock> storeStocks,
  }) async {
    for (final s in storeStocks) {
      await createProductWithStock(
        product: product,
        storeId: s.storeId,
        onHandMilliunits: s.onHandMilliunits,
        reorderMilliunits: s.reorderMilliunits,
      );
    }
  }

  @override
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async {
    final item = items.firstWhere((i) => i.product.id == productId);
    return InventoryItem(
      product: item.product,
      stocks: [
        for (final s in item.stocks)
          if (s.storeId == storeId)
            StoreStock(
              storeId: s.storeId,
              storeName: s.storeName,
              onHandMilliunits: s.onHandMilliunits + deltaMilliunits,
              reorderMilliunits: s.reorderMilliunits,
            )
          else
            s,
      ],
    );
  }

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async {
    return setOnHandThroughLedger(
      productId: productId,
      storeId: storeId,
      deltaMilliunits:
          newOnHandMilliunits -
          items
              .firstWhere((i) => i.product.id == productId)
              .stocks
              .firstWhere((s) => s.storeId == storeId)
              .onHandMilliunits,
      reason: reason,
      userId: userId,
    );
  }
}

Store _store(String id, String name) {
  final now = DateTime(2026, 1, 1);
  return Store(id: id, name: name, createdAt: now, updatedAt: now);
}

Product _product(String name, {String? imageData}) {
  final now = DateTime(2026, 1, 1);
  return Product(
    id: 'p-$name',
    name: name,
    code: '',
    unit: 'Kg',
    sellingPriceMinorUnits: 12000,
    boughtPriceMinorUnits: 8000,
    imageData: imageData,
    createdAt: now,
    updatedAt: now,
  );
}

InventoryItem _item(
  String name, {
  required int onHand,
  required int reorder,
  String? storeName = 'Main',
  String? imageData,
}) {
  return InventoryItem(
    product: _product(name, imageData: imageData),
    stocks: [
      StoreStock(
        storeId: 's1',
        storeName: storeName!,
        onHandMilliunits: onHand,
        reorderMilliunits: reorder,
      ),
    ],
  );
}

Widget _wrap(Widget child) => MaterialApp(home: child);

/// UI-02: answers each load from a queue so a test decides which answer is
/// slow. The first queued completer answers the first page request, etc.
class _QueuedInventoryRepository extends FakeInventoryRepository {
  final List<Completer<List<InventoryItem>>> answers = [];
  int calls = 0;

  @override
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async {
    final index = calls++;
    if (index < answers.length) {
      return (await answers[index].future, null);
    }
    return (List.of(items), null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('InventoryScreen', () {
    testWidgets('per-store stock includes the unit breakdown', (tester) async {
      final now = DateTime(2026);
      final product = Product(
        id: 'oil',
        name: 'Oil',
        code: '',
        unit: 'carton',
        packUnits: const [
          ProductPackUnit(unit: 'piece', factorMilliunits: 12000),
        ],
        sellingPriceMinorUnits: 100,
        boughtPriceMinorUnits: 60,
        createdAt: now,
        updatedAt: now,
      );
      final repo = FakeInventoryRepository()
        ..stores.addAll([_store('s1', 'Main'), _store('s2', 'Branch')])
        ..items.add(
          InventoryItem(
            product: product,
            stocks: [
              StoreStock(
                storeId: 's1',
                storeName: 'Main',
                onHandMilliunits: 240000,
                reorderMilliunits: 0,
              ),
              StoreStock(
                storeId: 's2',
                storeName: 'Branch',
                onHandMilliunits: 12000,
                reorderMilliunits: 0,
              ),
            ],
          ),
        );
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      expect(find.textContaining('Main 20 carton'), findsWidgets);
    });
    testWidgets('empty state with no stores offers store creation path', (
      tester,
    ) async {
      final repo = FakeInventoryRepository();
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      expect(find.text('Inventory'), findsOneWidget);
      expect(find.text('No items yet'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
      await tester.pumpAndSettle();
      expect(find.text('Stores'), findsOneWidget);
    });

    testWidgets('lists products with letter tiles, qty and status dots', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main Branch'))
        ..items.addAll([
          _item('Berbere', onHand: 8000, reorder: 2000), // healthy -> green
          _item('Teff', onHand: 500, reorder: 2000), // low -> red
          _item('Salt', onHand: 2000, reorder: 2000), // at reorder -> red
        ]);
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      expect(find.text('Berbere'), findsOneWidget);
      expect(find.text('Teff'), findsOneWidget);
      expect(find.text('Salt'), findsOneWidget);
      // Spec card: qty + unit and green list price.
      expect(find.text('8 Kg'), findsOneWidget);
      expect(find.textContaining('120'), findsNWidgets(3));
      // Green / red status dots (risk-first indicators).
      final colors = <Color>{};
      for (final c in tester.widgetList<Container>(find.byType(Container))) {
        final d = c.decoration;
        if (d is BoxDecoration && d.color != null) colors.add(d.color!);
      }
      for (final i in tester.widgetList<Icon>(find.byType(Icon))) {
        if (i.color != null) colors.add(i.color!);
      }
      for (final cb in tester.widgetList<ColoredBox>(find.byType(ColoredBox))) {
        colors.add(cb.color);
      }
      for (final t in tester.widgetList<Text>(find.byType(Text))) {
        if (t.style?.color != null) colors.add(t.style!.color!);
      }
      expect(colors, contains(AppDesign.amountAmber));
    });

    testWidgets('Others holds the items without a category', (tester) async {
      Product named(String id, String? category) => Product(
        id: id,
        name: id,
        code: id,
        unit: 'Kg',
        category: category,
        sellingPriceMinorUnits: 100,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main'))
        ..items.addAll([
          for (final p in [
            named('Berbere', 'Spice'),
            named('Rope', null),
            named('Nails', '  '),
          ])
            InventoryItem(product: p, stocks: const []),
        ]);
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      expect(find.text('Berbere'), findsOneWidget);
      await tester.tap(find.text('Others').first);
      await tester.pumpAndSettle();
      expect(find.text('Berbere'), findsNothing);
      expect(find.text('Rope'), findsOneWidget);
      expect(find.text('Nails'), findsOneWidget);
    });

    testWidgets('a refresh keeps the list on the screen while it reads', (
      tester,
    ) async {
      final repo = _QueuedInventoryRepository()
        ..stores.add(_store('s1', 'Main Branch'))
        ..items.add(_item('Teff', onHand: 5000, reorder: 0));
      final screen = GlobalKey<InventoryScreenState>();
      await tester.pumpWidget(
        _wrap(InventoryScreen(key: screen, repository: repo)),
      );
      await tester.pumpAndSettle();
      final calls = repo.calls;
      final answer = Completer<List<InventoryItem>>();
      while (repo.answers.length < calls) {
        repo.answers.add(Completer());
      }
      repo.answers.add(answer);
      screen.currentState!.refresh(silent: true).ignore();
      await tester.pump();
      expect(find.text('Teff'), findsOneWidget);
      answer.complete([_item('Teff', onHand: 9000, reorder: 0)]);
      await tester.pumpAndSettle();
      expect(find.text('9 Kg'), findsOneWidget);
    });

    testWidgets('store selector narrows the list', (tester) async {
      final repo = FakeInventoryRepository()
        ..stores.addAll([_store('s1', 'Main'), _store('s2', 'Branch')])
        ..items.add(_item('Berbere', onHand: 8000, reorder: 2000));
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      // The compact selector shows the current scope; stores live in its
      // anchored panel.
      expect(find.text('All stores'), findsOneWidget);
      final storeSelect = tester.widget<KitSelect<String>>(
        find.byType(KitSelect<String>),
      );
      expect([
        for (final o in storeSelect.options) o.label,
      ], containsAll(['Main', 'Branch']));
      storeSelect.onChanged?.call('s2');
      await tester.pumpAndSettle();
      // Filtered view still renders the shared item (fake returns it for
      // any store filter that has stock).
      expect(find.text('Berbere'), findsOneWidget);
      expect(find.text('Branch'), findsWidgets);
    });

    testWidgets('phone keeps search and a long store name on one row', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const long = 'መጋዘን ቁጥር 2 (ከአውቶቡስ ተራ አጠገብ)';
      final repo = FakeInventoryRepository()
        ..stores.addAll([_store('s1', 'Main'), _store('s2', long)])
        ..items.add(_item('Berbere', onHand: 8000, reorder: 2000));
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      final store = find.byKey(const Key('inventory_store_select'));
      expect(
        tester.getCenter(store).dy,
        tester.getCenter(find.byType(SearchBox)).dy,
      );
      await tester.tap(store);
      await tester.pumpAndSettle();
      // The menu shows the whole name, the box cuts it.
      expect(tester.widget<Text>(find.text(long)).maxLines, isNull);
      await tester.tap(find.text(long));
      await tester.pumpAndSettle();
      final box = tester.widget<Text>(find.text(long));
      expect((box.maxLines, box.overflow), (1, TextOverflow.ellipsis));
      expect(tester.takeException(), isNull);
    });

    testWidgets('phone row shows running number and full qty and SKU', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main'))
        ..items.add(
          _item('Berbere', onHand: 200000, reorder: 2000, imageData: null),
        );
      final item = InventoryItem(
        product: Product(
          id: 'p-long',
          name: 'Berbere Spice With A Long Name That Wraps',
          code: 'SKU-000123',
          unit: 'Kg',
          sellingPriceMinorUnits: 12000,
          boughtPriceMinorUnits: 8000,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 1),
        ),
        stocks: const [
          StoreStock(
            storeId: 's1',
            storeName: 'Main',
            onHandMilliunits: 200000,
            reorderMilliunits: 2000,
          ),
        ],
      );
      repo.items
        ..clear()
        ..add(item);
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      expect(find.text('1'), findsNWidgets(2)); // row number, and Others 1
      expect(find.text('200 Kg'), findsOneWidget);
      expect(find.text('SKU-000123 · Others'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('tapping a product card opens the item detail screen', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main'))
        ..items.add(_item('Berbere', onHand: 8000, reorder: 2000));
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Berbere'));
      await tester.pumpAndSettle();
      // Detail screen shows the spec segmented tabs.
      expect(find.text('General'), findsOneWidget);
      expect(find.text('Sold items'), findsOneWidget);
      // Cost-aware tabs are hidden when the active user lacks cost_profit.
      expect(find.text('Profit & loss'), findsNothing);
    });

    testWidgets('overflow menu offers Search, Inactive toggle and Categories', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main'))
        ..items.add(_item('Berbere', onHand: 8000, reorder: 2000));
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
      await tester.pumpAndSettle();
      expect(find.textContaining('inactive'), findsWidgets);
      expect(find.text('Manage categories'), findsWidgets);
    });

    testWidgets('overflow menu opens StoresScreen', (tester) async {
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo)));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.ellipsis));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stores'));
      await tester.pumpAndSettle();
      expect(find.text('Stores'), findsWidgets);
    });
  });

  group('StoresScreen', () {
    testWidgets('store screen provides back navigation to Inventory', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => StoresScreen(repository: repo),
                    ),
                  ),
                  child: const Text('Open stores'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open stores'));
      await tester.pumpAndSettle();
      expect(find.text('Stores'), findsOneWidget);
      expect(find.byTooltip('Back to Inventory'), findsOneWidget);
      await tester.tap(find.byTooltip('Back to Inventory'));
      await tester.pumpAndSettle();
      expect(find.text('Open stores'), findsOneWidget);
    });

    testWidgets('lists stores and creates a new one via dialog', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main Branch'));
      await tester.pumpWidget(
        _wrap(StoresScreen(repository: repo, onDataChanged: () {})),
      );
      await tester.pumpAndSettle();
      expect(find.text('Main Branch'), findsOneWidget);

      // Open the create dialog (FAB or app-bar action).
      await tester.tap(find.byIcon(CupertinoIcons.add).last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Warehouse');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(repo.stores.any((s) => s.name == 'Warehouse'), isTrue);
    });
  });

  group('ProductWizard', () {
    Future<void> openWizard(
      WidgetTester tester,
      FakeInventoryRepository repo,
    ) async {
      await tester.pumpWidget(
        _wrap(InventoryScreen(repository: repo, currentUser: _ownerUser())),
      );
      await tester.pumpAndSettle();
      // The top-bar "+ New item" pill opens the two-step wizard.
      await tester.tap(find.byKey(const Key('inventory_new_item')));
      await tester.pumpAndSettle();
      expect(find.text('Inventory Item'), findsOneWidget);
    }

    testWidgets('a slow press on a suggested unit picks it', (tester) async {
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await openWizard(tester, repo);
      final unit = find.byWidgetPredicate((w) =>
        w is TextField && w.decoration?.hintText == 'Enter unit type');
      await tester.ensureVisible(unit);
      await tester.enterText(unit, 'box');
      await tester.pumpAndSettle();
      final press = await tester.startGesture(
        tester.getCenter(find.text('Boxes').last),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 400));
      await press.up();
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(unit).controller!.text, 'Boxes');
    });

    for (final name in ['others', 'OTHERS']) {
      testWidgets('category $name is saved as Others', (tester) async {
        final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
        await openWizard(tester, repo);
        await _fillWizard(tester, repo);
        final category = find.byWidgetPredicate((w) =>
          w is TextField && w.decoration?.hintText == 'Leave empty for Others');
        await tester.ensureVisible(category);
        await tester.enterText(category, name);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Finish'));
        await tester.tap(find.text('Finish'));
        await tester.pumpAndSettle();
        expect(repo.lastCreatedProduct?.category, 'Others');
      });
    }

    testWidgets('deleting a category preserves workers price', (tester) async {
      final product = _product('Sugar').copyWith(
        category: 'Grains', workersPriceMinorUnits: 3000,
      );
      final repo = FakeInventoryRepository()
        ..stores.add(_store('s1', 'Main'))
        ..items.add(InventoryItem(product: product, stocks: const []));
      final products = _RecordingProductRepository();
      await tester.pumpWidget(_wrap(InventoryScreen(repository: repo,
        productRepository: products, currentUser: _ownerUser())));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(MoreMenu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Manage categories'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.trash));
      await tester.pumpAndSettle();
      expect(find.text('Products in this category move to "Others". Products and stock history are preserved.'), findsOneWidget);
      await tester.tap(find.text('Delete'));
      await tester.pumpAndSettle();
      expect(products.updates.single.product.category, 'Others');
      expect(products.updates.single.product.workersPriceMinorUnits, 3000);
    });
    testWidgets('step 1 requires name before advancing', (tester) async {
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await openWizard(tester, repo);
      // Step 1: leave name empty, tap Next.
      await tester.tap(find.text('Next'));
      await tester.pumpAndSettle();
      expect(find.text('Item name is required.'), findsOneWidget);
    });

    testWidgets("step 1 requires the workers' price, 0 is enough", (
      tester,
    ) async {
      final repo = FakeInventoryRepository();
      await openWizard(tester, repo);
      await _fillStep1(tester);
      Future<void> next(String workersPrice) async {
        await tester.enterText(find.byType(TextField).at(5), workersPrice);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Next'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
      }

      await next('');
      expect(
        find.text("Workers' price is required. Type 0 if there is none."),
        findsOneWidget,
      );
      expect(find.text('Previous'), findsNothing);
      await next('0');
      expect(find.text('Previous'), findsOneWidget);
    });

    testWidgets('step 2 reached after valid step 1; Previous returns', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await openWizard(tester, repo);
      await _fillStep1(tester);
      await tester.tap(find.text('Next'));
      await tester.pumpAndSettle();
      expect(find.text('Units'), findsOneWidget);
      expect(find.text('Added Quantities'), findsOneWidget);
      // Previous returns to step 1 with values preserved.
      await tester.tap(find.text('Previous'));
      await tester.pumpAndSettle();
      expect(find.text('Inventory Item'), findsOneWidget);
      expect(find.text('Berbere'), findsWidgets);
    });

    testWidgets('no-store state routes to store creation', (tester) async {
      final repo = FakeInventoryRepository(); // zero stores
      await openWizard(tester, repo);
      // Complete step 1 so the wizard reaches the stock step.
      await _fillStep1(tester);
      await tester.tap(find.text('Next'));
      await tester.pumpAndSettle();
      // With zero stores the step shows the create-store path, not a picker.
      expect(
        find.text(
          'No stores yet. Create one first — your product details are kept.',
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Create a store'));
      await tester.pumpAndSettle();
      // The inline dialog asks for a store name and saves through the repo.
      expect(find.text('New store'), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, 'Branch Office');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(repo.stores.any((s) => s.name == 'Branch Office'), isTrue);
    });

    testWidgets(
      'double-submit prevention: Finish tapped twice calls create once',
      (tester) async {
        final repo = FakeInventoryRepository()
          ..stores.add(_store('s1', 'Main'));
        // Slow the create so the second tap lands while _saving is true.
        final gate = Completer<void>();
        repo.createGate = gate.future;
        await openWizard(tester, repo);
        // Fill the wizard: step 1 fields, reorder, warehouse + on-hand.
        await _fillWizard(tester, repo);
        final finish = find.text('Finish');
        await tester.tap(finish);
        await tester.tap(finish, warnIfMissed: false);
        gate.complete();
        await tester.pumpAndSettle();
        expect(repo.createCalls, 1);
      },
    );

    testWidgets(
      'successful Finish closes only the wizard and keeps Inventory',
      (tester) async {
        final repo = FakeInventoryRepository()
          ..stores.add(_store('s1', 'Main'));
        await openWizard(tester, repo);
        await _fillWizard(tester, repo);
        await tester.tap(find.text('Finish'));
        await tester.pumpAndSettle();

        expect(repo.createCalls, 1);
        expect(find.byType(InventoryScreen), findsOneWidget);
        expect(find.text('Inventory'), findsOneWidget);
        expect(find.text('Berbere'), findsOneWidget);
      },
    );

    testWidgets('pack units entered on step 1 reach the created product', (
      tester,
    ) async {
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await openWizard(tester, repo);
      await _fillStep1(tester);
      // Add one smaller-unit row: 1 Kilograms = 1000 Grams. The workers'
      // price row pushes the button below the fold, so scroll to it first.
      await tester.ensureVisible(find.text('Add smaller unit'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add smaller unit'));
      await tester.pumpAndSettle();
      var fields = find.byType(TextField);
      // Step 1 fields: name, unit, bought, selling, discount, workers, then the pack
      // rows (unit name + factor).
      await tester.enterText(fields.at(6), 'Grams');
      await tester.enterText(fields.at(7), '1000');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Next'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Next'));
      await tester.pumpAndSettle();
      // Step 2: reorder quantity + warehouse on-hand, then Finish.
      fields = find.byType(TextField);
      await tester.enterText(fields.at(1), '2');
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Add Quantity of Warehouse'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add Quantity of Warehouse'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Select Warehouse'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Main').last);
      await tester.pumpAndSettle();
      fields = find.byType(TextField);
      await tester.enterText(fields.last, '10');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Finish'));
      await tester.pumpAndSettle();

      expect(repo.createCalls, 1);
      final packs = repo.lastCreatedProduct!.packUnits;
      expect(packs, hasLength(1));
      expect(packs.single.unit, 'Grams');
      expect(packs.single.factorMilliunits, 1000000);
    });

    testWidgets(
      'editing pieces-per-carton on a stocked product asks, then saves',
      (tester) async {
        final now = DateTime(2026, 1, 1);
        final product = Product(
          id: 'p-soap',
          name: 'Soap',
          code: 'SOAP',
          unit: 'Carton',
          packUnits: const [
            ProductPackUnit(unit: 'Piece', factorMilliunits: 12000),
          ],
          sellingPriceMinorUnits: 12000,
          boughtPriceMinorUnits: 8000,
          isActive: true,
          createdAt: now,
          updatedAt: now,
        );
        final repo = FakeInventoryRepository()
          ..stores.add(_store('s1', 'Main'))
          ..items.add(
            InventoryItem(
              product: product,
              stocks: const [
                StoreStock(
                  storeId: 's1',
                  storeName: 'Main',
                  onHandMilliunits: 24000,
                  reorderMilliunits: 0,
                ),
              ],
            ),
          );
        final products = _RecordingProductRepository();
        await tester.pumpWidget(
          _wrap(
            ProductWizard(
              repository: repo,
              stores: repo.stores,
              existingProduct: product,
              productRepository: products,
              actorUserId: 'owner-1',
              currentUser: _ownerUser(),
              onFinished: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        // Step 1: change 12 Piece per Carton to 24.
        final factorField = find.byWidgetPredicate(
          (w) => w is TextField && w.controller?.text == '12',
        );
        expect(factorField, findsOneWidget);
        await tester.enterText(factorField, '24');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Finish'));
        await _settleBriefly(tester);

        expect(find.text('Change unit sizes?'), findsOneWidget);
        expect(find.textContaining('Main: 2 Carton'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await _settleBriefly(tester);
        expect(products.updates, isEmpty);

        await tester.tap(find.text('Finish'));
        await _settleBriefly(tester);
        await tester.tap(find.text('Change unit sizes'));
        await _settleBriefly(tester);
        expect(products.updates, hasLength(1));
        expect(
          products.updates.single.product.packUnits.single.factorMilliunits,
          24000,
        );
        expect(products.updates.single.actor, 'owner-1');
      },
    );

    testWidgets(
      'staff without cost_profit cannot see or change the bought price',
      (tester) async {
        final now = DateTime(2026, 1, 1);
        final product = Product(
          id: 'p-soap',
          name: 'Soap',
          code: 'SOAP',
          unit: 'Carton',
          sellingPriceMinorUnits: 12000,
          boughtPriceMinorUnits: 8000,
          isActive: true,
          createdAt: now,
          updatedAt: now,
        );
        final repo = FakeInventoryRepository()
          ..stores.add(_store('s1', 'Main'))
          ..items.add(
            InventoryItem(
              product: product,
              stocks: const [
                StoreStock(
                  storeId: 's1',
                  storeName: 'Main',
                  onHandMilliunits: 0,
                  reorderMilliunits: 0,
                ),
              ],
            ),
          );
        final products = _RecordingProductRepository();
        final staff = User(
          id: 'u-staff',
          username: 'staff',
          passwordHash: 'h',
          salt: 's',
          role: 'CASHIER',
          permissions: const ['pos', 'inventory'],
        );
        await tester.pumpWidget(
          _wrap(
            ProductWizard(
              repository: repo,
              stores: repo.stores,
              existingProduct: product,
              productRepository: products,
              currentUser: staff,
              onFinished: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // The bought-price field is hidden; selling price remains.
        expect(find.text('Bought Price *'), findsNothing);
        expect(find.text('Selling Price *'), findsOneWidget);

        // Rename the product and finish — the bought price survives.
        await tester.enterText(find.byType(TextField).first, 'Soap Bar');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Finish'));
        await _settleBriefly(tester);

        expect(products.updates, hasLength(1));
        final saved = products.updates.single.product;
        expect(saved.name, 'Soap Bar');
        expect(saved.boughtPriceMinorUnits, 8000);
      },
    );

    testWidgets('image picker cancellation keeps image optional', (
      tester,
    ) async {
      // Mock the image_picker platform channel: pickImage returns null
      // (user cancelled), which must leave the wizard usable.
      const channel = MethodChannel('plugins.flutter.io/image_picker');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'pickImage') return null;
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });
      final repo = FakeInventoryRepository()..stores.add(_store('s1', 'Main'));
      await openWizard(tester, repo);
      // Tap Upload Image; cancellation must not break the step.
      await tester.tap(find.text('Upload Image'));
      await tester.pumpAndSettle();
      expect(find.text('Product Name *'), findsOneWidget);
    });
  });

  testWidgets('a slow earlier load never overwrites a newer one (UI-02)', (
    tester,
  ) async {
    final repo = _QueuedInventoryRepository()..stores.add(_store('s1', 'Main'));
    final slow = Completer<List<InventoryItem>>();
    final fast = Completer<List<InventoryItem>>();
    final initial = Completer<List<InventoryItem>>()..complete([]);
    repo.answers.addAll([initial, slow, fast]);
    final key = GlobalKey<InventoryScreenState>();
    await tester.pumpWidget(_wrap(InventoryScreen(key: key, repository: repo)));
    await tester.pumpAndSettle();

    final first = key.currentState!.refresh(silent: true);
    final second = key.currentState!.refresh(silent: true);
    fast.complete([_item('Newer', onHand: 1000, reorder: 0)]);
    await tester.pump();
    slow.complete([_item('Older', onHand: 1000, reorder: 0)]);
    await first;
    await second;
    await tester.pumpAndSettle();

    expect(find.text('Newer'), findsOneWidget);
    expect(find.text('Older'), findsNothing);
  });
}

/// Fills wizard step 1: name, unit, bought + selling + workers' price.
Future<void> _fillStep1(WidgetTester tester) async {
  var fields = find.byType(TextField);
  await tester.enterText(fields.at(0), 'Berbere');
  await tester.enterText(fields.at(1), 'Kilograms');
  await tester.enterText(fields.at(2), '80');
  await tester.enterText(fields.at(3), '120');
  await tester.enterText(fields.at(5), '0');
  await tester.pumpAndSettle();
}

/// Drives the two-step wizard with valid input: step 1 fields, reorder
/// quantity, then one warehouse row with on-hand stock.
Future<void> _fillWizard(
  WidgetTester tester,
  FakeInventoryRepository repo,
) async {
  await _fillStep1(tester);
  await tester.tap(find.text('Next'));
  await tester.pumpAndSettle();

  // Step 2 "Units": Additional Information is expanded by default.
  // Fields: SKU (auto), Reorder Quantity, Category.
  var fields = find.byType(TextField);
  await tester.enterText(fields.at(1), '2');
  await tester.pumpAndSettle();

  // Added Quantities: append a row, pick the 'Main' warehouse, enter on-hand.
  await tester.tap(find.text('Add Quantity of Warehouse'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Select Warehouse'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Main').last);
  await tester.pumpAndSettle();
  fields = find.byType(TextField);
  await tester.enterText(fields.last, '10');
  await tester.pumpAndSettle();
}

/// An owner sees every cost field, including the wizard's bought price.
User _ownerUser() => User(
  id: 'owner-1',
  username: 'owner',
  passwordHash: 'h',
  salt: 's',
  role: 'OWNER',
  permissions: const [],
);

/// Records product updates from the wizard's edit path.
class _RecordingProductRepository implements ProductRepository {
  final List<({Product product, String? actor})> updates = [];

  @override
  Future<void> update(Product product, {String? actorUserId}) async {
    updates.add((product: product, actor: actorUserId));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Pumps a few frames without waiting for every animation to stop: the
/// wizard shows a progress spinner while it saves.
Future<void> _settleBriefly(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
