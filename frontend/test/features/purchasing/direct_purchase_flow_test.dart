import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import 'package:wholesale_pos_app/features/purchasing/direct_purchase_flow.dart';
import 'package:wholesale_pos_app/features/purchasing/payment_review_screen.dart';
import 'package:wholesale_pos_app/features/purchasing/purchase_items_screen.dart';
import 'package:wholesale_pos_app/features/purchasing/select_store_screen.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void phoneScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  /// Hub page that pushes the flow exactly like PurchasingScreen does, so
  /// the final maybePop has somewhere to land.
  Widget hub({
    required _FakeDirectPurchaseRepository repo,
    List<Store>? stores,
  }) =>
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => DirectPurchaseFlow(
                    products: [_product('p1', 'Flour 25kg', unit: 'Bag')],
                    stores: stores ??
                        [_store('s1', 'Main Store'), _store('s2', 'Branch')],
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
  }) async {
    await tester.pumpWidget(hub(repo: repo, stores: stores));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open purchase'));
    await tester.pumpAndSettle();
  }

  /// Fills the single draft row: pick the product, enter qty + price.
  Future<void> fillRow(WidgetTester tester) async {
    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour 25kg'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '2');
    await tester.enterText(fields.at(1), '10.50');
    await tester.pumpAndSettle();
  }

  testWidgets('walks all three steps and posts the purchase', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    // Step 1: items.
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
    await fillRow(tester);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();

    // Step 2: store selection — no Next button exists until a store is
    // picked, so progression without a valid store is impossible.
    expect(find.byType(SelectStoreScreen), findsOneWidget);
    expect(find.text('Main Store'), findsOneWidget);
    expect(find.text('Branch'), findsOneWidget);
    expect(find.text('Next'), findsNothing);

    await tester.tap(find.text('Main Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();

    // Step 3: review + payment.
    expect(find.byType(PaymentReviewScreen), findsOneWidget);
    expect(find.text('Flour 25kg'), findsOneWidget);
    expect(find.text('Main Store'), findsWidgets);
    expect(find.text('21.00 Br'), findsWidgets); // line total + grand total

    // No payment method yet — confirm must not post.
    await tester.tap(find.text('Confirm Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);

    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm Purchase'));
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
    // Successful confirm pops the whole flow back to the hub.
    expect(find.byType(DirectPurchaseFlow), findsNothing);
    expect(find.text('Open purchase'), findsOneWidget);
    // The durable intent is dropped only AFTER the success result was
    // delivered to the caller — acknowledgment ordering, not before.
    expect(repo.discarded, [repo.calls.single.purchaseId]);
  });

  testWidgets('draft survives back navigation between steps', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    await fillRow(tester);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectStoreScreen), findsOneWidget);

    // Back to items: row values are still there.
    await tester.tap(find.byIcon(CupertinoIcons.back));
    await tester.pumpAndSettle();
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
    final rows = tester
        .state<PurchaseItemsScreenState>(find.byType(PurchaseItemsScreen))
        .rows;
    expect(rows.single.productId, 'p1');
    expect(rows.single.quantity.text, '2');
    expect(rows.single.price.text, '10.50');
  });

  testWidgets('review blocks confirm on an invalid row', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    // Pick a product but leave price empty -> invalid row.
    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour 25kg'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '2');
    await tester.pumpAndSettle();

    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Main Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();
    // Button shows the blocking reason instead of posting.
    expect(find.text('Enter a valid unit price.'), findsOneWidget);
    await tester.tap(find.text('Enter a valid unit price.'));
    await tester.pumpAndSettle();
    expect(repo.calls, isEmpty);
  });

  testWidgets('a failed confirm retry reuses the same idempotency key',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    await fillRow(tester);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Main Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();

    repo.failOnce = true;
    await tester.tap(find.text('Confirm Purchase'));
    await tester.pumpAndSettle();
    // The post failed: still on the review screen with an error, not popped.
    expect(find.byType(PaymentReviewScreen), findsOneWidget);
    expect(repo.calls, hasLength(1));

    await tester.tap(find.text('Confirm Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, hasLength(2));
    expect(repo.calls[0].purchaseId, isNotNull);
    expect(
      repo.calls[1].purchaseId,
      repo.calls[0].purchaseId,
      reason: 'retry of the same draft must reuse the idempotency key',
    );
    expect(find.byType(DirectPurchaseFlow), findsNothing);
  });

  testWidgets('payment method survives back-navigation from review',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo);

    await fillRow(tester);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Main Store'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.byType(PaymentReviewScreen), findsOneWidget);

    // Choose BANK, then navigate back — the store step already popped
    // itself on Next, so back lands on the items step; walking forward
    // again rebuilds BOTH the store and review screens.
    await tester.tap(find.text('Bank'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(CupertinoIcons.back));
    await tester.pumpAndSettle();
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.byType(SelectStoreScreen), findsOneWidget);
    // The store is still preselected from the draft — straight to Next.
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.byType(PaymentReviewScreen), findsOneWidget);

    // Confirm WITHOUT re-selecting a method: the restored BANK selection
    // must be what posts.
    await tester.tap(find.text('Confirm Purchase'));
    await tester.pumpAndSettle();
    expect(repo.calls, hasLength(1));
    expect(repo.calls.single.paymentMethod, 'BANK');
  });

  testWidgets('failed recovery shows a blocking error; retry recovers',
      (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository()
      ..recoveryError = StateError('corrupt intent store');
    await pump(tester, repo);

    // The items step is replaced by a visible, blocking error — a new
    // purchase must never be confirmed while pending state is unknown.
    expect(find.textContaining('Could not check for unfinished purchases'),
        findsOneWidget);
    expect(find.byType(PurchaseItemsScreen), findsNothing);
    expect(repo.calls, isEmpty);

    // Retry while still failing stays on the error screen.
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not check for unfinished purchases'),
        findsOneWidget);
    expect(find.byType(PurchaseItemsScreen), findsNothing);

    // Once the store reads again, retry reveals the normal flow.
    repo.recoveryError = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
    expect(find.textContaining('Could not check'), findsNothing);
  });

  testWidgets('empty store list shows an empty state', (tester) async {
    phoneScreen(tester);
    final repo = _FakeDirectPurchaseRepository();
    await pump(tester, repo, stores: const []);

    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('No stores yet'), findsOneWidget);
    expect(find.text('Next'), findsNothing);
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

    // The recovery prompt appears over the items step.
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
    // The flow itself is still usable — the cashier can start a new draft.
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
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
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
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
    expect(find.byType(PurchaseItemsScreen), findsOneWidget);
    // The intent is dropped only after the acknowledgment was delivered.
    expect(repo.discarded, ['dp-done']);
  });
}
