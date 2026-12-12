import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';

// ---------------------------------------------------------------------------
// Fakes (subset of purchasing_ui_test.dart, extended with getPurchases/getOrders)
// ---------------------------------------------------------------------------

class FakeSuppliers implements SupplierRepository {
  final List<Supplier> items = [];
  int creates = 0;
  int updates = 0;
  int archives = 0;
  int unarchives = 0;
  bool failNext = false;
  String? lastCreatedName;

  void _maybeFail() {
    if (failNext) {
      failNext = false;
      throw Exception('repository failure');
    }
  }

  @override
  Future<List<Supplier>> getSuppliers({
    String? query,
    bool includeArchived = true,
  }) async {
    var rows = List<Supplier>.of(items);
    if (!includeArchived) rows = rows.where((s) => !s.isArchived).toList();
    if (query != null && query.isNotEmpty) {
      final q = query.toLowerCase();
      rows = rows.where((s) => s.name.toLowerCase().contains(q)).toList();
    }
    return rows;
  }

  @override
  Future<Supplier> getSupplier(String id) async =>
      items.firstWhere((s) => s.id == id);

  @override
  Future<Supplier> createSupplier({
    required String name,
    String? contactPerson,
    String? phone,
    String? email,
    String? address,
    String? notes,
    required String userId,
  }) async {
    _maybeFail();
    creates++;
    lastCreatedName = name;
    final now = DateTime(2026, 1, 1);
    final s = Supplier(
      id: 'sup-new',
      name: name.trim(),
      contactPerson: contactPerson,
      phone: phone,
      email: email,
      address: address,
      notes: notes,
      createdBy: userId,
      createdAt: now,
      updatedAt: now,
    );
    items.add(s);
    return s;
  }

  @override
  Future<Supplier> updateSupplier({
    required String id,
    String? name,
    String? contactPerson,
    String? phone,
    String? email,
    String? address,
    String? notes,
    required String userId,
  }) async {
    _maybeFail();
    updates++;
    final i = items.indexWhere((s) => s.id == id);
    final old = items[i];
    final s = Supplier(
      id: id,
      name: name?.trim().isNotEmpty == true ? name!.trim() : old.name,
      contactPerson: contactPerson,
      phone: phone,
      email: email,
      address: address,
      notes: notes,
      archivedAt: old.archivedAt,
      createdBy: old.createdBy,
      createdAt: old.createdAt,
      updatedAt: DateTime(2026, 1, 2),
    );
    items[i] = s;
    return s;
  }

  @override
  Future<void> archiveSupplier({
    required String id,
    required String userId,
  }) async {
    _maybeFail();
    archives++;
    final i = items.indexWhere((s) => s.id == id);
    final old = items[i];
    items[i] = Supplier(
      id: old.id,
      name: old.name,
      contactPerson: old.contactPerson,
      phone: old.phone,
      email: old.email,
      address: old.address,
      notes: old.notes,
      archivedAt: DateTime(2026, 1, 3),
      createdBy: old.createdBy,
      createdAt: old.createdAt,
      updatedAt: DateTime(2026, 1, 3),
    );
  }

  @override
  Future<void> unarchiveSupplier({
    required String id,
    required String userId,
  }) async {
    unarchives++;
  }
}

class FakeOrders implements PurchaseOrderRepository {
  final List<PurchaseOrder> items = [];
  final List<int> requestedOffsets = [];
  int creates = 0;
  int updates = 0;
  int submits = 0;
  int cancels = 0;
  String? lastCancelReason;
  List<PurchaseOrderLineInput>? lastCreateLines;
  List<PurchaseOrderLineInput>? lastUpdateLines;
  bool failNext = false;

  void _maybeFail() {
    if (failNext) {
      failNext = false;
      throw Exception('repository failure');
    }
  }

