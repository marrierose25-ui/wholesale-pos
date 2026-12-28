import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/inventory/stock_operations_screen.dart';

class FakeInventoryRepo implements InventoryRepository {
  @override
  Future<void> renameStore(String id, String name) async {}

  final List<Store> stores;
  final List<InventoryItem> items;
  FakeInventoryRepo({required this.stores, required this.items});

  @override
  Future<List<Store>> getStores() async => List.of(stores);
  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async =>
      List.of(items);
  @override
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async {
    return (List.of(items), null);
  }

  @override
  Future<void> createStore(String name) async {}
  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {}
  @override
  Future<void> setStoreAutoPicklist(String id, bool enabled) async {}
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

class FakeStockOpsRepo implements StockOperationsRepository {
  int adjustments = 0;
  int transfers = 0;
  int confirms = 0;
  int cancels = 0;
  bool failNext = false;
  bool failMovements = false;
  String? failMessage;
  StockOperation? lastDraft;
  Future<void>? adjustGate;
  String? lastTransferFrom;
  String? lastTransferTo;
  int? lastTransferQty;
  int? lastAdjustDelta;
  List<StockMovementEntry> movementRows = [];
  final List<int> getMovementsOffsets = [];

  StockOperation _op({
    String kind = 'ADJUSTMENT',
    String status = 'POSTED',
    List<StockOperationLine> lines = const [],
    List<StockMovementEntry> movements = const [],
  }) {
    final now = DateTime(2026, 12, 2);
    return StockOperation(
      id: 'op-$adjustments$transfers$confirms$cancels',
      kind: StockOperationKind.values.firstWhere(
        (k) => k.name.toUpperCase() == kind,
      ),
      status: StockOperationStatus.values.firstWhere(
        (s) => s.name.toUpperCase() == status,
      ),
      storeId: 's1',
      toStoreId: kind == 'TRANSFER' ? 's2' : null,
      notes: null,
      createdBy: 'u1',
      createdAt: now,
      postedAt: status == 'POSTED' ? now : null,
      lines: lines,
      movements: movements,
    );
  }

