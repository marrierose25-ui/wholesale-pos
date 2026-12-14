import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';

// ---------------------------------------------------------------------------
// Fakes (subset of purchasing_ui_test.dart, extended with getPurchases)
// ---------------------------------------------------------------------------

class FakeDirectPurchases implements DirectPurchaseRepository {
  int creates = 0;
  final List<DirectPurchase> items = [];
  final List<int> requestedOffsets = [];

  @override
  Future<DirectPurchase> createPurchase({
    required String storeId,
    required String paymentMethod,
    required List<DirectPurchaseLineInput> lines,
    String? notes,
    String? purchaseId,
    required String userId,
  }) async {
    creates++;
    final purchase = DirectPurchase(
      id: purchaseId ?? 'dp-new',
      storeId: storeId,
      paymentMethod: paymentMethod,
      status: 'POSTED',
      purchasedBy: userId,
      purchasedAt: DateTime(2026, 1, 6),
      createdAt: DateTime(2026, 1, 6),
      lines: [
        for (var i = 0; i < lines.length; i++)
          DirectPurchaseLine(
            id: 'dpl-$i',
            purchaseId: purchaseId ?? 'dp-new',
            lineNo: i + 1,
            productId: lines[i].productId,
            productName: lines[i].productId, // fallback, test will set properly
            unit: 'Pc',
            quantityMilliunits: lines[i].quantityMilliunits,
            unitCostMinorUnits: lines[i].unitCostMinorUnits,
          ),
      ],
    );
    items.add(purchase);
    return purchase;
  }

  @override
  Future<DirectPurchaseRecovery> recoverPendingPurchases() async =>
      const DirectPurchaseRecovery();

  @override
  Future<void> discardPendingPurchase(String purchaseId) async {}

  @override
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async {
    requestedOffsets.add(offset);
    return items
        .where((p) => storeId == null || p.storeId == storeId)
        .skip(offset)
        .take(limit)
        .toList();
  }

  @override
  Future<DirectPurchase?> getPurchase(String id) async =>
      items.isEmpty ? null : items.first;

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(String purchaseId) async =>
      const [];

  @override
  Future<int?> lastUnitCostPerSmallestUnitMm(String productId) async => null;
}

class FakeProducts implements ProductRepository {
  FakeProducts(this.items);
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
  }) async => InventoryItem(
    product: Product(
      id: productId,
      name: '',
      code: '',
      unit: '',
      sellingPriceMinorUnits: 0,
      boughtPriceMinorUnits: 0,
      imageData: null,
      createdAt: DateTime(2026, 1, 1),
      updatedAt: DateTime(2026, 1, 1),
    ),
    stocks: [
      StoreStock(
        storeId: storeId,
        storeName: '',
        onHandMilliunits: deltaMilliunits,
        reorderMilliunits: 0,
      ),
    ],
  );

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async => setOnHandThroughLedger(
    productId: productId,
    storeId: storeId,
    deltaMilliunits: newOnHandMilliunits,
    reason: reason,
    userId: userId,
  );
}

// ---------------------------------------------------------------------------
// Builders
// ---------------------------------------------------------------------------

// Dates relative to the real clock: the screen's filters run on DateTime.now()
final _testNow = DateTime.now();
final _testToday = DateTime(_testNow.year, _testNow.month, _testNow.day);
final _testYesterday = _testToday.subtract(const Duration(days: 1));
// A date within "This Month" (Nov 1–Dec 31 for Dec 6) but outside "This Week"
// (7 days back = Nov 29). 10 days ago = Nov 26 fits both.
// Middle of the previous calendar month: always outside "This Month" and
// older than 7 days, regardless of which day of the month the suite runs.
final _testOlder = DateTime(_testNow.year, _testNow.month - 1, 15);

Product _product(String id, String name, {bool isActive = true}) => Product(
  id: id,
  name: name,
  code: '',
  unit: 'Pc',
  sellingPriceMinorUnits: 1000,
  boughtPriceMinorUnits: 600,
  isActive: isActive,
  createdAt: _testNow,
  updatedAt: _testNow,
);