  PurchaseOrder _replace(PurchaseOrder o, {PurchaseOrderStatus? status}) {
    final updated = PurchaseOrder(
      id: o.id,
      supplierId: o.supplierId,
      storeId: o.storeId,
      status: status ?? o.status,
      notes: o.notes,
      createdBy: o.createdBy,
      createdAt: o.createdAt,
      updatedAt: DateTime(2026, 1, 4),
      submittedAt: status == PurchaseOrderStatus.ordered
          ? DateTime(2026, 1, 4)
          : o.submittedAt,
      cancelledAt: status == PurchaseOrderStatus.cancelled
          ? DateTime(2026, 1, 4)
          : o.cancelledAt,
      completedAt: o.completedAt,
      lines: o.lines,
    );
    items[items.indexWhere((x) => x.id == o.id)] = updated;
    return updated;
  }

  @override
  Future<List<PurchaseOrder>> getOrders({
    String? supplierId,
    PurchaseOrderStatus? status,
    int limit = 200,
    int offset = 0,
  }) async {
    requestedOffsets.add(offset);
    var rows = List<PurchaseOrder>.of(items);
    if (supplierId != null) {
      rows = rows.where((o) => o.supplierId == supplierId).toList();
    }
    if (status != null) rows = rows.where((o) => o.status == status).toList();
    return rows.skip(offset).take(limit).toList();
  }

  @override
  Future<PurchaseOrder> getOrder(String id) async =>
      items.firstWhere((o) => o.id == id);

  @override
  Future<PurchaseOrder> createOrder({
    required String supplierId,
    required String storeId,
    required List<PurchaseOrderLineInput> lines,
    String? notes,
    required String userId,
  }) async {
    _maybeFail();
    creates++;
    lastCreateLines = lines;
    final now = DateTime(2026, 1, 1);
    final order = PurchaseOrder(
      id: 'po-new',
      supplierId: supplierId,
      storeId: storeId,
      status: PurchaseOrderStatus.draft,
      notes: notes,
      createdBy: userId,
      createdAt: now,
      updatedAt: now,
      lines: [
        for (var i = 0; i < lines.length; i++)
          PurchaseOrderLine(
            id: 'pl-new-$i',
            orderId: 'po-new',
            productId: lines[i].productId,
            lineNo: i + 1,
            description: lines[i].description,
            orderedMilliunits: lines[i].orderedMilliunits,
            receivedMilliunits: 0,
            unitCostMinorUnits: lines[i].unitCostMinorUnits,
          ),
      ],
    );
    items.add(order);
    return order;
  }

  @override
  Future<PurchaseOrder> updateDraftOrder({
    required String id,
    String? supplierId,
    String? storeId,
    List<PurchaseOrderLineInput>? lines,
    String? notes,
    required String userId,
  }) async {
    _maybeFail();
    updates++;
    lastUpdateLines = lines;
    final old = items.firstWhere((o) => o.id == id);
    final order = PurchaseOrder(
      id: old.id,
      supplierId: supplierId ?? old.supplierId,
      storeId: storeId ?? old.storeId,
      status: old.status,
      notes: notes ?? old.notes,
      createdBy: old.createdBy,
      createdAt: old.createdAt,
      updatedAt: DateTime(2026, 1, 5),
      submittedAt: old.submittedAt,
      cancelledAt: old.cancelledAt,
      completedAt: old.completedAt,
      lines: lines == null
          ? old.lines
          : [
              for (var i = 0; i < lines.length; i++)
                PurchaseOrderLine(
                  id: 'pl-upd-$i',
                  orderId: id,
                  productId: lines[i].productId,
                  lineNo: i + 1,
                  description: lines[i].description,
                  orderedMilliunits: lines[i].orderedMilliunits,
                  receivedMilliunits: 0,
                  unitCostMinorUnits: lines[i].unitCostMinorUnits,
                ),
            ],
    );
    items[items.indexWhere((o) => o.id == id)] = order;
    return order;
  }

  @override
  Future<PurchaseOrder> submitOrder({
    required String id,
    required String userId,
  }) async {
    _maybeFail();
    submits++;
    return _replace(
      items.firstWhere((o) => o.id == id),
      status: PurchaseOrderStatus.ordered,
    );
  }

