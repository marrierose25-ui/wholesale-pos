import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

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
  Future<void> update(Product product) async {}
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
  _FakeInventory({required this.stores});
  final List<Store> stores;

  @override
  Future<List<Store>> getStores() async => List.of(stores);
  @override
  Future<void> createStore(String name) async {}
  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {}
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

  /// Picks the product, enters qty + price, picks the store and a payment
  /// method — everything the Post button needs.
  Future<void> fillForm(WidgetTester tester, {String store = 'Main Store'}) async {
    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour 25kg'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '2');
    await tester.enterText(fields.at(1), '10.50');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(store));
    await tester.pumpAndSettle();
  }

  testWidgets('single form posts the purchase and pops', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    expect(find.text('New Purchase'), findsOneWidget);
    expect(find.text('Receiving Store'), findsOneWidget);
    expect(find.text('Post Purchase'), findsOneWidget);

    await fillForm(tester);
    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Post Purchase'));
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

  testWidgets('post stays disabled until store, items and payment are set',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    // Nothing filled: the button is disabled and a hint explains why.
    expect(find.text('Add at least one item.'), findsOneWidget);
    await tester.tap(find.text('Post Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);

    await fillForm(tester);
    // Store + items but no payment method yet.
    expect(find.text('Pick a payment method.'), findsOneWidget);
    await tester.tap(find.text('Post Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);

    await tester.tap(find.text('Bank'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Post Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, hasLength(1));
    expect(repo.calls.single.paymentMethod, 'BANK');
  });

  testWidgets('an invalid row blocks the post with its reason',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    // Pick a product but leave the price empty -> invalid row.
    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour 25kg'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '2');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Select Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Main Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();

    expect(find.text('Enter a valid unit price.'), findsOneWidget);
    await tester.tap(find.text('Post Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);
  });

  testWidgets('a failed post retry reuses the same idempotency key',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    await fillForm(tester);
    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();

    repo.failOnce = true;
    await tester.tap(find.text('Post Purchase'));
    await tester.pumpAndSettle();
    // The post failed: still on the form with an error, not popped.
    expect(find.byType(NewPurchaseScreen), findsOneWidget);
    expect(repo.calls, hasLength(1));

    await tester.tap(find.text('Post Purchase'));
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
    expect(find.text('Post Purchase'), findsNothing);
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
    expect(find.text('New Purchase'), findsOneWidget);
    expect(find.textContaining('Could not check'), findsNothing);
  });

  testWidgets('empty store list shows an empty state', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo, stores: const []);

    expect(find.textContaining('No stores yet'), findsOneWidget);
    expect(find.text('Select Store'), findsNothing);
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
    expect(find.text('Purchase posted.'), findsOneWidget);
    // The form itself is still usable — the cashier can start a new one.
    expect(find.text('New Purchase'), findsOneWidget);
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
    expect(find.text('New Purchase'), findsOneWidget);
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
    expect(find.text('New Purchase'), findsOneWidget);
    // The intent is dropped only after the acknowledgment was delivered.
    expect(repo.discarded, ['dp-done']);
  });
}
