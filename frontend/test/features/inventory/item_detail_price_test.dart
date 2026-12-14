import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import 'package:wholesale_pos_app/core/auth/features.dart';
import 'package:wholesale_pos_app/features/inventory/item_detail_screen.dart';

/// Minimal fakes: `noSuchMethod` satisfies the unused contract members so
/// each fake only implements what the screen actually calls.
class _FakeInventory implements InventoryRepository {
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
    expect(find.text('Birr 80.00 / kg'), findsOneWidget);
    expect(find.text('Stock value'), findsOneWidget);
    expect(find.text('Birr 400.00'), findsOneWidget);
    expect(find.text('Last purchase price'), findsOneWidget);
    expect(find.text('Birr 85.00 / kg'), findsOneWidget);
    expect(find.text('Selling Price'), findsOneWidget);
    expect(find.text('Birr 999.00'), findsOneWidget);
    expect(find.text('Margin %'), findsOneWidget);
    expect(find.text('92.0%'), findsOneWidget);
    expect(find.text('Target margin %'), findsOneWidget);
    // The stored bought price must not leak through as a cost row.
    expect(find.text('Birr 888.00'), findsNothing);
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
    expect(find.text('Birr 999.00'), findsOneWidget);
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
    expect(find.text('Birr 80.00 / kg'), findsNothing);
    expect(find.text('Birr 400.00'), findsNothing);
    expect(find.text('Selling Price'), findsOneWidget);
    expect(find.text('Birr 999.00'), findsOneWidget);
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
    expect(find.text('Birr 999.00'), findsOneWidget);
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

    expect(find.text('Birr 120.00 / Carton'), findsOneWidget);

    await tester.tap(find.text('Piece'));
    await tester.pumpAndSettle();

    expect(find.text('Birr 20.00 / Piece'), findsOneWidget);
    expect(find.text('Birr 120.00 / Carton'), findsNothing);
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

    expect(find.text('Birr 160.00'), findsOneWidget);
    // Read-only: the catalog selling price is untouched.
    expect(find.text('Birr 999.00'), findsOneWidget);
  });

  testWidgets('the unused Weight row is not shown', (tester) async {
    await tester.pumpWidget(_screen());
    await tester.pumpAndSettle();

    expect(find.text('Weight'), findsNothing);
  });
}