  @override
  Future<PurchaseOrder> cancelOrder({
    required String id,
    String? reason,
    required String userId,
  }) async {
    _maybeFail();
    cancels++;
    lastCancelReason = reason;
    return _replace(
      items.firstWhere((o) => o.id == id),
      status: PurchaseOrderStatus.cancelled,
    );
  }
}

class FakeReceipts implements PurchaseReceiptRepository {
  final List<PurchaseReceipt> items = [];
  int posts = 0;
  String? lastOrderId;
  String? lastStoreId;
  List<ReceiptLineInput>? lastLines;
  String? lastOverrideReason;
  String? lastReceiptId;
  bool failNext = false;
  Future<void>? postGate;

  void _maybeFail() {
    if (failNext) {
      failNext = false;
      throw Exception('repository failure');
    }
  }

  @override
  Future<PurchaseReceipt> postReceipt({
    required String orderId,
    required String storeId,
    required List<ReceiptLineInput> lines,
    String? destinationOverrideReason,
    String? notes,
    String? receiptId,
    required String userId,
  }) async {
    if (postGate != null) await postGate;
    _maybeFail();
    posts++;
    lastOrderId = orderId;
    lastStoreId = storeId;
    lastLines = lines;
    lastOverrideReason = destinationOverrideReason;
    lastReceiptId = receiptId;
    final receipt = PurchaseReceipt(
      id: receiptId ?? 'rcpt-new',
      orderId: orderId,
      storeId: storeId,
      destinationOverrideReason: destinationOverrideReason,
      notes: notes,
      receivedBy: userId,
      receivedAt: DateTime(2026, 1, 6),
      lines: const [],
    );
    items.add(receipt);
    return receipt;
  }

  @override
  Future<List<PurchaseReceipt>> getReceiptsForOrder(String orderId) async =>
      items.where((r) => r.orderId == orderId).toList();

  @override
  Future<List<PurchaseReceipt>> getReceipts({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async => items
      .where((r) => storeId == null || r.storeId == storeId)
      .skip(offset)
      .take(limit)
      .toList();

  @override
  Future<List<PurchaseReceiptLine>> getReceiptLines(String receiptId) async =>
      const [];
}

class FakeDirectPurchases implements DirectPurchaseRepository {
  int creates = 0;
  final List<DirectPurchase> items = [];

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
  }) async => items
      .where((p) => storeId == null || p.storeId == storeId)
      .skip(offset)
      .take(limit)
      .toList();

