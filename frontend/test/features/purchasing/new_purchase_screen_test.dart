import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/purchasing/new_purchase_screen.dart';

final _now = DateTime(2026, 1, 1);

Product _product(String id, String name, {String unit = 'Pc'}) => Product(
      id: id,
      name: name,
      code: '',
      unit: unit,
      sellingPriceMinorUnits: 1000,
      boughtPriceMinorUnits: 600,
      createdAt: _now,
      updatedAt: _now,
    );

Store _store(String id, String name) => Store(
      id: id,
      name: name,
      createdAt: _now,
      updatedAt: _now,
    );

/// Records createPurchase calls; returns a fixed purchase for reads.
class _FakeDirectPurchaseRepository implements DirectPurchaseRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final List<
    ({
      String storeId,
      String paymentMethod,
      List<DirectPurchaseLineInput> lines,
      String? notes,
      String? purchaseId,
      String userId,
    })
  >
  calls = [];

  /// When true the next createPurchase records the call then throws,
  /// simulating a failed post the cashier retries.
  bool failOnce = false;

  /// What recoverPendingPurchases reports — set to simulate a restart
  /// with durable intents left behind.
  DirectPurchaseRecovery recovery = const DirectPurchaseRecovery();

  /// When non-null, recoverPendingPurchases throws it — simulates a
  /// corrupt/unreadable durable-intent store.
  Object? recoveryError;
  final List<String> discarded = [];

  /// Last-purchase cost per smallest unit (cost_mm) by product id; a
  /// missing key means "no purchase history".
  final Map<String, int?> lastUnitCosts = {};
  final List<String> lastCostCalls = [];

  @override
  Future<DirectPurchase> createPurchase({
    required String storeId,
    required String paymentMethod,
    required List<DirectPurchaseLineInput> lines,
    String? notes,
    String? purchaseId,
    required String userId,
  }) async {
    calls.add((
      storeId: storeId,
      paymentMethod: paymentMethod,
      lines: List.unmodifiable(lines),
      notes: notes,
      purchaseId: purchaseId,
      userId: userId,
    ));
    if (failOnce) {
      failOnce = false;
      throw StateError('post failed');
    }
    return DirectPurchase(
      id: purchaseId ?? 'generated',
      storeId: storeId,
      paymentMethod: paymentMethod,
      status: 'POSTED',
      purchasedBy: userId,
      purchasedAt: _now,
      createdAt: _now,
      lines: [
        for (final l in lines)
          DirectPurchaseLine(
            id: 'l-${l.productId}',
            purchaseId: purchaseId ?? 'generated',
            lineNo: 1,
            productId: l.productId,
            productName: 'Snap',
            unit: 'Pc',
            quantityMilliunits: l.quantityMilliunits,
            unitCostMinorUnits: l.unitCostMinorUnits,
          ),
      ],
    );
  }

  @override
  Future<DirectPurchaseRecovery> recoverPendingPurchases() async {
    final error = recoveryError;
    if (error != null) throw error;
    return recovery;
  }

  @override
  Future<void> discardPendingPurchase(String purchaseId) async {
    discarded.add(purchaseId);
  }

  @override
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async =>
      const [];

  @override
  Future<DirectPurchase?> getPurchase(String id) async => null;

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(
    String purchaseId,
  ) async =>
      const [];

  @override
  Future<int?> lastUnitCostPerSmallestUnitMm(String productId) async {
    lastCostCalls.add(productId);
    return lastUnitCosts[productId];
  }

  @override
  Future<DirectPurchase> editPurchase({
    required String purchaseId,
    required List<DirectPurchaseLineInput> lines,
    String? storeId,
    String? notes,
    required int expectedEditCount,
    required String userId,
  }) async => throw UnimplementedError();

  @override
  Future<List<PurchaseRevision>> getPurchaseRevisions(
    String purchaseId,
  ) async => const [];
}

class _FakeProducts implements ProductRepository {
  _FakeProducts(this.items);
  final List<Product> items;