DirectPurchase _directPurchase({
  String id = 'dp1',
  DateTime? purchasedAt,
  List<DirectPurchaseLine>? lines,
  String productName = 'Flour',
}) => DirectPurchase(
  id: id,
  storeId: 's1',
  paymentMethod: 'Cash',
  status: 'POSTED',
  purchasedBy: 'u1',
  purchasedAt: purchasedAt ?? _testToday,
  createdAt: DateTime(2026, 1, 6),
  lines:
      lines ??
      [
        DirectPurchaseLine(
          id: 'dpl1',
          purchaseId: id,
          lineNo: 1,
          productId: 'p1',
          productName: productName,
          unit: 'Pc',
          quantityMilliunits: 2000,
          unitCostMinorUnits: 5000,
        ),
      ],
);

User _user() => User(
  id: 'u1',
  username: 'owner',
  passwordHash: 'x',
  salt: 'x',
  role: 'OWNER',
);

class _Harness {
  final directPurchases = FakeDirectPurchases();
  final products = FakeProducts([
    _product('p1', 'Flour'),
    _product('p2', 'Sugar'),
  ]);

  Widget wrap() => CupertinoApp(
    theme: const CupertinoThemeData(brightness: Brightness.light),
    localizationsDelegates: const [
      DefaultMaterialLocalizations.delegate,
      DefaultWidgetsLocalizations.delegate,
      DefaultCupertinoLocalizations.delegate,
    ],
    home: PurchasedScreen(
      directPurchaseRepository: directPurchases,
      productRepository: products,
      currentUser: _user(),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void bigScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  Future<void> pump(WidgetTester tester, _Harness h) async {
    await tester.pumpWidget(h.wrap());
    await tester.pumpAndSettle();
  }

  // --------------------------- Purchased tab tests ---------------------------

  testWidgets('purchased screen loads and shows empty state with no data', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    expect(find.text('Purchased'), findsOneWidget);
    expect(find.text('No purchases yet'), findsOneWidget);
  });

  /// Opens the shared PeriodButton and picks an option from its sheet.
  Future<void> pickDateFilter(WidgetTester tester, String label) async {
    await tester.tap(find.byType(PeriodButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('period button opens a sheet with the shared range options', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    // The PeriodButton shows the active range (This month by default).
    expect(find.byType(PeriodButton), findsOneWidget);
    expect(find.text('This month'), findsOneWidget);

    await tester.tap(find.byType(PeriodButton));
    await tester.pumpAndSettle();

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Yesterday'), findsOneWidget);
    expect(find.text('This week'), findsOneWidget);
    expect(find.text('This month'), findsWidgets);
    expect(find.text('Last month'), findsOneWidget);
    expect(find.text('Custom range'), findsOneWidget);
  });

  testWidgets(
    'direct purchase appears in list with supplier "Direct purchase"',
    (tester) async {
      bigScreen(tester);
      final h = _Harness()
        ..directPurchases.items.add(
          _directPurchase(id: 'dp1', purchasedAt: _testToday),
        );
      await pump(tester, h);

      expect(find.text('Direct purchase'), findsOneWidget);
      expect(find.text('Flour'), findsOneWidget);
      // Total: 2000 * 5000 / 1000 = 10,000 minor units = Birr 100.00
      expect(find.text('Birr 100.00'), findsWidgets);
      expect(find.text('Completed'), findsOneWidget);
    },
  );

  testWidgets('search filters purchases by product name', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testToday),
        _directPurchase(
          id: 'dp2',
          purchasedAt: _testYesterday,
          productName: 'Sugar',
        ),
      ]);
    await pump(tester, h);

    expect(find.text('Flour'), findsOneWidget);
    expect(find.text('Sugar'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Search purchases...'),
      'sugar',
    );
    await tester.pumpAndSettle();

    expect(find.text('Flour'), findsNothing);
    expect(find.text('Sugar'), findsOneWidget);
  });

