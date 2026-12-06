import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:uuid/uuid.dart';
import 'package:pos_core/inventory.dart';

import 'package:wholesale_pos_app/features/inventory/inventory_screen.dart';
import 'package:wholesale_pos_app/features/purchasing/purchasing_screen.dart';

// ---------------------------------------------------------------------------
// Fakes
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
    return DirectPurchase(
      id: purchaseId ?? 'dp-new',
      storeId: storeId,
      paymentMethod: paymentMethod,
      status: 'POSTED',
      purchasedBy: userId,
      purchasedAt: DateTime(2026, 1, 6),
      createdAt: DateTime(2026, 1, 6),
      lines: const [],
    );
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
  }) async => const [];

  @override
  Future<DirectPurchase?> getPurchase(String id) async => null;

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(String purchaseId) async =>
      const [];
}

class FakeInventoryRepo implements InventoryRepository {
  FakeInventoryRepo({required this.stores});
  final List<Store> stores;

  @override
  Future<List<Store>> getStores() async => List.of(stores);
  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async => [];
  @override
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async => (const <InventoryItem>[], null);
  @override
  Future<void> createStore(String name) async {}
  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {}
  @override
  Future<void> deleteStore(String id) async {}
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

final _now = DateTime(2026, 1, 1);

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
  createdAt: _now,
  updatedAt: _now,
);

Store _store(String id, String name) =>
    Store(id: id, name: name, createdAt: _now, updatedAt: _now);

Product _product(String id, String name) => Product(
  id: id,
  name: name,
  code: '',
  unit: 'Pc',
  sellingPriceMinorUnits: 1000,
  boughtPriceMinorUnits: 600,
  createdAt: _now,
  updatedAt: _now,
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
}) => PurchaseOrder(
  id: id,
  supplierId: supplierId,
  storeId: storeId,
  status: status,
  createdBy: 'u1',
  createdAt: _now,
  updatedAt: _now,
  lines: lines ?? [_poLine(id: 'l1', orderId: id, productId: 'p1')],
);