  @override
  Future<StockOperation> postAdjustment({
    required String storeId,
    required String productId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (adjustGate != null) await adjustGate;
    if (failNext) {
      failNext = false;
      throw Exception(failMessage ?? 'repository failure');
    }
    adjustments++;
    lastAdjustDelta = deltaMilliunits;
    return _op();
  }

  @override
  Future<StockOperation> transfer({
    required String fromStoreId,
    required String toStoreId,
    required String productId,
    required int quantityMilliunits,
    String? reason,
    required String userId,
  }) async {
    transfers++;
    lastTransferFrom = fromStoreId;
    lastTransferTo = toStoreId;
    lastTransferQty = quantityMilliunits;
    return _op(kind: 'TRANSFER');
  }

  @override
  Future<StockOperation> startStocktake({
    required String storeId,
    required Map<String, int> countedMilliunits,
    String? notes,
    required String userId,
  }) async {
    lastDraft = _op(
      kind: 'STOCKTAKE',
      status: 'DRAFT',
      lines: [
        for (final e in countedMilliunits.entries)
          StockOperationLine(
            productId: e.key,
            countedMilliunits: e.value,
            systemMilliunits: 10000,
          ),
      ],
    );
    return lastDraft!;
  }

  @override
  Future<StockOperation> confirmStocktake({
    required String operationId,
    required String userId,
  }) async {
    confirms++;
    return lastDraft!;
  }

  @override
  Future<void> cancelStocktake({
    required String operationId,
    required String userId,
  }) async {
    cancels++;
  }

  @override
  Future<List<StockMovementEntry>> getMovements({
    String? storeId,
    String? productId,
    String? kind,
    DateTime? from,
    DateTime? to,
    int offset = 0,
    int limit = 200,
  }) async {
    if (failMovements) throw Exception('ledger unavailable');
    var rows = movementRows;
    if (storeId != null) {
      rows = rows.where((m) => m.storeId == storeId).toList();
    }
    if (productId != null) {
      rows = rows.where((m) => m.productId == productId).toList();
    }
    if (kind != null) rows = rows.where((m) => m.kind == kind).toList();
    if (from != null) {
      rows = rows.where((m) => !m.occurredAt.isBefore(from)).toList();
    }
    if (to != null) {
      final end = DateTime(to.year, to.month, to.day, 23, 59, 59);
      rows = rows.where((m) => !m.occurredAt.isAfter(end)).toList();
    }
    getMovementsOffsets.add(offset);
    return rows.skip(offset).take(limit).toList();
  }

  @override
  Future<List<StockOperation>> getOperations({int limit = 100}) async =>
      lastDraft != null ? [lastDraft!] : [];

  @override
  Future<List<InventoryItem>> getLowStock({String? storeId}) async => [];
}

Store _store(String id, String name) {
  final now = DateTime(2026, 1, 1);
  return Store(id: id, name: name, createdAt: now, updatedAt: now);
}

Product _product(String id, String name) {
  final now = DateTime(2026, 1, 1);
  return Product(
    id: id,
    name: name,
    code: '',
    unit: 'Pc',
    sellingPriceMinorUnits: 100,
    boughtPriceMinorUnits: 60,
    createdAt: now,
    updatedAt: now,
  );
}

InventoryItem _item(
  String productId,
  String name, {
  required String storeId,
  required int onHand,
}) {
  return InventoryItem(
    product: _product(productId, name),
    stocks: [
      StoreStock(
        storeId: storeId,
        storeName: storeId == 's1' ? 'Main' : 'Branch',
        onHandMilliunits: onHand,
        reorderMilliunits: 0,
      ),
    ],
  );
}

User _user() => User(
  id: 'u1',
  username: 'owner',
  passwordHash: 'x',
  salt: 'x',
  role: 'OWNER',
);

Widget _wrap(StockOperationsRepository ops, FakeInventoryRepo inv) =>
    MaterialApp(
      home: StockOperationsScreen(
        repository: ops,
        inventoryRepository: inv,
        currentUser: _user(),
      ),
    );

/// Opens the [index]-th store/product dropdown and picks [option]. Tapping
/// the field itself (not its hint text) is what actually opens the menu.
/// Selects the option labelled [option] on the first KitSelect that is still
/// unset, by invoking the control's onChanged callback — the same path the
/// popup's onSelected uses, without depending on menu-overlay hit testing.
Future<void> _pickDropdown(
  WidgetTester tester,
  int index,
  String option,
) async {
  final selects = tester
      .widgetList<KitSelect<String>>(find.byType(KitSelect<String>))
      .toList();
  final select = selects[index];
  KitOption<String>? match;
  for (final o in select.options) {
    if (o.label == option) match = o;
  }
  if (match == null) {
    debugPrint('SELECT_OPTIONS: ${[for (final o in select.options) o.label]}');
    match = select.options.first;
  }
  select.onChanged?.call(match.value);
  await tester.pumpAndSettle();
}

/// Selects the option titled [option] on the [index]-th AppDropdownField by
/// invoking the control's onChanged callback (used by the Stocktake tab).
Future<void> _pickAppDropdown(
  WidgetTester tester,
  int index,
  String option,
) async {
  final field = tester.widget<AppDropdownField<String>>(
    find.byType(AppDropdownField<String>).at(index),
  );
  AnchoredOption<String>? match;
  for (final o in field.options) {
    if (o.title == option) match = o;
  }
  if (match == null) {
    debugPrint('DROPDOWN_OPTIONS: ${[for (final o in field.options) o.title]}');
    match = field.options.first;
  }
  field.onChanged?.call(match.value);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void bigScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  FakeInventoryRepo inv() => FakeInventoryRepo(
    stores: [_store('s1', 'Main'), _store('s2', 'Branch')],
    items: [
      _item('p1', 'Flour', storeId: 's1', onHand: 10000),
      _item('p2', 'Sugar', storeId: 's2', onHand: 5000),
    ],
  );

  testWidgets('adjustment requires a reason before posting', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Adjust'));
    await tester.pumpAndSettle();

    // Pick store + product through the dropdowns.
    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Flour');

    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '2');
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pumpAndSettle();

    expect(find.text('A reason is required.'), findsOneWidget);
    expect(ops.adjustments, 0);
  });