  @override
  Future<DirectPurchase?> getPurchase(String id) async =>
      items.isEmpty ? null : items.first;

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(String purchaseId) async =>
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
final _testLastWeek = _testToday.subtract(const Duration(days: 5));
// A date outside both "This Week" (more than 7 days back) and "This Month"
// (in the previous calendar month), whatever day the suite runs on: the
// earlier of 10 days ago and the last day of the previous month. A plain
// "10 days ago" only left the current month on days 1–10, so the suite
// failed from the 11th of every month onward.
final _testOlder = () {
  final tenDaysAgo = _testToday.subtract(const Duration(days: 10));
  final lastDayOfPreviousMonth = DateTime(_testToday.year, _testToday.month, 0);
  return tenDaysAgo.isBefore(lastDayOfPreviousMonth)
      ? tenDaysAgo
      : lastDayOfPreviousMonth;
}();

bool _inCurrentMonth(DateTime d) =>
    d.year == _testToday.year && d.month == _testToday.month;

Supplier _supplier(String id, String name, {bool archived = false}) => Supplier(
  id: id,
  name: name,
  contactPerson: 'Abebe',
  phone: '0911',
  email: null,
  address: null,
  notes: null,
  archivedAt: archived ? DateTime(2026, 1, 2) : null,
  createdBy: 'u1',
  createdAt: _testNow,
  updatedAt: _testNow,
);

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

PurchaseOrderLine _poLine({
  required String id,
  required String orderId,
  required String productId,
  int ordered = 10000,
  int received = 0,
  int cost = 500,
}) => PurchaseOrderLine(
  id: id,
  orderId: orderId,
  productId: productId,
  lineNo: 1,
  orderedMilliunits: ordered,
  receivedMilliunits: received,
  unitCostMinorUnits: cost,
);

PurchaseOrder _order({
  String id = 'o1',
  String supplierId = 'sup1',
  String storeId = 's1',
  PurchaseOrderStatus status = PurchaseOrderStatus.ordered,
  List<PurchaseOrderLine>? lines,
  DateTime? createdAt,
}) => PurchaseOrder(
  id: id,
  supplierId: supplierId,
  storeId: storeId,
  status: status,
  createdBy: 'u1',
  createdAt: createdAt ?? _testNow,
  updatedAt: _testNow,
  lines: lines ?? [_poLine(id: 'l1', orderId: id, productId: 'p1')],
);

DirectPurchase _directPurchase({
  String id = 'dp1',
  DateTime? purchasedAt,
  List<DirectPurchaseLine>? lines,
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
          productName: 'Flour',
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
  final suppliers = FakeSuppliers();
  final orders = FakeOrders();
  final receipts = FakeReceipts();
  final directPurchases = FakeDirectPurchases();
  final products = FakeProducts([
    _product('p1', 'Flour'),
    _product('p2', 'Sugar'),
  ]);

  _Harness() {
    suppliers.items.addAll([_supplier('sup1', 'Acme Supplies')]);
  }

  Widget wrap() => CupertinoApp(
    theme: const CupertinoThemeData(brightness: Brightness.light),
    localizationsDelegates: const [
      DefaultMaterialLocalizations.delegate,
      DefaultWidgetsLocalizations.delegate,
      DefaultCupertinoLocalizations.delegate,
    ],
    home: PurchasedScreen(
      purchaseOrderRepository: orders,
      purchaseReceiptRepository: receipts,
      directPurchaseRepository: directPurchases,
      supplierRepository: suppliers,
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

  /// Opens the mint date-filter chip and picks an option from the sheet.
  Future<void> pickDateFilter(WidgetTester tester, String label) async {
    await tester.tap(find.text('This Month').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('date filter chip opens a sheet with range options', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    // The chip shows the active range (This Month by default).
    expect(find.text('This Month'), findsOneWidget);

    await tester.tap(find.text('This Month').first);
    await tester.pumpAndSettle();

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('This Week'), findsOneWidget);
    expect(find.text('This Month'), findsWidgets);
    expect(find.text('Custom'), findsOneWidget);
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

  testWidgets('purchase order appears with supplier name and correct status', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(
        _order(
          id: 'o1',
          status: PurchaseOrderStatus.fullyReceived,
          createdAt: _testToday,
          lines: [_poLine(id: 'l1', orderId: 'o1', productId: 'p1')],
        ),
      );
    await pump(tester, h);

    expect(find.text('Acme Supplies'), findsOneWidget);
    expect(find.text('Completed'), findsOneWidget);
    // 10000 * 500 / 1000 = 5000 minor units = Birr 50.00
    expect(find.text('Birr 50.00'), findsWidgets);
  });

  testWidgets('search filters by supplier name', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..suppliers.items.add(_supplier('sup2', 'Beta Foods'))
      ..orders.items.addAll([
        _order(id: 'o1', supplierId: 'sup1', createdAt: _testToday),
        _order(id: 'o2', supplierId: 'sup2', createdAt: _testYesterday),
      ]);
    await pump(tester, h);

    expect(find.text('Acme Supplies'), findsOneWidget);
    expect(find.text('Beta Foods'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Search purchases...'),
      'beta',
    );
    await tester.pumpAndSettle();

    expect(find.text('Acme Supplies'), findsNothing);
    expect(find.text('Beta Foods'), findsOneWidget);
  });

  testWidgets('search filters by product name in items', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(
        _order(
          id: 'o1',
          createdAt: _testToday,
          lines: [
            _poLine(id: 'l1', orderId: 'o1', productId: 'p1'),
            _poLine(id: 'l2', orderId: 'o1', productId: 'p2'),
          ],
        ),
      );
    await pump(tester, h);

    // Product names are shown in the expanded items area of the card
    expect(find.text('Flour'), findsOneWidget);
    expect(find.text('Sugar'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Search purchases...'),
      'sugar',
    );
    await tester.pumpAndSettle();

    // The search filters at the purchase record level (supplier name or any item name)
    // Since both items are in the SAME purchase order, filtering by "sugar" will still show the order
    expect(find.text('Flour'), findsOneWidget);
    expect(find.text('Sugar'), findsOneWidget);
  });

  testWidgets('date filter today shows only today purchases', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.addAll([
        _order(id: 'o1', createdAt: _testToday),
        _order(id: 'o2', createdAt: _testYesterday),
      ]);
    await pump(tester, h);

    expect(find.text('Acme Supplies'), findsNWidgets(2));

    await pickDateFilter(tester, 'Today');

    // Only today's purchase should show
    expect(find.text('Acme Supplies'), findsOneWidget);
  });

  testWidgets('date filter this week shows last 7 days', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.addAll([
        _order(id: 'o1', createdAt: _testToday),
        _order(id: 'o2', createdAt: _testLastWeek),
        _order(id: 'o3', createdAt: _testOlder),
      ]);
    await pump(tester, h);

    // Default filter is This Month. The older fixture is always in the
    // previous calendar month; the 5-day-old one is too on days 1–5, so the
    // expected count follows the calendar instead of assuming a run date.
    final inThisMonth = [
      _testToday,
      _testLastWeek,
      _testOlder,
    ].where(_inCurrentMonth).length;
    expect(_inCurrentMonth(_testOlder), isFalse);
    expect(find.text('Acme Supplies'), findsNWidgets(inThisMonth));

    await pickDateFilter(tester, 'This Week');

    // This week includes today and last week (within 7 days), but not older
    expect(find.text('Acme Supplies'), findsNWidgets(2));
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
      ..orders.items.add(_order(id: 'o1', createdAt: _testToday));
    await pump(tester, h);

    expect(find.text('Acme Supplies'), findsOneWidget);

    // Add a new order, then pull to refresh
    h.orders.items.add(_order(id: 'o2', createdAt: _testToday));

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

    // Refresh should show the new order
    expect(find.text('Acme Supplies'), findsNWidgets(2));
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

    // Preview modal should show
    expect(find.text('Direct Purchase Details'), findsOneWidget);
    expect(find.text('List Item'), findsOneWidget);
    expect(find.text('Payments'), findsOneWidget);
    expect(find.text('Received'), findsOneWidget);

    // Close preview
    await tester.tap(find.byIcon(CupertinoIcons.back));
    await tester.pumpAndSettle();

    expect(find.text('Direct Purchase Details'), findsNothing);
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

    expect(find.text('Order'), findsOneWidget);
    expect(find.text('DP-DP1'), findsWidgets);
    expect(find.text('Not applicable'), findsOneWidget);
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

  testWidgets('direct purchase payment preview shows method without invented amounts', (tester) async {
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
  });

  testWidgets('purchase order received tab shows actual posted receipt lines', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(
        _order(
          id: 'o-received',
          status: PurchaseOrderStatus.partiallyReceived,
          createdAt: _testToday,
          lines: [
            _poLine(
              id: 'line-received',
              orderId: 'o-received',
              productId: 'p1',
              ordered: 10000,
              received: 4000,
            ),
          ],
        ),
      )
      ..receipts.items.add(
        PurchaseReceipt(
          id: 'rcpt-001',
          orderId: 'o-received',
          storeId: 's1',
          receivedBy: 'u1',
          receivedAt: _testToday,
          notes: 'First delivery',
          lines: [
            const PurchaseReceiptLine(
              id: 'rcpt-line-001',
              receiptId: 'rcpt-001',
              orderLineId: 'line-received',
              productId: 'p1',
              quantityMilliunits: 4000,
              unitCostMinorUnits: 500,
            ),
          ],
        ),
      );
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Received').last);
    await tester.pumpAndSettle();

    expect(find.text('rcpt-001'), findsOneWidget);
    expect(find.text('First delivery'), findsOneWidget);
    // The collapsed card behind the preview and receipt details both show it.
    expect(find.text('Flour'), findsNWidgets(2));
    expect(find.text('4'), findsOneWidget);
  });

  testWidgets('purchase history fetches later pages only when needed', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.addAll(
        List.generate(
          201,
          (index) => _order(
            id: 'order-$index',
            createdAt: _testToday,
            lines: [
              _poLine(
                id: 'line-$index',
                orderId: 'order-$index',
                productId: 'p1',
              ),
            ],
          ),
        ),
      );
    await pump(tester, h);

    expect(h.orders.requestedOffsets, [0]);
    expect(find.text('Acme Supplies'), findsWidgets);

    await tester.drag(find.byType(ListView).first, const Offset(0, -5000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    await tester.pump();

    expect(h.orders.requestedOffsets, contains(20));
    expect(h.orders.requestedOffsets, isNot(contains(200)));
  });

  testWidgets('empty state supports pull-to-refresh', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    expect(h.orders.requestedOffsets, [0]);
    await tester.drag(
      find.byType(ListView).first,
      const Offset(0, 360),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    expect(h.orders.requestedOffsets, [0, 0]);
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
    expect(find.text('Purchase records will appear here'), findsOneWidget);
  });

  testWidgets('custom date filter opens picker and filters results', (
    tester,
  ) async {
    bigScreen(tester);
    // _testNow (not midnight): the filters compare with isAfter(dayStart),
    // so a purchase exactly at midnight would be excluded
    final h = _Harness()
      ..orders.items.addAll([
        _order(id: 'o1', createdAt: _testNow),
        _order(id: 'o2', createdAt: _testYesterday),
      ]);
    await pump(tester, h);

    expect(find.text('Acme Supplies'), findsNWidgets(2));

    // Open the date chip sheet and choose Custom.
    await tester.tap(find.text('This Month').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom').last);
    await tester.pumpAndSettle();

    // Picker opens - pick start date = today
    await tester.tap(find.text('Done').last);
    await tester.pumpAndSettle();

    // Pick end date = today
    await tester.tap(find.text('Done').last);
    await tester.pumpAndSettle();

    // Only today's purchase should show
    expect(find.text('Acme Supplies'), findsOneWidget);
  });

  testWidgets('date filter chip label follows the selected range', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(_order(id: 'o1', createdAt: _testToday));
    await pump(tester, h);

    // This Month is the default chip label.
    expect(find.text('This Month'), findsOneWidget);

    await pickDateFilter(tester, 'This Week');

    // The chip now reads This Week.
    expect(find.text('This Week'), findsOneWidget);
    expect(find.text('This Month'), findsNothing);
  });

  testWidgets('search clear button works', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.addAll([
        _order(id: 'o1', createdAt: _testToday),
        _order(id: 'o2', createdAt: _testYesterday),
      ]);
    await pump(tester, h);

    await tester.enterText(
      find.widgetWithText(TextField, 'Search purchases...'),
      'acme',
    );
    await tester.pumpAndSettle();

    expect(find.text('Acme Supplies'), findsNWidgets(2));

    await tester.tap(find.byIcon(CupertinoIcons.clear_circled_solid));
    await tester.pumpAndSettle();

    expect(find.text('Acme Supplies'), findsNWidgets(2));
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
    await tester.drag(listFinder, const Offset(0, -2000));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 2));

    // Second page loaded; list ends at 25 so no loader remains.
    expect(find.text('Product 20'), findsOneWidget);
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
  });
}
