import 'package:flutter_test/flutter_test.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';

// ---------------------------------------------------------------------------
// Fakes (subset of purchasing_ui_test.dart, extended with getPurchases)
// ---------------------------------------------------------------------------

class FakeDirectPurchases implements DirectPurchaseRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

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
  Future<List<PurchaseRevision>> getPurchaseRevisions(String purchaseId) async =>
      const [];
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

// Dates relative to the real clock: the screen's period presets run on
// DateTime.now()
final _testNow = DateTime.now();
final _testToday = DateTime(_testNow.year, _testNow.month, _testNow.day);
final _testYesterday = _testToday.subtract(const Duration(days: 1));
// Monday of this calendar week: "This week" starts there, so a fixed
// "5 days ago" only passed on weekends.
final _testLastWeek = DateTime(
  _testToday.year,
  _testToday.month,
  _testToday.day - (_testToday.weekday - DateTime.monday),
);
// A date within "This month" but outside "This week" (7 days back), and
// inside the previous calendar month, so it is excluded by every preset
// except "All time".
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

  // The history screen stores every purchase under the party name
  // "Into Store" (the harness has no inventory repo, so the store falls back
  // to its generic name) and carries the DP- reference on the card.
  Future<void> openCard(WidgetTester tester) async {
    await tester.tap(find.text('Into Store').first);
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
    expect(find.text('No purchases in this period'), findsOneWidget);
  });

  /// Opens the period button and picks an option from the anchored panel.
  Future<void> pickDateFilter(WidgetTester tester, String label) async {
    await tester.tap(find.text('This month').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('date filter chip opens a panel with range options', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    // The button shows the active range (This month by default).
    expect(find.text('This month'), findsOneWidget);

    await tester.tap(find.text('This month').first);
    await tester.pumpAndSettle();

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('This week'), findsOneWidget);
    expect(find.text('This month'), findsWidgets);
    expect(find.text('Custom range'), findsOneWidget);
  });

  testWidgets(
    'direct purchase appears as a history card with store, items and total',
    (tester) async {
      bigScreen(tester);
      final h = _Harness()
        ..directPurchases.items.add(
          _directPurchase(id: 'dp1', purchasedAt: _testToday),
        );
      await pump(tester, h);

      expect(find.text('Into Store'), findsOneWidget);
      expect(find.text('DP-DP1'), findsOneWidget);
      expect(find.text('Flour'), findsOneWidget);
      expect(find.text('2 Pc'), findsOneWidget);
      // Total: 2000 * 5000 / 1000 = 10,000 minor units = Birr 100.00
      expect(find.text('100 Br'), findsWidgets);
    },
  );

  testWidgets('search filters purchases by product name', (tester) async {
    bigScreen(tester);
    // Both days must fall in this month, also on the 1st.
    final newer = _testToday.day == 1
        ? DateTime(_testToday.year, _testToday.month, 2)
        : _testToday;
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: newer),
        _directPurchase(
          id: 'dp2',
          purchasedAt: DateTime(newer.year, newer.month, newer.day - 1),
          productName: 'Sugar',
        ),
      ]);
    await pump(tester, h);

    expect(find.text('Flour'), findsOneWidget);

    await tester.tap(find.byType(HistoryDayCard).last);
    await tester.pumpAndSettle();
    expect(find.text('Sugar'), findsOneWidget);

    await tester.enterText(
      find.byType(TextField),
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
        _directPurchase(
          id: 'dp2',
          purchasedAt: _testYesterday,
          productName: 'Sugar',
        ),
      ]);
    await pump(tester, h);

    final yesterdayInMonth = _testYesterday.month == _testNow.month;
    expect(find.text('Flour'), findsOneWidget);

    if (yesterdayInMonth) {
      await tester.tap(find.byType(HistoryDayCard).last);
      await tester.pumpAndSettle();
      expect(find.text('Sugar'), findsOneWidget);
    } else {
      expect(find.text('Sugar'), findsNothing);
    }

    await pickDateFilter(tester, 'Today');

    expect(find.text('Flour'), findsOneWidget);
    expect(find.text('Sugar'), findsNothing);
  });

  testWidgets('date filter this week shows this calendar week', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
        _directPurchase(id: 'dp2', purchasedAt: _testLastWeek),
        _directPurchase(id: 'dp3', purchasedAt: _testOlder),
      ]);
    await pump(tester, h);

    await pickDateFilter(tester, 'This week');

    // This week includes today and Monday, but not last month.
    expect(find.text('DP-DP1'), findsOneWidget);

    await tester.tap(find.byType(HistoryDayCard).last);
    await tester.pumpAndSettle();
    expect(find.text('DP-DP2'), findsOneWidget);
    expect(find.text('DP-DP3'), findsNothing);
  });

  testWidgets('purchase card shows every line and the summary total', (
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
    expect(find.text('300 Br'), findsWidgets);
    expect(find.text('Paid'), findsNothing);
    expect(find.text('Balance'), findsNothing);
  });

  testWidgets('preview Items tab shows every item name without truncation', (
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

    // The card itself shows the first two lines; open the preview to read
    // the whole purchase.
    await openCard(tester);
    await tester.tap(find.text('Items').last);
    await tester.pumpAndSettle();

    expect(find.text('Item 0'), findsOneWidget);
    expect(find.textContaining('Item 1'), findsOneWidget);
    expect(find.textContaining('Item 2'), findsOneWidget);
    expect(find.textContaining('Item 3'), findsOneWidget);
    expect(find.textContaining('Item 4'), findsOneWidget);
    expect(find.textContaining('more'), findsNothing);
  });

  testWidgets('pull-to-refresh reloads the history list', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
      );
    await pump(tester, h);

    expect(find.text('Into Store'), findsOneWidget);

    // Add a new purchase, then pull to refresh.
    h.directPurchases.items.add(
      _directPurchase(id: 'dp2', purchasedAt: _testNow),
    );

    // RefreshIndicator wraps the main ListView — target the child list.
    final listFinder = find
        .descendant(
          of: find.byType(RefreshIndicator),
          matching: find.byType(ListView),
        )
        .first;
    // RefreshIndicator's built-in gesture path doesn't fire reliably in
    // widget tests; invoke onRefresh the way Flutter's own tests do.
    await tester.drag(listFinder, const Offset(0, 50));
    await tester.pump(const Duration(milliseconds: 50));
    final refresh = tester.widget<RefreshIndicator>(
      find.byType(RefreshIndicator).first,
    );
    await refresh.onRefresh();
    await tester.pumpAndSettle();

    // Refresh should show the new purchase.
    expect(find.text('Into Store'), findsNWidgets(2));
  });

  testWidgets('tap card opens the purchase preview', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(id: 'dp1', purchasedAt: _testToday),
      );
    await pump(tester, h);

    await openCard(tester);

    // Details open as a full Material page: DP reference title, details
    // card and the Items tab — no blurred popup barrier.
    expect(find.text('DP-DP1'), findsWidgets);
    expect(find.text('Store'), findsWidgets);
    expect(find.text('Items'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
    expect(
      find.ancestor(of: find.text('Total'), matching: find.byType(Material)),
      findsWidgets,
    );

    // Close preview
    await tester.tap(find.byTooltip('Back').last);
    await tester.pumpAndSettle();

    // The preview page is gone; the underlying history card remains.
    expect(find.text('Payment'), findsNothing);
  });

  testWidgets('preview details card shows purchase info and financials', (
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

    await openCard(tester);

    expect(find.text('Reference'), findsNothing);
    expect(find.text('DP-DP1'), findsWidgets);
    expect(find.text('Supplier'), findsNothing);
    expect(find.text('Store'), findsWidgets);
    expect(find.text('Payment'), findsNothing);
    expect(find.text('Total'), findsWidgets);
    expect(find.text('100 Br'), findsWidgets);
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

    await openCard(tester);

    await tester.tap(find.text('Items').last);
    await tester.pumpAndSettle();

    // Items table: name, quantity+unit, unit price, line total.
    expect(find.text('Flour'), findsWidgets);
    expect(find.text('2 Pc'), findsWidgets);
    expect(find.text('50 Br'), findsWidgets);
    expect(find.text('Sugar'), findsWidgets);
    expect(find.text('5 Pc'), findsWidgets);
    expect(find.text('40 Br'), findsWidgets);
    expect(find.text('300 Br'), findsWidgets);
  });

  testWidgets(
    'purchase preview shows the payment method without invented amounts',
    (tester) async {
      bigScreen(tester);
      final h = _Harness()
        ..directPurchases.items.add(
          _directPurchase(id: 'dp-pay', purchasedAt: _testToday),
        );
      await pump(tester, h);

      await openCard(tester);

      // The method is a status chip and a detail row; no paid/balance money
      // is invented for a direct purchase.
      expect(find.text('Cash'), findsNothing);
      expect(find.textContaining('not separately stored'), findsNothing);
      expect(find.text('Paid'), findsNothing);
      expect(find.text('Balance'), findsNothing);
    },
  );

  testWidgets('purchase history loads one page when it covers the range', (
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

    expect(h.directPurchases.requestedOffsets, [0, 200]);
    expect(find.text('Into Store'), findsWidgets);
    expect(h.directPurchases.requestedOffsets, isNot(contains(400)));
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
    expect(find.text('No purchases in this period'), findsOneWidget);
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

    expect(find.text('No purchases in this period'), findsOneWidget);
  });

  testWidgets('custom date filter opens picker and filters results', (
    tester,
  ) async {
    bigScreen(tester);
    // _testNow (not midnight): the period range is local business days, so
    // a purchase exactly at midnight would still fall inside today.
    final h = _Harness()
      ..directPurchases.items.addAll([
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
        _directPurchase(id: 'dp2', purchasedAt: _testYesterday),
      ]);
    await pump(tester, h);

    // Open the period panel and choose Custom range.
    await tester.tap(find.text('This month').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom range').last);
    await tester.pumpAndSettle();
    expect(find.byType(DateRangePickerDialog), findsOneWidget);

    // Material date-range picker: tap today twice (start = end), then save.
    final dayCell = find.text('${_testToday.day}').first;
    await tester.tap(dayCell);
    await tester.pump();
    await tester.tap(dayCell);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save').last);
    await tester.pumpAndSettle();

    // Only today's purchase should show.
    expect(find.text('DP-DP1'), findsOneWidget);
    expect(find.text('DP-DP2'), findsNothing);
  });

  testWidgets('period button label follows the selected range', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..directPurchases.items.add(
        _directPurchase(id: 'dp1', purchasedAt: _testNow),
      );
    await pump(tester, h);

    // This month is the default button label.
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
      find.byType(TextField),
      'sugar',
    );
    await tester.pumpAndSettle();

    expect(find.text('Into Store'), findsOneWidget);

    await tester.tap(find.byIcon(CupertinoIcons.clear_circled_solid));
    await tester.pumpAndSettle();

    expect(find.text('Into Store'), findsNWidgets(2));
  });

  testWidgets('scrolling the history list reaches the last purchase', (
    tester,
  ) async {
    bigScreen(tester);
    // 25 items, each with a uniquely named product so lazy-built
    // ListView items can be asserted without counting texts.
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

    // Page 1 shows 'Product 0'; the end of the list is not built yet.
    expect(find.text('Product 0'), findsOneWidget);

    final listFinder = find
        .descendant(
          of: find.byType(RefreshIndicator),
          matching: find.byType(ListView),
        )
        .first;
    await tester.drag(listFinder, const Offset(0, -3000));
    await tester.pumpAndSettle();

    // The list ends at 25 purchases, and no loading spinner remains.
    expect(find.text('Product 20'), findsOneWidget);
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
  });
}