PurchaseReceipt _receipt({
  String id = 'r1',
  String orderId = 'o1',
  String storeId = 's1',
  List<PurchaseReceiptLine>? lines,
}) => PurchaseReceipt(
  id: id,
  orderId: orderId,
  storeId: storeId,
  receivedBy: 'u1',
  receivedAt: DateTime(2026, 1, 3),
  lines:
      lines ??
      [
        PurchaseReceiptLine(
          id: 'rl1',
          receiptId: id,
          orderLineId: 'l1',
          productId: 'p1',
          quantityMilliunits: 3000,
          unitCostMinorUnits: 500,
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

  Widget wrap() => MaterialApp(
    home: PurchasingScreen(
      supplierRepository: suppliers,
      purchaseOrderRepository: orders,
      purchaseReceiptRepository: receipts,
      inventoryRepository: FakeInventoryRepo(
        stores: [_store('s1', 'Main'), _store('s2', 'Branch')],
      ),
      productRepository: products,
      directPurchaseRepository: directPurchases,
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

  Future<void> pickDropdown(
    WidgetTester tester,
    int index,
    String option,
  ) async {
    await tester.tap(find.byType(DropdownButtonFormField<String>).at(index));
    await tester.pumpAndSettle();
    await tester.tap(find.text(option).last);
    await tester.pumpAndSettle();
  }

  // ------------------------------ Suppliers ------------------------------

  testWidgets('suppliers tab lists suppliers and search filters', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()..suppliers.items.add(_supplier('sup2', 'Beta Foods'));
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();

    expect(find.text('Acme Supplies'), findsOneWidget);
    expect(find.text('Beta Foods'), findsOneWidget);

    await tester.enterText(
      find.widgetWithText(TextField, 'Search suppliers'),
      'beta',
    );
    await tester.pumpAndSettle();
    expect(find.text('Acme Supplies'), findsNothing);
    expect(find.text('Beta Foods'), findsOneWidget);
  });

  testWidgets('supplier create requires a name', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Create supplier'));
    await tester.pumpAndSettle();

    expect(find.text('Supplier name is required.'), findsOneWidget);
    expect(h.suppliers.creates, 0);
  });

  testWidgets('supplier create posts to the repository', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Name *'),
      '  Gamma Traders  ',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Phone'),
      '0911223344',
    );
    await tester.tap(find.text('Create supplier'));
    await tester.pumpAndSettle();

    expect(h.suppliers.creates, 1);
    expect(h.suppliers.lastCreatedName, '  Gamma Traders  ');
    expect(find.text('Gamma Traders'), findsOneWidget);
  });

  testWidgets('supplier edit updates through the repository', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Acme Supplies'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Name *'),
      'Acme Wholesale',
    );
    await tester.tap(find.text('Save changes'));
    await tester.pumpAndSettle();

    expect(h.suppliers.updates, 1);
    expect(find.text('Acme Wholesale'), findsOneWidget);
  });

  testWidgets('archiving a supplier asks for confirmation', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Acme Supplies'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Archive'));
    await tester.pumpAndSettle();

    // Confirmation dialog appears; nothing archived yet.
    expect(find.text('Archive Acme Supplies?'), findsOneWidget);
    expect(h.suppliers.archives, 0);

    await tester.tap(find.text('Archive').last);
    await tester.pumpAndSettle();
    expect(h.suppliers.archives, 1);
    expect(h.suppliers.items.first.isArchived, isTrue);
  });

  testWidgets('archived suppliers leave the active list', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..suppliers.items.add(_supplier('sup2', 'Beta Foods', archived: true));
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();

    expect(find.text('Acme Supplies'), findsOneWidget);
    expect(find.text('Beta Foods'), findsNothing);

    await tester.tap(find.text('Archived'));
    await tester.pumpAndSettle();
    expect(find.text('Beta Foods'), findsOneWidget);
  });

  testWidgets('supplier repository failure stays in the dialog', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()..suppliers.failNext = true;
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Name *'),
      'Failing Supplier',
    );
    await tester.tap(find.text('Create supplier'));
    await tester.pumpAndSettle();

    expect(find.textContaining('repository failure'), findsOneWidget);
    // Dialog is still open with the entered value preserved.
    expect(find.text('New supplier'), findsOneWidget);
    expect(h.suppliers.creates, 0);
  });

  testWidgets('empty supplier list shows an empty state', (tester) async {
    bigScreen(tester);
    final h = _Harness()..suppliers.items.clear();
    await pump(tester, h);
    await tester.tap(find.text('Suppliers'));
    await tester.pumpAndSettle();

    expect(find.text('No suppliers yet'), findsOneWidget);
  });

  // --------------------------- Purchase orders ---------------------------

  testWidgets('order form requires supplier and store', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    await tester.tap(find.text('New order'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create draft order'));
    await tester.pumpAndSettle();

    expect(find.text('Pick a supplier.'), findsOneWidget);
    expect(h.orders.creates, 0);
  });

  testWidgets('create draft order with multiple lines', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    await tester.tap(find.text('New order'));
    await tester.pumpAndSettle();

    // Dropdowns: 0 = supplier, 1 = store.
    await pickDropdown(tester, 0, 'Acme Supplies');
    await pickDropdown(tester, 1, 'Main');

    // First line is pre-added; product dropdown is index 2
    // (supplier, store, line product).
    await tester.tap(find.byType(DropdownButtonFormField<String>).at(2));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour (Pc)').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Qty').first, '10');
    await tester.enterText(
      find.widgetWithText(TextField, 'Unit cost').first,
      '50',
    );

    await tester.tap(find.text('Add line'));
    await tester.pumpAndSettle();

    // Second line card: product dropdown is the 3rd DropdownButtonFormField
    // on screen (supplier, store, line1 product, line2 product).
    await tester.tap(find.byType(DropdownButtonFormField<String>).at(3));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sugar (Pc)').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Qty').last, '2.5');
    await tester.enterText(
      find.widgetWithText(TextField, 'Unit cost').last,
      '20',
    );

    await tester.scrollUntilVisible(
      find.text('Create draft order'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Create draft order'));
    await tester.pumpAndSettle();

    expect(h.orders.creates, 1);
    final lines = h.orders.lastCreateLines!;
    expect(lines.length, 2);
    expect(lines[0].productId, 'p1');
    expect(lines[0].orderedMilliunits, 10000);
    expect(lines[0].unitCostMinorUnits, 5000);
    expect(lines[1].productId, 'p2');
    expect(lines[1].orderedMilliunits, 2500);
    expect(lines[1].unitCostMinorUnits, 2000);
  });

  testWidgets('archived suppliers cannot be picked for new orders', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..suppliers.items.add(_supplier('sup2', 'Beta Foods', archived: true));
    await pump(tester, h);

    await tester.tap(find.text('New order'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String>).first);
    await tester.pumpAndSettle();

    expect(find.text('Acme Supplies'), findsWidgets);
    expect(find.text('Beta Foods (archived)'), findsNothing);
    expect(find.text('Beta Foods'), findsNothing);
  });

  testWidgets('order detail shows lines, totals and submits', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(_order(status: PurchaseOrderStatus.draft));
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();

    expect(find.text('Flour'), findsOneWidget);
    expect(find.textContaining('Ordered 10'), findsOneWidget);
    expect(find.text('Order total'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Submit order'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Submit order'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Submit').last);
    await tester.pumpAndSettle();

    expect(h.orders.submits, 1);
    expect(h.orders.items.first.status, PurchaseOrderStatus.ordered);
  });

  testWidgets('draft order can be edited', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(_order(status: PurchaseOrderStatus.draft));
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Edit draft'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Edit draft'));
    await tester.pumpAndSettle();

    // Form is prefilled; bump the quantity and save.
    await tester.enterText(find.widgetWithText(TextField, 'Qty').first, '20');
    await tester.scrollUntilVisible(
      find.text('Save draft'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Save draft'));
    await tester.pumpAndSettle();

    expect(h.orders.updates, 1);
    expect(h.orders.lastUpdateLines!.first.orderedMilliunits, 20000);
  });

  testWidgets('cancelling captures a reason', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(_order(status: PurchaseOrderStatus.ordered));
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Cancel order'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Cancel order'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(TextField, 'Reason (optional)'),
      'supplier discontinued',
    );
    await tester.tap(find.text('Cancel order').last);
    await tester.pumpAndSettle();

    expect(h.orders.cancels, 1);
    expect(h.orders.lastCancelReason, 'supplier discontinued');
    expect(h.orders.items.first.status, PurchaseOrderStatus.cancelled);
  });

  testWidgets('ordered orders cannot be edited or submitted again', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(_order(status: PurchaseOrderStatus.ordered));
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Receipts (0)'),
      200,
      scrollable: find.byType(Scrollable).first,
    );

    expect(find.text('Edit draft'), findsNothing);
    expect(find.text('Submit order'), findsNothing);
    expect(find.text('Receive stock'), findsOneWidget);
  });

  testWidgets('partially received order shows progress', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(
        _order(
          status: PurchaseOrderStatus.partiallyReceived,
          lines: [
            _poLine(
              id: 'l1',
              orderId: 'o1',
              productId: 'p1',
              ordered: 10000,
              received: 4000,
            ),
          ],
        ),
      );
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Received 4'), findsOneWidget);
    expect(find.textContaining('Outstanding 6'), findsOneWidget);
    expect(find.text('Partially received'), findsWidgets);
  });

  testWidgets('cancelled order keeps its receipt history', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(
        _order(
          status: PurchaseOrderStatus.cancelled,
          lines: [
            _poLine(id: 'l1', orderId: 'o1', productId: 'p1', received: 3000),
          ],
        ),
      )
      ..receipts.items.add(_receipt());
    await pump(tester, h);

    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Receipts (1)'),
      200,
      scrollable: find.byType(Scrollable).first,
    );

    expect(find.textContaining('1 line'), findsWidgets);
    expect(find.text('Receive stock'), findsNothing);
    expect(find.text('Cancel order'), findsNothing);
  });

  testWidgets('order list filters by status', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.addAll([
        _order(id: 'o1', status: PurchaseOrderStatus.draft),
        _order(id: 'o2', status: PurchaseOrderStatus.ordered),
      ]);
    // Two orders share the same supplier/date title; disambiguate by count.
    await pump(tester, h);

    expect(find.text('Acme Supplies · 2026-01-01'), findsNWidgets(2));
    await tester.tap(find.text('Draft').first);
    await tester.pumpAndSettle();
    expect(find.text('Acme Supplies · 2026-01-01'), findsOneWidget);
  });

  // ------------------------------ Receiving ------------------------------

  Future<void> openReceiving(WidgetTester tester, _Harness h) async {
    h.orders.items.add(_order(status: PurchaseOrderStatus.ordered));
    await pump(tester, h);
    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Receive stock'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Receive stock'));
    await tester.pumpAndSettle();
  }

  testWidgets('partial receipt posts through the repository', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await openReceiving(tester, h);

    await tester.enterText(
      find.widgetWithText(TextField, 'Qty received now'),
      '3',
    );
    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(h.receipts.posts, 1);
    expect(h.receipts.lastOrderId, 'o1');
    expect(h.receipts.lastStoreId, 's1');
    expect(h.receipts.lastLines!.single.quantityMilliunits, 3000);
    expect(h.receipts.lastReceiptId, isNotNull);
    // Back on the order detail, refreshed.
    expect(find.text('Purchase order'), findsOneWidget);
  });

  testWidgets('receiving a subset of lines is allowed', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    h.orders.items.add(
      _order(
        status: PurchaseOrderStatus.ordered,
        lines: [
          _poLine(id: 'l1', orderId: 'o1', productId: 'p1'),
          _poLine(id: 'l2', orderId: 'o1', productId: 'p2'),
        ],
      ),
    );
    await pump(tester, h);
    await tester.tap(find.text('Acme Supplies · 2026-01-01'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Receive stock'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Receive stock'));
    await tester.pumpAndSettle();

    // Only fill the second line's quantity.
    await tester.enterText(
      find.widgetWithText(TextField, 'Qty received now').last,
      '1',
    );
    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(h.receipts.posts, 1);
    expect(h.receipts.lastLines!.single.orderLineId, 'l2');
    expect(h.receipts.lastLines!.single.quantityMilliunits, 1000);
  });

  testWidgets('over-receiving is blocked before posting', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await openReceiving(tester, h);

    await tester.enterText(
      find.widgetWithText(TextField, 'Qty received now'),
      '11',
    );
    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(find.textContaining('outstanding'), findsOneWidget);
    expect(h.receipts.posts, 0);
  });

  testWidgets('posting with no quantities is blocked', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await openReceiving(tester, h);

    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(
      find.text('Enter a quantity for at least one line.'),
      findsOneWidget,
    );
    expect(h.receipts.posts, 0);
  });

  testWidgets('destination override requires a reason', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await openReceiving(tester, h);

    await tester.enterText(
      find.widgetWithText(TextField, 'Qty received now'),
      '2',
    );
    // Switch destination to Branch.
    await pickDropdown(tester, 0, 'Branch');

    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(find.textContaining('override reason'), findsOneWidget);
    expect(h.receipts.posts, 0);

    await tester.enterText(
      find.widgetWithText(TextField, 'Override reason *'),
      'goods diverted to branch',
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(h.receipts.posts, 1);
    expect(h.receipts.lastStoreId, 's2');
    expect(h.receipts.lastOverrideReason, 'goods diverted to branch');
  });

  testWidgets('duplicate receipt submit is suppressed', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    final gate = Completer<void>();
    h.receipts.postGate = gate.future;
    await openReceiving(tester, h);

    await tester.enterText(
      find.widgetWithText(TextField, 'Qty received now'),
      '2',
    );
    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pump();
    await tester.tap(find.text('Post receipt'), warnIfMissed: false);
    gate.complete();
    await tester.pumpAndSettle();

    expect(h.receipts.posts, 1);
  });

  testWidgets('receipt repository failure shows an error', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await openReceiving(tester, h);
    h.receipts.failNext = true;

    await tester.enterText(
      find.widgetWithText(TextField, 'Qty received now'),
      '2',
    );
    await tester.scrollUntilVisible(
      find.text('Post receipt'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post receipt'));
    await tester.pumpAndSettle();

    expect(find.textContaining('repository failure'), findsWidgets);
    expect(h.receipts.posts, 0);
    // Still on the receiving screen — no false success navigation.
    expect(find.text('Post receipt'), findsOneWidget);
  });

  // --------------------------- Receipts / misc ---------------------------

  testWidgets('receipts tab lists posted receipts with detail', (tester) async {
    bigScreen(tester);
    final h = _Harness()
      ..orders.items.add(_order())
      ..receipts.items.add(_receipt());
    await pump(tester, h);

    await tester.tap(find.text('Receipts'));
    await tester.pumpAndSettle();

    expect(find.textContaining('1 line'), findsOneWidget);

    await tester.tap(find.textContaining('1 line'));
    await tester.pumpAndSettle();

    expect(find.text('Goods receipt'), findsOneWidget);
    expect(find.text('Flour'), findsOneWidget);
    expect(find.textContaining('immutable'), findsOneWidget);
  });

  testWidgets('empty receipts tab shows an empty state', (tester) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);
    await tester.tap(find.text('Receipts'));
    await tester.pumpAndSettle();

    expect(find.text('No receipts yet'), findsOneWidget);
  });

  testWidgets('purchasing entry point only renders with repositories', (
    tester,
  ) async {
    bigScreen(tester);
    // Without procurement repositories the inventory header shows no
    // purchasing button.
    await tester.pumpWidget(
      MaterialApp(
        home: InventoryScreen(
          repository: FakeInventoryRepo(stores: [_store('s1', 'Main')]),
          currentUser: _user(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(CupertinoIcons.bag_fill), findsNothing);

    // With them, the entry point appears.
    final h = _Harness();
    await tester.pumpWidget(
      MaterialApp(
        home: InventoryScreen(
          repository: FakeInventoryRepo(stores: [_store('s1', 'Main')]),
          currentUser: _user(),
          supplierRepository: h.suppliers,
          purchaseOrderRepository: h.orders,
          purchaseReceiptRepository: h.receipts,
          productRepository: h.products,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(CupertinoIcons.bag_fill), findsOneWidget);
  });

  // ------------------------- Direct purchase -----------------------------

  testWidgets('Direct purchase entry point opens the items screen', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    await tester.tap(find.text('Direct purchase'));
    await tester.pumpAndSettle();

    expect(find.text('Purchase Items'), findsOneWidget);
    expect(find.text('Select Item'), findsOneWidget);
    expect(find.text('Add Item'), findsOneWidget);

    // The screen received the catalogue loaded by PurchasingScreen.
    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    expect(find.text('Flour'), findsOneWidget);
    expect(find.text('Sugar'), findsOneWidget);
  });

  testWidgets('Direct purchase entry point is hidden without the repository', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await tester.pumpWidget(
      MaterialApp(
        home: PurchasingScreen(
          supplierRepository: h.suppliers,
          purchaseOrderRepository: h.orders,
          purchaseReceiptRepository: h.receipts,
          inventoryRepository: FakeInventoryRepo(
            stores: [_store('s1', 'Main')],
          ),
          productRepository: h.products,
          currentUser: _user(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Direct purchase'), findsNothing);
    // The rest of the hub is unaffected.
    expect(find.text('Purchasing'), findsOneWidget);
    expect(find.text('Orders'), findsWidgets);
  });

  testWidgets('backing out of Direct purchase shows no success notice', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    await tester.tap(find.text('Direct purchase'));
    await tester.pumpAndSettle();
    expect(find.text('Purchase Items'), findsOneWidget);

    // Back out without posting: the flow returns no result, so the hub
    // must NOT claim a purchase was recorded.
    await tester.tap(find.byIcon(CupertinoIcons.back));
    await tester.pumpAndSettle();

    expect(find.text('Purchase Items'), findsNothing);
    expect(find.text('Purchase recorded.'), findsNothing);
    expect(h.directPurchases.creates, 0);
  });

  testWidgets('completed Direct purchase shows the recorded notice', (
    tester,
  ) async {
    bigScreen(tester);
    final h = _Harness();
    await pump(tester, h);

    await tester.tap(find.text('Direct purchase'));
    await tester.pumpAndSettle();

    // Step 1: one item row.
    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '2');
    await tester.enterText(fields.at(1), '10.50');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();

    // Step 2: store.
    await tester.tap(find.text('Main'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();

    // Step 3: payment + confirm.
    await tester.tap(find.text('Cash'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm Purchase'));
    await tester.pumpAndSettle();

    expect(h.directPurchases.creates, 1);
    expect(find.text('Purchase recorded.'), findsOneWidget);
  });
}