  testWidgets('date filter today shows only today purchases', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
        _directPurchase(id: 'dp2', purchasedAt: _testYesterday),
      ]);
    await pump(tester, h);

    final yesterdayInMonth = _testYesterday.month == _testNow.month;
    expect(
      find.text('Direct purchase'),
      findsNWidgets(yesterdayInMonth ? 2 : 1),
    );

    await pickDateFilter(tester, 'Today');

    expect(find.text('Direct purchase'), findsOneWidget);
  });

  testWidgets('date filter this week uses the shared Monday-based week', (
    tester,
  ) async {
    bigScreen(tester);
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final monday = today.subtract(
      Duration(days: today.weekday - DateTime.monday),
    );
    final mondayInWeek = !monday.isAtSameMomentAs(today);
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
        if (mondayInWeek)
          _directPurchase(
            id: 'dp2',
            purchasedAt: monday.add(const Duration(hours: 9)),
          ),
        _directPurchase(id: 'dp3', purchasedAt: _testOlder),
      ]);
    await pump(tester, h);

    await pickDateFilter(tester, 'This week');

    // This week includes today (and Monday when it is a different day), but
    // not last month.
    expect(find.text('Direct purchase'), findsNWidgets(mondayInWeek ? 2 : 1));
  });

  testWidgets('purchase card shows expanded items and summary footer', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(
          id: 'dp1',
          lines: [
            DirectPurchaseLine(
              id: 'dpl1',
              purchaseId: 'dp1',
              lineNo: 1,
              productId: 'p1',
              productName: 'Flour',
              unit: 'Pc',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 5000,
            ),
            DirectPurchaseLine(
              id: 'dpl2',
              purchaseId: 'dp1',
              lineNo: 2,
              productId: 'p2',
              productName: 'Sugar',
              unit: 'Pc',
              quantityMilliunits: 5000,
              unitCostMinorUnits: 4000,
            ),
          ],
        ),
      );
    await pump(tester, h);

    expect(find.text('Flour'), findsOneWidget);
    expect(find.text('Sugar'), findsOneWidget);
    // Total: (2000*5000 + 5000*4000)/1000 = 30,000 = Birr 300.00
    expect(find.text('Birr 300.00'), findsWidgets);
    expect(find.text('Paid'), findsNothing);
    expect(find.text('Balance'), findsNothing);
  });

  testWidgets('purchase card shows first two items and a more/less toggle', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(
          id: 'dp1',
          lines: List.generate(
            5,
            (i) => DirectPurchaseLine(
              id: 'dpl$i',
              purchaseId: 'dp1',
              lineNo: i + 1,
              productId: 'p$i',
              productName: 'Item $i',
              unit: 'Pc',
              quantityMilliunits: 1000,
              unitCostMinorUnits: 1000,
            ),
          ),
        ),
      );
    await pump(tester, h);

    // Collapsed: first two item names in the summary, `more` affordance.
    expect(find.text('Item 0'), findsOneWidget);
    expect(find.text('Item 1'), findsOneWidget);
    expect(find.text('Item 2'), findsNothing);
    expect(find.text('more'), findsOneWidget);

    await tester.tap(find.text('more'));
    await tester.pumpAndSettle();

    // Expanded: every remaining line appears and the toggle flips to `less`.
    expect(find.text('Item 4'), findsOneWidget);
    expect(find.text('less'), findsOneWidget);
    expect(find.text('more'), findsNothing);
  });

  testWidgets('pull-to-refresh triggers _refreshPurchases', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
      );
    await pump(tester, h);

    expect(find.text('Direct purchase'), findsOneWidget);

    // Add a new purchase, then pull to refresh
    h.directPurchases.items.add(
      _directPurchase(id: 'dp2', purchasedAt: _testNow),
    );

    // RefreshIndicator wraps the main ListView — target the child list
    final listFinder = find
        .descendant(
          of: find.byType(RefreshIndicator),
          matching: find.byType(ListView),
        )
        .first;
    // RefreshIndicator's built-in gesture path doesn't fire reliably in
    // widget tests; invoke onRefresh the way Flutter's own tests do
    await tester.drag(listFinder, const Offset(0, 50));
    await tester.pump(const Duration(milliseconds: 50));
    final refresh = tester.widget<RefreshIndicator>(
      find.byType(RefreshIndicator).first,
    );
    await refresh.onRefresh();
    await tester.pumpAndSettle();

    // Refresh should show the new purchase
    expect(find.text('Direct purchase'), findsNWidgets(2));
  });

  testWidgets('tap card opens Purchase Preview modal', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(id: 'dp1', purchasedAt: _testToday),
      );
    await pump(tester, h);

    // Find the purchase card and tap it
    // The card is a GestureDetector containing the purchase content
    final cardFinder = find.ancestor(
      of: find.text('Direct purchase').first,
      matching: find.byType(GestureDetector),
    );
    await tester.tap(cardFinder);
    await tester.pumpAndSettle();

    // Details open as a full Material page: app bar title + details card,
    // two tabs (no receipts tab), and no blurred popup barrier.
    expect(find.text('Purchase Details'), findsNWidgets(2));
    expect(find.text('List Item'), findsOneWidget);
    expect(find.text('Payments'), findsOneWidget);
    expect(find.text('Received'), findsNothing);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(
      find.ancestor(
        of: find.text('Purchase Total'),
        matching: find.byType(Material),
      ),
      findsWidgets,
    );

    // Close preview
    await tester.tap(find.byIcon(CupertinoIcons.back).last);
    await tester.pumpAndSettle();

    expect(find.text('Purchase Details'), findsNothing);
  });

  testWidgets('preview Details tab shows purchase info and financials', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(
          id: 'dp1',
          purchasedAt: _testToday,
          lines: [
            DirectPurchaseLine(
              id: 'dpl1',
              purchaseId: 'dp1',
              lineNo: 1,
              productId: 'p1',
              productName: 'Flour',
              unit: 'Pc',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 5000,
            ),
          ],
        ),
      );
    await pump(tester, h);

    final cardFinder = find.ancestor(
      of: find.text('Direct purchase').first,
      matching: find.byType(GestureDetector),
    );
    await tester.tap(cardFinder);
    await tester.pumpAndSettle();

    expect(find.text('Reference'), findsOneWidget);
    expect(find.text('DP-DP1'), findsWidgets);
    expect(find.text('Supplier'), findsNothing);
    expect(find.text('Purchase Total'), findsOneWidget);
    expect(find.text('Birr 100.00'), findsWidgets);
    expect(find.text('Paid'), findsNothing);
    expect(find.text('Balance'), findsNothing);
  });

  testWidgets('preview Items tab lists all items with qty and unit price', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(
          id: 'dp1',
          lines: [
            DirectPurchaseLine(
              id: 'dpl1',
              purchaseId: 'dp1',
              lineNo: 1,
              productId: 'p1',
              productName: 'Flour',
              unit: 'Pc',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 5000,
            ),
            DirectPurchaseLine(
              id: 'dpl2',
              purchaseId: 'dp1',
              lineNo: 2,
              productId: 'p2',
              productName: 'Sugar',
              unit: 'Pc',
              quantityMilliunits: 5000,
              unitCostMinorUnits: 4000,
            ),
          ],
        ),
      );
    await pump(tester, h);

    final cardFinder = find.ancestor(
      of: find.text('Direct purchase').first,
      matching: find.byType(GestureDetector),
    );
    await tester.tap(cardFinder);
    await tester.pumpAndSettle();

    await tester.tap(find.text('List Item'));
    await tester.pumpAndSettle();

    // Spec items table: name, quantity+unit, unit price, line total.
    // Names/qty/prices also appear in the card summary behind the modal.
    expect(find.text('Flour'), findsWidgets);
    expect(find.text('2 Pc'), findsWidgets);
    expect(find.text('Birr. 50'), findsWidgets);
    expect(find.text('Sugar'), findsWidgets);
    expect(find.text('5 Pc'), findsWidgets);
    expect(find.text('Birr. 40'), findsWidgets);
  });

  testWidgets(
    'direct purchase payment preview shows method without invented amounts',
    (tester) async {
      bigScreen(tester);
      final h = _Harness()
        ..directPurchases.items.add(
          _directPurchase(id: 'dp-pay', purchasedAt: _testToday),
        );
      await pump(tester, h);

      final card = find.ancestor(
        of: find.text('Direct purchase').first,
        matching: find.byType(GestureDetector),
      );
      await tester.tap(card);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Payments'));
      await tester.pumpAndSettle();

      expect(find.text('CASH'), findsWidgets);
      expect(find.textContaining('not separately stored'), findsOneWidget);
      expect(find.text('Paid'), findsNothing);
      expect(find.text('Balance'), findsNothing);
    },
  );

  testWidgets('purchase history fetches later pages only when needed', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.addAll(
        List.generate(
          201,
          (index) => _directPurchase(id: 'dp-$index', purchasedAt: _testNow),
        ),
      );
    await pump(tester, h);

    expect(h.directPurchases.requestedOffsets, [0]);
    expect(find.text('Direct purchase'), findsWidgets);

    await tester.drag(find.byType(ListView).first, const Offset(0, -5000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();

    expect(h.directPurchases.requestedOffsets, contains(20));
    expect(h.directPurchases.requestedOffsets, isNot(contains(200)));
  });

  testWidgets('empty state supports pull-to-refresh', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    expect(h.directPurchases.requestedOffsets, [0]);
    await tester.drag(find.byType(ListView).first, const Offset(0, 360));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    expect(h.directPurchases.requestedOffsets, [0, 0]);
    expect(find.text('No purchases yet'), findsOneWidget);
  });

  testWidgets('empty state shows when all repos are null', (tester) async {
    bigScreen(tester);
    await tester.pumpWidget(
      CupertinoApp(
        theme: const CupertinoThemeData(brightness: Brightness.light),
        localizationsDelegates: const [
          DefaultMaterialLocalizations.delegate,
          DefaultWidgetsLocalizations.delegate,
          DefaultCupertinoLocalizations.delegate,
        ],
        home: PurchasedScreen(currentUser: _user()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('No purchases yet'), findsOneWidget);
  });

  testWidgets('custom date filter opens picker and filters results', (
    tester,
  ) async {
    bigScreen(tester);
    // _testNow (not midnight): the filters compare with isAfter(dayStart),
    // so a purchase exactly at midnight would be excluded
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
        _directPurchase(id: 'dp2', purchasedAt: _testYesterday),
      ]);
    await pump(tester, h);

    // Open the PeriodButton sheet and choose Custom range.
    await tester.tap(find.byType(PeriodButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom range').last);
    await tester.pumpAndSettle();

    // Pick a single-day range for today in the date range picker.
    final day = '${_testNow.day}';
    // The picker lists several months; the first occurrence is this month.
    await tester.tap(find.text(day).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(day).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save').last);
    await tester.pumpAndSettle();

    // Only today's purchase should show
    expect(find.text('Direct purchase'), findsOneWidget);
  });

  testWidgets('date filter chip label follows the selected range', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
      );
    await pump(tester, h);

    // This month is the default PeriodButton label.
    expect(find.text('This month'), findsOneWidget);

    await pickDateFilter(tester, 'This week');

    // The button now reads This week.
    expect(find.text('This week'), findsOneWidget);
    expect(find.text('This month'), findsNothing);
  });

  testWidgets('search clear button works', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
        _directPurchase(id: 'dp2', purchasedAt: _testNow, productName: 'Sugar'),
      ]);
    await pump(tester, h);

    await tester.enterText(
      find.widgetWithText(TextField, 'Search purchases...'),
      'sugar',
    );
    await tester.pumpAndSettle();

    expect(find.text('Direct purchase'), findsOneWidget);

    await tester.tap(find.byIcon(CupertinoIcons.clear_circled_solid));
    // Let the 250 ms search debounce fire and the list reload.
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(find.text('Direct purchase'), findsNWidgets(2));
  });

  testWidgets('infinite scroll loads next page', (tester) async {
    bigScreen(tester);
    // 25 items, each with a uniquely named product so lazy-built
    // ListView items can be asserted without counting texts
    final h = _Harness()
      ..directPurchases.items.addAll(
        List.generate(
          25,
          (i) => _directPurchase(
            id: 'dp$i',
            purchasedAt: _testToday,
            lines: [
              DirectPurchaseLine(
                id: 'dpl$i',
                purchaseId: 'dp$i',
                lineNo: 1,
                productId: 'p$i',
                productName: 'Product $i',
                unit: 'Pc',
                quantityMilliunits: 1000,
                unitCostMinorUnits: 1000,
              ),
            ],
          ),
        ),
      );
    await pump(tester, h);

    // Page 1 shows 'Product 0'; page 2 (index 20+) not loaded yet
    expect(find.text('Product 0'), findsOneWidget);
    expect(find.text('Product 20'), findsNothing);

    // Drive the main list (descendant of RefreshIndicator, unique among
    // this screen's ListViews) forward past the 200px load-more threshold.
    final listFinder = find
        .descendant(
          of: find.byType(RefreshIndicator),
          matching: find.byType(ListView),
        )
        .first;
    // One drag should cross the 200px trigger. Avoid pumpAndSettle: the
    // loading spinner runs a continuous animation while visible
    await tester.drag(listFinder, const Offset(0, -3200));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 2));

    // Second page loaded; list ends at 25 so no loader remains.
    expect(find.text('Product 20'), findsOneWidget);
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
  });
}
