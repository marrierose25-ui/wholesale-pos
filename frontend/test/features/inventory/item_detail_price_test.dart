import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/reporting.dart';
import 'package:pos_core/pos_core.dart' show BulkOrder, BulkOrderLine;

import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:wholesale_pos_app/core/auth/features.dart';
import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/inventory/item_detail_screen.dart';

/// Minimal fakes: `noSuchMethod` satisfies the unused contract members so
/// each fake only implements what the screen actually calls.
class _FakeInventory implements InventoryRepository {
  @override
  Future<void> renameStore(String id, String name) async {}

  _FakeInventory(this.items, this.stores);

  final List<InventoryItem> items;
  final List<Store> stores;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');

  @override
  Future<List<Store>> getStores() async => stores;

  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async => items;
}

class _FakeDirectPurchases implements DirectPurchaseRepository {
  _FakeDirectPurchases({this.lastCostMm});

  final int? lastCostMm;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');

  @override
  Future<int?> lastUnitCostPerSmallestUnitMm(String productId) async =>
      lastCostMm;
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

class _DeleteProducts implements ProductRepository {
  String? deleted;

  @override
  Future<void> deactivate(String id) async => deleted = id;

  @override
  Future<Product?> getById(String id) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

class _WaitingPickups implements PickupRepository {
  _WaitingPickups(this.orders);
  final List<WaitingPickupOrder> orders;
  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) async => orders;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WaitingFakturs implements BulkOrderRepository {
  _WaitingFakturs(this.orders);
  final List<BulkOrder> orders;
  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async => orders;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeStockOps implements StockOperationsRepository {
  _FakeStockOps(this.movements);

  final List<StockMovementEntry> movements;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');

  @override
  Future<List<StockMovementEntry>> getMovements({
    String? storeId,
    String? productId,
    String? kind,
    DateTime? from,
    DateTime? to,
    int offset = 0,
    int limit = 200,
  }) async =>
      movements;
}

User _user({String role = 'OWNER', List<String> permissions = const []}) {
  return User(
    id: 'u1',
    username: 'u1',
    passwordHash: 'h',
    salt: 's',
    role: role,
    permissions: permissions,
  );
}

Product _product({
  int? avgCostMm,
  List<ProductPackUnit>? packUnits,
  String unit = 'kg',
}) {
  final now = DateTime(2026, 1, 1);
  return Product(
    id: 'p1',
    name: 'Sugar',
    code: 'SKU-1',
    unit: unit,
    packUnits: packUnits ?? const [],
    category: 'Grocery',
    sellingPriceMinorUnits: 99900,
    boughtPriceMinorUnits: 88800,
    avgCostMm: avgCostMm,
    createdAt: now,
    updatedAt: now,
  );
}

InventoryItem _item(Product product, {int onHandMilliunits = 5000}) {
  return InventoryItem(
    product: product,
    stocks: [
      StoreStock(
        storeId: 's1',
        storeName: 'Main',
        onHandMilliunits: onHandMilliunits,
        reorderMilliunits: 1000,
      ),
    ],
  );
}

Store _store() {
  final now = DateTime(2026, 1, 1);
  return Store(id: 's1', name: 'Main', createdAt: now, updatedAt: now);
}

Widget _screen({
  Product? product,
  User? user,
  DirectPurchaseRepository? purchases,
  int onHandMilliunits = 5000,
}) {
  final p = product ?? _product();
  return MaterialApp(
    home: ItemDetailScreen(
      product: p,
      repository: _FakeInventory([_item(p, onHandMilliunits: onHandMilliunits)], [_store()]),
      stockOperationsRepository: _FakeStockOps(const []),
      directPurchaseRepository: purchases,
      currentUser: user,
    ),
  );
}

void main() {
  for (final faktur in [false, true]) {
    testWidgets('Deleting an item warns about ${faktur ? "open fakturs" : "leftover goods"}', (tester) async {
      final product = _product();
      final products = _DeleteProducts();
      final now = DateTime(2026, 1, 1);
      await tester.pumpWidget(MaterialApp(
        home: ItemDetailScreen(
          product: product,
          repository: _FakeInventory([_item(product, onHandMilliunits: 0)], [_store()]),
          productRepository: products,
          currentUser: _user(),
          pickupRepository: _WaitingPickups(faktur ? [] : [
            WaitingPickupOrder(saleId: 'sale', receiptNumber: '1', customerName: 'Customer',
              customerId: 'customer', saleDate: now, waitingItemCount: 1, lines: const [
                WaitingPickupLine(saleItemId: 'line', productId: 'p1', productName: 'Sugar',
                  orderedMilliunits: 1000, collectedMilliunits: 0, cancelledMilliunits: 0,
                  waitingMilliunits: 1000),
              ]),
          ]),
          bulkOrderRepository: _WaitingFakturs(faktur ? [
            BulkOrder(id: 'order', customerId: 'customer', storeId: 's1', createdBy: 'u1',
              createdAt: now, updatedAt: now, lines: [
                BulkOrderLine(id: 'line', orderId: 'order', lineNo: 1, productId: 'p1',
                  productNameSnapshot: 'Sugar', quantityMilliunits: 1000,
                  listPriceMinorUnits: 100, unitPriceMinorUnits: 100, createdAt: now, updatedAt: now),
              ]),
          ] : []),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(MoreMenu));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete item'));
      await tester.pumpAndSettle();
      expect(find.text(faktur ? 'It is on 1 faktur that is not finished. Delete anyway?'
          : '1 customer still has ቀሪ እቃ of it. Delete anyway?'), findsOneWidget);
      await tester.tap(find.text('Delete anyway'));
      await tester.pumpAndSettle();
      expect(products.deleted, product.id);
    });
  }

  testWidgets('Deleting an item shows stock in each store', (tester) async {
    final product = _product();
    final products = _DeleteProducts();
    await tester.pumpWidget(MaterialApp(
      home: ItemDetailScreen(
        product: product,
        repository: _FakeInventory([
          InventoryItem(product: product, stocks: const [
            StoreStock(storeId: 's1', storeName: 'Main', onHandMilliunits: 12000, reorderMilliunits: 0),
            StoreStock(storeId: 's2', storeName: 'Shop', onHandMilliunits: 3000, reorderMilliunits: 0),
          ]),
        ], [_store()]),
        productRepository: products,
        currentUser: _user(),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(MoreMenu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete item'));
    await tester.pumpAndSettle();
    expect(find.text('Main 12 kg, Shop 3 kg. Delete anyway?'), findsOneWidget);
    await tester.tap(find.text('Delete anyway'));
    await tester.pumpAndSettle();
    expect(products.deleted, product.id);
  });

  testWidgets('Deleting an item without stock uses the normal confirmation', (tester) async {
    final product = _product();
    await tester.pumpWidget(MaterialApp(
      home: ItemDetailScreen(
        product: product,
        repository: _FakeInventory([_item(product, onHandMilliunits: 0)], [_store()]),
        productRepository: _DeleteProducts(),
        currentUser: _user(),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(MoreMenu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete item'));
    await tester.pumpAndSettle();
    expect(find.textContaining('hidden from inventory and sales'), findsOneWidget);
    expect(find.text('Delete anyway'), findsNothing);
  });

  // avgCostMm 8,000,000 = 80.00 minor per smallest unit (kg here).
  // Selling 999.00 -> margin (99900-8000)/99900 = 92.0%.
  // Stock: 5000 milliunits = 5 kg -> value 5 * 80.00 = 400.00.
  // Last purchase cost_mm 8,500,000 -> 85.00/kg.
  testWidgets('cost_profit owner sees cost, value, margin and target rows', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(
        product: _product(avgCostMm: 8000000),
        user: _user(),
        purchases: _FakeDirectPurchases(lastCostMm: 8500000),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Average cost'), findsOneWidget);
    expect(find.text('80 / kg'), findsOneWidget);
    expect(find.text('Stock value'), findsOneWidget);
    expect(find.text('400'), findsOneWidget);
    expect(find.text('Last purchase price'), findsOneWidget);
    expect(find.text('85 / kg'), findsOneWidget);
    expect(find.text('Selling Price'), findsOneWidget);
    expect(find.text('999'), findsOneWidget);
    expect(find.text('Margin %'), findsOneWidget);
    expect(find.text('92.0%'), findsOneWidget);
    expect(find.text('Target margin %'), findsOneWidget);
    // The stored bought price must not leak through as a cost row.
    expect(find.text('888'), findsNothing);
    expect(find.text('Buying Price'), findsNothing);
  });

  testWidgets('staff with the cost_profit tick sees the same rows', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(
        product: _product(avgCostMm: 8000000),
        user: _user(
          role: 'CASHIER',
          permissions: const [FeatureDef.costProfit],
        ),
        purchases: _FakeDirectPurchases(lastCostMm: 8500000),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Average cost'), findsOneWidget);
    expect(find.text('Margin %'), findsOneWidget);
    expect(find.text('999'), findsOneWidget);
  });

  testWidgets('staff without cost_profit sees only the selling price', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(
        product: _product(avgCostMm: 8000000),
        user: _user(role: 'CASHIER', permissions: const ['inventory']),
        purchases: _FakeDirectPurchases(lastCostMm: 8500000),
      ),
    );
    await tester.pumpAndSettle();

    for (final label in [
      'Average cost',
      'Stock value',
      'Last purchase price',
      'Margin %',
      'Target margin %',
    ]) {
      expect(find.text(label), findsNothing, reason: label);
    }
    expect(find.text('80 / kg'), findsNothing);
    expect(find.text('400'), findsNothing);
    expect(find.text('Selling Price'), findsOneWidget);
    expect(find.text('999'), findsOneWidget);
  });

  testWidgets('no signed-in user hides every cost row', (tester) async {
    await tester.pumpWidget(
      _screen(product: _product(avgCostMm: 8000000)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Average cost'), findsNothing);
    expect(find.text('Selling Price'), findsOneWidget);
  });

  testWidgets('NULL average shows dashes and skips the margin rows', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(
        product: _product(),
        user: _user(),
        purchases: _FakeDirectPurchases(lastCostMm: 8500000),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Average cost'), findsOneWidget);
    expect(find.text('Stock value'), findsOneWidget);
    expect(find.text('Last purchase price'), findsOneWidget);
    // Cost rows render '—' (other unrelated rows do too); the margin rows
    // are skipped entirely when the average is unknown.
    expect(find.text('—'), findsWidgets);
    expect(find.text('Margin %'), findsNothing);
    expect(find.text('Target margin %'), findsNothing);
    expect(find.text('999'), findsOneWidget);
  });

  testWidgets('unit switch re-expresses the average cost per unit', (
    tester,
  ) async {
    // Carton = 6 Pieces. avgCostMm is per smallest unit (Piece):
    // 2,000,000 -> 20.00/piece -> 120.00/carton.
    final product = _product(
      avgCostMm: 2000000,
      unit: 'Carton',
      packUnits: const [
        ProductPackUnit(unit: 'Piece', factorMilliunits: 6000),
      ],
    );
    await tester.pumpWidget(
      _screen(product: product, user: _user()),
    );
    await tester.pumpAndSettle();

    expect(find.text('120 / Carton'), findsOneWidget);

    await tester.tap(find.text('Piece'));
    await tester.pumpAndSettle();

    expect(find.text('20 / Piece'), findsOneWidget);
    expect(find.text('120 / Carton'), findsNothing);
  });

  testWidgets('target margin shows the implied selling price', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(product: _product(avgCostMm: 8000000), user: _user()),
    );
    await tester.pumpAndSettle();

    // 50% margin on an 80.00 average -> price = 80 / 0.5 = 160.00.
    await tester.enterText(find.byType(TextField), '50');
    await tester.pumpAndSettle();

    expect(find.text('160'), findsOneWidget);
    // Read-only: the catalog selling price is untouched.
    expect(find.text('999'), findsOneWidget);
  });

  testWidgets('the unused Weight row is not shown', (tester) async {
    await tester.pumpWidget(_screen());
    await tester.pumpAndSettle();

    expect(find.text('Weight'), findsNothing);
  });

  testWidgets('real inventory repository supplies the average cost and stock value', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final db = await LocalDatabase.openInMemory();
      addTearDown(db.close);
      final now = DateTime.now().toIso8601String();
      await db.insert('stores', {
        'id': 's1',
        'name': 'Main',
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('products', {
        'id': 'p1',
        'name': 'Sugar',
        'code': 'SKU-1',
        'unit': 'kg',
        'pack_units_json': '[]',
        'selling_price_minor_units': 99900,
        'bought_price_minor_units': 88800,
        'avg_cost_mm': 8000000,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('store_inventory', {
        'id': 'si-1',
        'store_id': 's1',
        'product_id': 'p1',
        'on_hand_milliunits': 5000,
        'reorder_milliunits': 0,
        'created_at': now,
        'updated_at': now,
      });
      final repository = SqfliteInventoryRepository(db);
      final item = (await repository.getInventory()).single;

      await tester.pumpWidget(
        MaterialApp(
          home: ItemDetailScreen(
            product: item.product,
            repository: repository,
            currentUser: _user(),
          ),
        ),
      );
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });

    expect(find.text('80 / kg'), findsOneWidget);
    expect(find.text('400'), findsOneWidget);
  });

  testWidgets('Profit And Loss tab shows period KPIs and per-day totals', (
    tester,
  ) async {
    final reporting = _FakeReporting();
    await tester.pumpWidget(
      MaterialApp(
        home: ItemDetailScreen(
          product: _product(avgCostMm: 8000000),
          repository: _FakeInventory(
            [_item(_product(avgCostMm: 8000000))],
            [_store()],
          ),
          reporting: reporting,
          currentUser: _user(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Profit & loss'));
    await tester.pumpAndSettle();

    expect(find.byType(KpiTile), findsNWidgets(5));
    for (final label in const [
      'Revenue',
      'Cost',
      'Net profit',
      'Margin %',
      'Qty sold',
    ]) {
      expect(find.text(label), findsWidgets, reason: label);
    }
    expect(find.byType(PeriodButton), findsOneWidget);
    expect(find.text('500 Br'), findsWidgets);
    expect(find.text('200 Br'), findsWidgets);
    expect(find.text('60.0%'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^10 \w+')), findsOneWidget);
  });

  testWidgets('Profit And Loss tab is hidden without cost_profit', (
    tester,
  ) async {
    await tester.pumpWidget(
      _screen(
        product: _product(avgCostMm: 8000000),
        user: _user(role: 'CASHIER', permissions: const ['inventory']),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Profit & loss'), findsNothing);
  });
}

class _FakeReporting implements ReportingRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');

  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async => const ProfitSummary(
    revenueMinor: 50000,
    costMinor: 30000,
    grossProfitMinor: 20000,
    stockLossMinor: 0,
    netProfitMinor: 20000,
    marginBasisPoints: 6000,
    salesCount: 1,
    missingCostLines: 0,
    trackingStartedAt: null,
  );

  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async => [
    DailyProfit(
      day: DateTime(2026, 1, 2),
      revenueMinor: 50000,
      costMinor: 30000,
      grossProfitMinor: 20000,
      stockLossMinor: 0,
      netProfitMinor: 20000,
      marginBasisPoints: 6000,
      salesCount: 1,
    ),
  ];

  @override
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  }) async => const [
    ItemProfit(
      productId: 'p1',
      productName: 'Sugar',
      qtyMilliunits: 10000,
      revenueMinor: 50000,
      costMinor: 30000,
      profitMinor: 20000,
      marginBasisPoints: 4000,
    ),
  ];
}