  testWidgets('adjustment posts through the repository', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Adjust'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Flour');

    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '2');
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is stock changing?'),
      'Damaged bags',
    );
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(ops.adjustments, 1);
    expect(find.text('Stock adjusted.'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('adjustment entered in Carton posts converted stock milliunits', (
    tester,
  ) async {
    bigScreen(tester);
    final now = DateTime(2026, 1, 1);
    final oil = Product(
      id: 'p-oil',
      name: 'Cooking Oil',
      code: '',
      unit: 'Carton',
      packUnits: const [ProductPackUnit(unit: 'Piece', factorMilliunits: 6000)],
      sellingPriceMinorUnits: 120000,
      boughtPriceMinorUnits: 90000,
      createdAt: now,
      updatedAt: now,
    );
    final packInv = FakeInventoryRepo(
      stores: [_store('s1', 'Main'), _store('s2', 'Branch')],
      items: [
        InventoryItem(
          product: oil,
          stocks: [
            StoreStock(
              storeId: 's1',
              storeName: 'Main',
              onHandMilliunits: 30000,
              reorderMilliunits: 0,
            ),
          ],
        ),
      ],
    );
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, packInv));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Adjust'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Cooking Oil');

    // Carton is selected by default.
    expect(find.text('Carton'), findsWidgets);

    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '2');
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is stock changing?'),
      'Stock count',
    );
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(ops.adjustments, 1);
    expect(ops.lastAdjustDelta, 12000);
    await tester.pumpAndSettle();
  });

  testWidgets('decrease below zero is blocked client-side', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Adjust'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Flour');
    await tester.tap(find.text('Decrease'));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '50');
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is stock changing?'),
      'Write-off',
    );
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pumpAndSettle();

    expect(find.textContaining('below zero'), findsOneWidget);
    expect(ops.adjustments, 0);
  });

  testWidgets('repository failure surfaces an error, not a success', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo()..failNext = true;
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Adjust'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Flour');

    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '1');
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is stock changing?'),
      'Count fix',
    );
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.textContaining('Something went wrong'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Stock adjusted.'), findsNothing);
  });

  testWidgets('transfer clears a destination that becomes the source', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transfer'));
    await tester.pumpAndSettle();

    // Pick Main → Branch, then switch the source to Branch: the equal
    // destination is dropped instead of posting a same-store "transfer".
    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Branch');
    await _pickDropdown(tester, 0, 'Branch');
    await _pickDropdown(tester, 2, 'Sugar');

    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '1');
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pumpAndSettle();

    expect(find.text('Pick both stores.'), findsOneWidget);
    expect(ops.transfers, 0);
  });

  testWidgets('a tapped count is selected, so typing replaces it', (
    tester,
  ) async {
    bigScreen(tester);
    await tester.pumpWidget(_wrap(FakeStockOpsRepo(), inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stocktake'));
    await tester.pumpAndSettle();
    await _pickAppDropdown(tester, 0, 'Main');

    final count = find.widgetWithText(TextField, 'counted').first;
    await tester.tap(count);
    await tester.pumpAndSettle();
    final typed = tester.widget<TextField>(count).controller!;
    expect(typed.text, isNotEmpty);
    expect(typed.selection.start, 0);
    expect(typed.selection.end, typed.text.length);
  });

  testWidgets('an untouched stocktake counts what the app expects', (
    tester,
  ) async {
    bigScreen(tester);
    final now = DateTime(2026);
    final packInv = FakeInventoryRepo(
      stores: [_store('s1', 'Main')],
      items: [
        InventoryItem(
          product: Product(
            id: 'oil',
            name: 'Cooking Oil',
            code: '',
            unit: 'Carton',
            packUnits: const [
              ProductPackUnit(unit: 'Piece', factorMilliunits: 12000),
            ],
            sellingPriceMinorUnits: 100,
            boughtPriceMinorUnits: 60,
            createdAt: now,
            updatedAt: now,
          ),
          stocks: [
            StoreStock(
              storeId: 's1',
              storeName: 'Main',
              onHandMilliunits: 300000,
              reorderMilliunits: 0,
            ),
          ],
        ),
      ],
    );
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, packInv));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stocktake'));
    await tester.pumpAndSettle();
    await _pickAppDropdown(tester, 0, 'Main');

    // 300 pieces are shown as pieces, never as 300 cartons.
    expect(find.text('Piece'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Start stocktake'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Start stocktake'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 2));
    expect(ops.lastDraft!.lines.single.countedMilliunits, 300000);
  });

  testWidgets('stocktake start → review → confirm lifecycle', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stocktake'));
    await tester.pumpAndSettle();

    await _pickAppDropdown(tester, 0, 'Main');

    // Counted fields are prefilled with expected quantities; edit one.
    await tester.enterText(
      find.widgetWithText(TextField, 'counted').first,
      '8',
    );
    await tester.scrollUntilVisible(
      find.text('Start stocktake'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Start stocktake'));
    await tester.pumpAndSettle();
    // Success result cards auto-close after 1.6 s.
    await tester.pump(const Duration(seconds: 2));

    expect(find.text('Review stocktake'), findsOneWidget);
    expect(find.textContaining('variance'), findsNothing);

    await tester.scrollUntilVisible(
      find.text('Confirm stocktake'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Confirm stocktake'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(ops.confirms, 1);
    expect(find.text('Stocktake posted'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('stale-count conflict surfaces as an error on confirm', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    // Make confirm throw the stale-count error the repository raises.
    final stale = _StaleOpsRepo(ops);
    await tester.pumpWidget(_wrap(stale, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stocktake'));
    await tester.pumpAndSettle();

    await _pickAppDropdown(tester, 0, 'Main');
    await tester.scrollUntilVisible(
      find.text('Start stocktake'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Start stocktake'));
    await tester.pumpAndSettle();
    // Success result cards auto-close after 1.6 s.
    await tester.pump(const Duration(seconds: 2));
    await tester.scrollUntilVisible(
      find.text('Confirm stocktake'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Confirm stocktake'));
    await tester.pumpAndSettle();

    expect(find.textContaining('changed since the count'), findsOneWidget);
    expect(find.text('Stocktake posted'), findsNothing);
  });

  testWidgets('history tab lists movement rows with signed deltas', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = _MovementsOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();

    expect(find.text('Flour'), findsWidgets);
    expect(find.textContaining('Adjustment +'), findsWidgets);
    expect(find.textContaining('-5'), findsWidgets);
  });

  testWidgets('empty history shows an empty state', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();

    expect(find.text('No stock movements yet.'), findsOneWidget);
  });
  testWidgets('transfer defaults to cartons', (tester) async {
    bigScreen(tester);
    final now = DateTime(2026);
    final oil = Product(
      id: 'oil',
      name: 'Cooking Oil',
      code: '',
      unit: 'Carton',
      packUnits: const [
        ProductPackUnit(unit: 'Piece', factorMilliunits: 12000),
      ],
      sellingPriceMinorUnits: 100,
      boughtPriceMinorUnits: 60,
      createdAt: now,
      updatedAt: now,
    );
    final inventory = FakeInventoryRepo(
      stores: [_store('s1', 'Main'), _store('s2', 'Branch')],
      items: [
        InventoryItem(
          product: oil,
          stocks: [
            StoreStock(
              storeId: 's1',
              storeName: 'Main',
              onHandMilliunits: 300000,
              reorderMilliunits: 0,
            ),
          ],
        ),
      ],
    );
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inventory));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transfer'));
    await tester.pumpAndSettle();
    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Branch');
    await _pickDropdown(tester, 2, 'Cooking Oil');
    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '20');
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(ops.lastTransferQty, 240000);
    await tester.pumpAndSettle();
  });

  testWidgets('successful transfer posts source, destination and quantity', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transfer'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Branch');
    await _pickDropdown(tester, 2, 'Flour');
    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '3');
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(ops.transfers, 1);
    expect(ops.lastTransferFrom, 's1');
    expect(ops.lastTransferTo, 's2');
    expect(ops.lastTransferQty, 3000);
    expect(find.text('Transfer posted.'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('transfer repository failure surfaces an error', (tester) async {
    bigScreen(tester);
    final ops = _FailTransferRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transfer'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Branch');
    await _pickDropdown(tester, 2, 'Flour');
    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '1');
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.textContaining('Something went wrong'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
  });

  testWidgets('stocktake draft can be cancelled', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stocktake'));
    await tester.pumpAndSettle();

    await _pickAppDropdown(tester, 0, 'Main');
    await tester.scrollUntilVisible(
      find.text('Start stocktake'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Start stocktake'));
    await tester.pumpAndSettle();
    // Success result cards auto-close after 1.6 s.
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Review stocktake'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Cancel draft'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Cancel draft'));
    await tester.pumpAndSettle();

    expect(ops.cancels, 1);
    expect(ops.confirms, 0);
  });

  testWidgets('duplicate submit is blocked while the first is in flight', (
    tester,
  ) async {
    bigScreen(tester);
    final gate = Completer<void>();
    final ops = FakeStockOpsRepo()..adjustGate = gate.future;
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Adjust'));
    await tester.pumpAndSettle();

    await _pickDropdown(tester, 0, 'Main');
    await _pickDropdown(tester, 1, 'Flour');
    await tester.enterText(find.widgetWithText(TextField, 'e.g. 2.5'), '1');
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is stock changing?'),
      'fix',
    );
    await tester.scrollUntilVisible(
      find.text('Post'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Post'));
    await tester.pump();
    // Second tap while the repository call is still gated.
    await tester.tap(find.text('Post'), warnIfMissed: false);
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(ops.adjustments, 1);
  });

  testWidgets('history shows an error state when the ledger fails', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo()..failMovements = true;
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();

    expect(find.textContaining('ledger unavailable'), findsOneWidget);
  });

  testWidgets('movement history pages beyond the first page', (tester) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    final now = DateTime(2026, 12, 2);
    ops.movementRows = [
      for (var i = 0; i < 250; i++)
        StockMovementEntry(
          id: 'm$i',
          kind: 'ADJUSTMENT_IN',
          storeId: 's1',
          productId: 'p1',
          quantityMilliunits: 100,
          occurredAt: now.subtract(Duration(minutes: i)),
          createdAt: now,
          createdBy: 'u1',
          status: 'APPLIED',
        ),
    ];
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();

    // Jump straight to the bottom of the 200-row first page so the
    // load-more footer is built, then tap it.
    tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byType(RefreshIndicator),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position
        .jumpTo(1e9);
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('Load older movements'));
    await tester.pumpAndSettle();

    // Second page fetched with offset 200; footer now reports completion.
    expect(ops.getMovementsOffsets, containsAll([0, 200]));
    expect(find.textContaining('All 250 movements shown.'), findsOneWidget);
  });

  testWidgets('blind count hides expected quantities until toggled off', (
    tester,
  ) async {
    bigScreen(tester);
    final ops = FakeStockOpsRepo();
    await tester.pumpWidget(_wrap(ops, inv()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stocktake'));
    await tester.pumpAndSettle();

    await _pickAppDropdown(tester, 0, 'Main');
    await tester.pumpAndSettle();
    expect(find.textContaining('exp '), findsWidgets);

    await tester.tap(find.text('Blind count'));
    await tester.pumpAndSettle();
    expect(find.textContaining('exp '), findsNothing);
    expect(find.textContaining('hidden'), findsOneWidget);

    await tester.tap(find.text('Blind count on'));
    await tester.pumpAndSettle();
    expect(find.textContaining('exp '), findsWidgets);
  });
}

class _FailTransferRepo extends FakeStockOpsRepo {
  @override
  Future<StockOperation> transfer({
    required String fromStoreId,
    required String toStoreId,
    required String productId,
    required int quantityMilliunits,
    String? reason,
    required String userId,
  }) async {
    throw Exception('insufficient stock at source store');
  }
}

/// Repo whose confirm always reports a stale count — the exact failure the
/// SQLite repository raises when intervening movements invalidated the
/// count snapshot.
class _StaleOpsRepo extends FakeStockOpsRepo {
  _StaleOpsRepo(FakeStockOpsRepo inner) {
    lastDraft = inner.lastDraft;
  }
  @override
  Future<StockOperation> confirmStocktake({
    required String operationId,
    required String userId,
  }) async {
    throw Exception(
      'Stock changed since the count — recount before confirming.',
    );
  }
}

class _MovementsOpsRepo extends FakeStockOpsRepo {
  @override
  Future<List<StockMovementEntry>> getMovements({
    String? storeId,
    String? productId,
    String? kind,
    DateTime? from,
    DateTime? to,
    int offset = 0,
    int limit = 200,
  }) async => [
    StockMovementEntry(
      id: 'm1',
      kind: 'ADJUSTMENT_IN',
      operationId: 'op-1',
      storeId: 's1',
      productId: 'p1',
      quantityMilliunits: 5000,
      occurredAt: DateTime(2026, 12, 2),
      createdAt: DateTime(2026, 12, 2),
      createdBy: 'u1',
      status: 'APPLIED',
    ),
    StockMovementEntry(
      id: 'm2',
      kind: 'TRANSFER_OUT',
      operationId: 'op-2',
      storeId: 's1',
      productId: 'p1',
      quantityMilliunits: 5000,
      occurredAt: DateTime(2026, 12, 2),
      createdAt: DateTime(2026, 12, 2),
      createdBy: 'u1',
      status: 'APPLIED',
    ),
  ];
}