  @override
  Future<List<Product>> getAllActive() async =>
      items.where((p) => p.isActive).toList();
  @override
  Future<List<Product>> getAllInactive() async =>
      items.where((p) => !p.isActive).toList();
  @override
  Future<Product?> getById(String id) async {
    for (final p in items) {
      if (p.id == id) return p;
    }
    return null;
  }

  @override
  Future<void> save(Product product) async {}
  @override
  Future<void> update(Product product, {String? actorUserId}) async {}
  @override
  Future<void> deactivate(String id) async {}
  @override
  Future<void> reactivate(String id) async {}

  @override
  Future<String> ensureCode(String id) async {
    final p = items.firstWhere((p) => p.id == id);
    if (p.code.isNotEmpty) return p.code;
    return const Uuid().v4();
  }

  @override
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async =>
      throw UnimplementedError();

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async =>
      throw UnimplementedError();
}

class _FakeInventory implements InventoryRepository {
  @override
  Future<void> renameStore(String id, String name) async {}

  _FakeInventory({required this.stores});
  final List<Store> stores;

  @override
  Future<List<Store>> getStores() async => List.of(stores);
  @override
  Future<void> createStore(String name) async {}
  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {}
  @override
  Future<void> setStoreAutoPicklist(String id, bool enabled) async {}
  @override
  Future<void> deleteStore(String id) async {}
  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async => [];
  @override
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async =>
      (const <InventoryItem>[], null);
  @override
  Future<void> createProductWithStock({
    required Product product,
    required String storeId,
    required int onHandMilliunits,
    required int reorderMilliunits,
  }) async {}
  @override
  Future<void> createProductWithStockMulti({
    required Product product,
    required List<MultiStoreStock> storeStocks,
  }) async {}
  @override
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async =>
      throw UnimplementedError();
  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async =>
      throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void phoneScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  /// Hub page that pushes the form exactly like PurchasedScreen does, so
  /// the final pop has somewhere to land.
  Widget hub({
    required _FakeDirectPurchaseRepository repo,
    List<Store>? stores,
    List<Product>? products,
  }) =>
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => NewPurchaseScreen(
                    productRepository:
                        _FakeProducts(products ?? [_product('p1', 'Flour 25kg', unit: 'Bag')]),
                    inventoryRepository: _FakeInventory(
                      stores: stores ??
                          [_store('s1', 'Main Store'), _store('s2', 'Branch')],
                    ),
                    repository: repo,
                    userId: 'u1',
                  ),
                ),
              ),
              child: const Text('Open purchase'),
            ),
          ),
        ),
      );

  Future<void> pump(
    WidgetTester tester,
    _FakeDirectPurchaseRepository repo, {
    List<Store>? stores,
    List<Product>? products,
  }) async {
    await tester.pumpWidget(hub(repo: repo, stores: stores, products: products));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open purchase'));
    await tester.pumpAndSettle();
  }

  /// Types into the search row at the bottom of the items table and taps the
  /// match, exactly like the POS.
  Future<void> addItem(WidgetTester tester, String name) async {
    await tester.enterText(
      find.descendant(
        of: find.byKey(const Key('purchase_search')),
        matching: find.byType(TextField),
      ),
      name,
    );
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('item_search_result_0')));
    await tester.pumpAndSettle();
  }

  /// Phone redesign (Dec 2026): a picked line is filled in a sheet that opens
  /// by itself. 0 is the quantity, 1 the price of the open line.
  /// On a computer both stay in the row, after the notes field.
  Finder lineField(int i) {
    final sheet = find.byType(KitDialog);
    return sheet.evaluate().isEmpty
        ? find.byType(TextField).at(1 + i)
        : find
              .descendant(of: sheet, matching: find.byType(TextField))
              .at(i);
  }

  Future<void> closeLine(WidgetTester tester, {String how = 'Done'}) async {
    if (find.byType(KitDialog).evaluate().isEmpty) return;
    await tester.tap(find.text(how));
    await tester.pumpAndSettle();
  }

  Future<void> openLine(WidgetTester tester, int i) async {
    await tester.tap(find.byType(PhoneLine).at(i));
    await tester.pumpAndSettle();
  }

  /// Picks the product, enters qty + price and picks the store —
  /// everything the Post button needs. Payment method is no longer asked;
  /// every purchase posts as CASH.
  Future<void> fillForm(WidgetTester tester, {String store = 'Main Store'}) async {
    await addItem(tester, 'Flour 25kg');
    await tester.enterText(lineField(0), '2');
    await tester.enterText(lineField(1), '10.50');
    await tester.pumpAndSettle();
    await closeLine(tester);
    await tester.tap(find.text('Choose store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(store));
    await tester.pumpAndSettle();
  }

  testWidgets('single form posts the purchase and pops', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    expect(find.text('New purchase'), findsOneWidget);
    expect(find.text('Receiving store'), findsOneWidget);
    expect(find.text('Post purchase'), findsOneWidget);

    await fillForm(tester);
    await tester.tap(find.text('Post purchase'));
    await tester.pumpAndSettle();

    expect(repo.calls, hasLength(1));
    final call = repo.calls.single;
    expect(call.storeId, 's1');
    expect(call.paymentMethod, 'CASH');
    expect(call.userId, 'u1');
    expect(call.purchaseId, isNotNull);
    expect(call.lines, hasLength(1));
    expect(call.lines.single.productId, 'p1');
    expect(call.lines.single.quantityMilliunits, 2000);
    expect(call.lines.single.unitCostMinorUnits, 1050);
    // Successful post pops back to the hub.
    expect(find.byType(NewPurchaseScreen), findsNothing);
    expect(find.text('Open purchase'), findsOneWidget);
    // The durable intent is dropped only AFTER the success result was
    // delivered to the caller — acknowledgment ordering, not before.
    expect(repo.discarded, [repo.calls.single.purchaseId]);
  });

  testWidgets('post stays disabled until store and items are set',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    // Nothing filled: the button is disabled and a hint explains why.
    expect(find.text('Add at least one item.'), findsOneWidget);
    await tester.tap(find.text('Post purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);

    await fillForm(tester);
    // Store + items is everything the form asks for now — no payment
    // method step — and every purchase records as CASH.
    await tester.tap(find.text('Post purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, hasLength(1));
    expect(repo.calls.single.paymentMethod, 'CASH');
  });

  testWidgets('an invalid row blocks the post with its reason',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    // Pick a product but leave the price empty -> invalid row. The unit
    // price auto-fills from purchase history/bought price, so clear it
    // to reach the invalid state.
    await addItem(tester, 'Flour 25kg');
    await tester.enterText(lineField(0), '2');
    await tester.enterText(lineField(1), '');
    await tester.pumpAndSettle();
    await closeLine(tester);
    await tester.tap(find.text('Choose store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Main Store'));
    await tester.pumpAndSettle();

    expect(find.text('Enter a valid unit price.'), findsOneWidget);
    await tester.tap(find.text('Post purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);
  });

  testWidgets('a failed post retry reuses the same idempotency key',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    await fillForm(tester);

    repo.failOnce = true;
    await tester.tap(find.text('Post purchase'));
    await tester.pumpAndSettle();
    // The post failed: still on the form with an error, not popped.
    expect(find.byType(NewPurchaseScreen), findsOneWidget);
    expect(repo.calls, hasLength(1));

    await tester.tap(find.text('Post purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, hasLength(2));
    expect(repo.calls[0].purchaseId, isNotNull);
    expect(
      repo.calls[1].purchaseId,
      repo.calls[0].purchaseId,
      reason: 'retry of the same form must reuse the idempotency key',
    );
    expect(find.byType(NewPurchaseScreen), findsNothing);
  });

  testWidgets('failed recovery shows a blocking error; retry recovers',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository()
      ..recoveryError = StateError('corrupt intent store');
    await pump(tester, repo);

    // The form is replaced by a visible, blocking error — a new purchase
    // must never be confirmed while pending state is unknown.
    expect(find.textContaining('Could not check for unfinished purchases'),
        findsOneWidget);
    expect(find.byType(NewPurchaseScreen), findsOneWidget);
    expect(find.text('Post purchase'), findsNothing);
    expect(repo.calls, isEmpty);

    // Retry while still failing stays on the error screen.
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not check for unfinished purchases'),
        findsOneWidget);

    // Once the store reads again, retry reveals the normal form.
    repo.recoveryError = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('New purchase'), findsOneWidget);
    expect(find.textContaining('Could not check'), findsNothing);
  });

  testWidgets('empty store list shows an empty state', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo, stores: const []);

    expect(find.textContaining('No stores yet'), findsOneWidget);
    expect(find.text('Choose store'), findsNothing);
  });

  testWidgets(
      'restart recovery reposts an uncommitted intent under its original id',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    // Simulate a restart: a durable intent exists whose transaction never
    // committed (the app died before or during the first submit).
    repo.recovery = DirectPurchaseRecovery(
      pending: [
        PendingDirectPurchase(
          purchaseId: 'dp-pending-1',
          storeId: 's1',
          paymentMethod: 'CASH',
          userId: 'u1',
          createdAt: _now,
          lines: const [
            DirectPurchaseLineInput(
              productId: 'p1',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 1050,
            ),
          ],
        ),
      ],
    );
    await pump(tester, repo);

    // The recovery prompt appears over the form.
    expect(find.text('Unfinished purchase'), findsOneWidget);
    expect(find.text('Post now'), findsOneWidget);
    expect(find.text('Discard'), findsOneWidget);
    await tester.tap(find.text('Post now'));
    await tester.pumpAndSettle();

    // The repost reuses the ORIGINAL purchase id and stored payload —
    // never a freshly generated one.
    expect(repo.calls, hasLength(1));
    final call = repo.calls.single;
    expect(call.purchaseId, 'dp-pending-1');
    expect(call.storeId, 's1');
    expect(call.paymentMethod, 'CASH');
    expect(call.userId, 'u1');
    expect(call.lines.single.productId, 'p1');
    expect(call.lines.single.quantityMilliunits, 2000);
    expect(call.lines.single.unitCostMinorUnits, 1050);
    expect(repo.discarded, ['dp-pending-1']);
    expect(find.text('Purchase saved'), findsOneWidget);
    // The form itself is still usable — the cashier can start a new one.
    expect(find.text('New purchase'), findsOneWidget);
  });

  testWidgets('restart recovery discards an abandoned intent', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    repo.recovery = DirectPurchaseRecovery(
      pending: [
        PendingDirectPurchase(
          purchaseId: 'dp-abandoned',
          storeId: 's1',
          paymentMethod: 'BANK',
          userId: 'u1',
          createdAt: _now,
          lines: const [
            DirectPurchaseLineInput(
              productId: 'p1',
              quantityMilliunits: 1000,
              unitCostMinorUnits: 500,
            ),
          ],
        ),
      ],
    );
    await pump(tester, repo);

    expect(find.text('Unfinished purchase'), findsOneWidget);
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();

    expect(repo.calls, isEmpty);
    expect(repo.discarded, ['dp-abandoned']);
    expect(find.text('New purchase'), findsOneWidget);
  });

  testWidgets('restart recovery acknowledges an already-committed purchase',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    repo.recovery = DirectPurchaseRecovery(
      committed: [
        DirectPurchase(
          id: 'dp-done',
          storeId: 's1',
          paymentMethod: 'CASH',
          status: 'POSTED',
          purchasedBy: 'u1',
          purchasedAt: _now,
          createdAt: _now,
        ),
      ],
    );
    await pump(tester, repo);

    // Recognized as committed: acknowledged, never reposted, no prompt.
    expect(find.text('An earlier purchase was already recorded.'),
        findsOneWidget);
    expect(find.text('Unfinished purchase'), findsNothing);
    expect(repo.calls, isEmpty);
    expect(find.text('New purchase'), findsOneWidget);
    // The intent is dropped only after the acknowledgment was delivered.
    // The acknowledgment result card auto-closes, then the intent drops.
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(repo.discarded, ['dp-done']);
  });

  testWidgets('the desktop page is laid out like the POS', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    for (final head in ['No.', 'Item', 'Unit', 'Qty', 'Unit price', 'Total']) {
      expect(find.text(head), findsWidgets, reason: head);
    }
    await fillForm(tester);
    expect(find.text('Items total'), findsOneWidget);
    expect(find.text('21 Br'), findsOneWidget);

    await tester.tap(find.text('Clear purchase'));
    // The button spins while the question is open, so it never settles.
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Clear purchase').last);
    await tester.pumpAndSettle();
    expect(find.text('Flour 25kg'), findsNothing);
    expect(find.text('Add at least one item.'), findsWidgets);
    expect(repo.calls, isEmpty);
  });

  testWidgets('a purchase with a switched-off item can not be edited',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await tester.pumpWidget(
      MaterialApp(
        home: NewPurchaseScreen(
          productRepository: _FakeProducts([_product('p1', 'Flour 25kg')]),
          inventoryRepository:
              _FakeInventory(stores: [_store('s1', 'Main Store')]),
          repository: repo,
          userId: 'u1',
          editing: DirectPurchase(
            id: 'dp-1',
            storeId: 's1',
            paymentMethod: 'CASH',
            status: 'POSTED',
            purchasedBy: 'u1',
            purchasedAt: _now,
            createdAt: _now,
            lines: [
              for (final (i, id) in ['p1', 'gone'].indexed)
                DirectPurchaseLine(
                  id: 'l$i',
                  purchaseId: 'dp-1',
                  lineNo: i + 1,
                  productId: id,
                  productName: id == 'p1' ? 'Flour 25kg' : 'Old Rice',
                  unit: 'Pc',
                  quantityMilliunits: 1000,
                  unitCostMinorUnits: 600,
                ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Dropping the line silently would take its stock out on save.
    expect(find.textContaining('Old Rice is switched off'), findsOneWidget);
    expect(find.text('Save changes'), findsNothing);
  });

  group('unit price auto-fill', () {
    /// prod-carton: 1 Carton = 24 Pieces (factor 24000); bought price
    /// 1200.00 per Carton.
    Product cartonProduct() => Product(
          id: 'p-carton',
          name: 'Flour Carton',
          code: '',
          unit: 'Carton',
          packUnits: const [
            ProductPackUnit(unit: 'Piece', factorMilliunits: 24000),
          ],
          sellingPriceMinorUnits: 300000,
          boughtPriceMinorUnits: 120000,
          createdAt: _now,
          updatedAt: _now,
        );

    String priceText(WidgetTester tester) => tester
        .widget<TextField>(lineField(1))
        .controller!
        .text;

    Future<void> pickCarton(WidgetTester tester) async {
      await addItem(tester, 'Flour Carton');
    }

    Future<void> pickUnit(WidgetTester tester, String unit) async {
      await tester.tap(find.text(unit == 'Carton' ? 'Piece' : 'Carton'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(unit));
      await tester.pumpAndSettle();
    }

    testWidgets(
        'last purchase in Carton fills Carton and Piece prices from cost_mm',
        (tester) async {
      phoneScreen(tester);
      final repo = _FakeDirectPurchaseRepository()
        // 100.00 per Piece -> Carton(24) = 2400.00.
        ..lastUnitCosts['p-carton'] = 10000000;
      await pump(tester, repo, products: [cartonProduct()]);

      await pickCarton(tester);
      expect(repo.lastCostCalls, ['p-carton']);
      // Biggest unit (Carton) is the default billed unit.
      expect(priceText(tester), '2400');

      // Switching the billed unit re-fills while the price is untouched.
      await pickUnit(tester, 'Piece');
      expect(priceText(tester), '100');
      await pickUnit(tester, 'Carton');
      expect(priceText(tester), '2400');
    });

    testWidgets('no purchase history falls back to the bought price',
        (tester) async {
      phoneScreen(tester);
      final repo = _FakeDirectPurchaseRepository();
      await pump(tester, repo, products: [cartonProduct()]);

      await pickCarton(tester);
      // boughtPriceMinorUnits 120000 per Carton -> 50.00 per Piece.
      expect(priceText(tester), '1200');
      await pickUnit(tester, 'Piece');
      expect(priceText(tester), '50');
    });

    testWidgets('a typed price survives a unit change', (tester) async {
      phoneScreen(tester);
      final repo = _FakeDirectPurchaseRepository()
        ..lastUnitCosts['p-carton'] = 10000000;
      await pump(tester, repo, products: [cartonProduct()]);

      await pickCarton(tester);
      await tester.enterText(lineField(1), '77.77');
      await tester.pumpAndSettle();
      await pickUnit(tester, 'Piece');
      expect(priceText(tester), '77.77');
      await pickUnit(tester, 'Carton');
      expect(priceText(tester), '77.77');
    });

    testWidgets('adding the same product again keeps the first row as it is',
        (tester) async {
      phoneScreen(tester);
      final repo = _FakeDirectPurchaseRepository()
        ..lastUnitCosts['p-carton'] = 10000000;
      await pump(tester, repo, products: [cartonProduct()]);

      await pickCarton(tester);
      await tester.enterText(lineField(1), '88.88');
      await tester.pumpAndSettle();

      await closeLine(tester);

      // The second row takes the unit the first one does not use, with its
      // own price; the typed price of the first row survives.
      await addItem(tester, 'Flour Carton');
      expect(find.text('Piece'), findsOneWidget);
      expect(priceText(tester), '100');
      await closeLine(tester);
      expect(find.byType(PhoneLine), findsNWidgets(2));
      await openLine(tester, 0);
      expect(find.text('Carton'), findsOneWidget);
      expect(priceText(tester), '88.88');
    });

    testWidgets('a different product gets its own row and price',
        (tester) async {
      phoneScreen(tester);
      final repo = _FakeDirectPurchaseRepository()
        ..lastUnitCosts['p-carton'] = 10000000
        ..lastUnitCosts['p1'] = 5000000; // 50.00 per single unit
      await pump(
        tester,
        repo,
        products: [cartonProduct(), _product('p1', 'Sugar', unit: 'Kg')],
      );

      await pickCarton(tester);
      await tester.enterText(lineField(1), '77.77');
      await tester.pumpAndSettle();

      await closeLine(tester);
      await addItem(tester, 'Sugar');
      expect(repo.lastCostCalls, ['p-carton', 'p1']);
      await closeLine(tester);

      // Removing the first row leaves the new one with its own price.
      await openLine(tester, 0);
      await closeLine(tester, how: 'Remove');
      expect(find.textContaining('Flour Carton'), findsNothing);
      await openLine(tester, 0);
      expect(priceText(tester), '50');
    });

    testWidgets('restart recovery never auto-fills the form price',
        (tester) async {
      phoneScreen(tester);
      final repo = _FakeDirectPurchaseRepository()
        ..lastUnitCosts['p1'] = 5000000;
      repo.recovery = DirectPurchaseRecovery(
        pending: [
          PendingDirectPurchase(
            purchaseId: 'dp-pending-1',
            storeId: 's1',
            paymentMethod: 'CASH',
            userId: 'u1',
            createdAt: _now,
            lines: const [
              DirectPurchaseLineInput(
                productId: 'p1',
                quantityMilliunits: 2000,
                unitCostMinorUnits: 1050,
              ),
            ],
          ),
        ],
      );
      await pump(tester, repo);

      // Post the recovered intent, then confirm the form is untouched: no
      // row at all (only the note and the search field) — recovery reposts
      // the recorded payload, it never writes row state.
      await tester.tap(find.text('Post now'));
      await tester.pumpAndSettle();
      expect(repo.calls.single.lines.single.unitCostMinorUnits, 1050);
      expect(find.byType(TextField), findsNWidgets(2));
      expect(repo.lastCostCalls, isEmpty);
    });
  });
}
