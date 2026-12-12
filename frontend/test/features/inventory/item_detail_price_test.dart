import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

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

class _FakeReceipts implements PurchaseReceiptRepository {
  _FakeReceipts(this.receipts);

  final List<PurchaseReceipt> receipts;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');

  @override
  Future<List<PurchaseReceipt>> getReceipts({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async =>
      receipts;
}

class _FakeDirectPurchases implements DirectPurchaseRepository {
  _FakeDirectPurchases(this.purchases, this.linesByPurchase);

  final List<DirectPurchase> purchases;
  final Map<String, List<DirectPurchaseLine>> linesByPurchase;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');

  @override
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async =>
      purchases;

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(String purchaseId) async =>
      linesByPurchase[purchaseId] ?? const [];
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

Product _product() {
  final now = DateTime(2026, 1, 1);
  return Product(
    id: 'p1',
    name: 'Sugar',
    code: 'SKU-1',
    unit: 'kg',
    category: 'Grocery',
    sellingPriceMinorUnits: 99900,
    boughtPriceMinorUnits: 88800,
    createdAt: now,
    updatedAt: now,
  );
}

InventoryItem _item(Product product) {
  return InventoryItem(
    product: product,
    stocks: [
      StoreStock(
        storeId: 's1',
        storeName: 'Main',
        onHandMilliunits: 5000,
        reorderMilliunits: 1000,
      ),
    ],
  );
}

Store _store() {
  final now = DateTime(2026, 1, 1);
  return Store(id: 's1', name: 'Main', createdAt: now, updatedAt: now);
}

PurchaseReceipt _receipt({
  required int qtyMilli,
  required int unitCost,
  required DateTime at,
}) {
  return PurchaseReceipt(
    id: 'r1',
    orderId: 'o1',
    storeId: 's1',
    receivedBy: 'u1',
    receivedAt: at,
    lines: [
      PurchaseReceiptLine(
        id: 'rl1',
        receiptId: 'r1',
        orderLineId: 'ol1',
        productId: 'p1',
        quantityMilliunits: qtyMilli,
        unitCostMinorUnits: unitCost,
      ),
    ],
  );
}

DirectPurchase _directPurchase(String id, DateTime at) {
  return DirectPurchase(
    id: id,
    storeId: 's1',
    paymentMethod: 'CASH',
    status: 'POSTED',
    purchasedBy: 'u1',
    purchasedAt: at,
    createdAt: at,
  );
}

DirectPurchaseLine _directLine(
  String purchaseId,
  int qtyMilli,
  int cost, {
  int? unitFactorMilliunits,
}) {
  return DirectPurchaseLine(
    id: 'dl-$purchaseId',
    purchaseId: purchaseId,
    lineNo: 1,
    productId: 'p1',
    productName: 'Sugar',
    unit: 'kg',
    quantityMilliunits: qtyMilli,
    unitCostMinorUnits: cost,
    unitFactorMilliunits: unitFactorMilliunits,
  );
}

StockMovementEntry _movement({
  required String kind,
  required int qtyMilli,
  required DateTime at,
}) {
  return StockMovementEntry(
    id: 'm-$kind-$at',
    kind: kind,
    storeId: 's1',
    productId: 'p1',
    quantityMilliunits: qtyMilli,
    occurredAt: at,
    createdAt: at,
  );
}

Widget _screen({
  PurchaseReceiptRepository? receipts,
  DirectPurchaseRepository? purchases,
  StockOperationsRepository? stockOps,
  Product? product,
}) {
  final p = product ?? _product();
  return MaterialApp(
    home: ItemDetailScreen(
      product: p,
      repository: _FakeInventory([_item(p)], [_store()]),
      stockOperationsRepository: stockOps,
      purchaseReceiptRepository: receipts,
      directPurchaseRepository: purchases,
    ),
  );
}

void main() {
  testWidgets('Buying Price is the purchases average; sales do not move '
      'it', (tester) async {
    // Purchases: 2000 @ 100.00 (receipt) + 1000 @ 50.00 (direct purchase)
    // -> (20000000 + 5000000) / 3000 = 83.33. The 2500 sale is irrelevant:
    // the average is over what was paid, not what remains in stock.
    await tester.pumpWidget(
      _screen(
        receipts: _FakeReceipts([
          _receipt(
            qtyMilli: 2000,
            unitCost: 10000,
            at: DateTime(2026, 1, 2),
          ),
        ]),
        purchases: _FakeDirectPurchases([
          _directPurchase('dp1', DateTime(2026, 1, 3)),
        ], {
          'dp1': [_directLine('dp1', 1000, 5000)],
        }),
        stockOps: _FakeStockOps([
          _movement(
            kind: 'SALE_DEDUCTION',
            qtyMilli: 2500,
            at: DateTime(2026, 1, 4),
          ),
        ]),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Birr 83.33'), findsOneWidget);
    // Selling stays the editable catalog price, not a history average.
    expect(find.text('Birr 999.00'), findsOneWidget);
    // The stored bought price must not leak through when history exists.
    expect(find.text('Birr 888.00'), findsNothing);
  });

  testWidgets('Buying Price averages purchases even after stock sells '
      'out', (tester) async {
    await tester.pumpWidget(
      _screen(
        purchases: _FakeDirectPurchases([
          _directPurchase('dp1', DateTime(2026, 1, 3)),
        ], {
          'dp1': [_directLine('dp1', 1000, 5000)],
        }),
        stockOps: _FakeStockOps([
          _movement(
            kind: 'SALE_DEDUCTION',
            qtyMilli: 1000,
            at: DateTime(2026, 1, 4),
          ),
        ]),
      ),
    );
    await tester.pumpAndSettle();

    // Purchases average is 50.00 whether or not the stock has sold.
    expect(find.text('Birr 50.00'), findsOneWidget);
  });

  testWidgets('Buying Price averages per biggest unit for multi-unit '
      'products', (tester) async {
    // Carton = 6 Pieces. Purchases: 1 carton @ 120.00 billed in cartons
    // (factor 6000) + 3 pieces @ 20.00 billed in pieces (factor 1000).
    // Per stock unit: (12000*1000*? ...) — total cost 120.00+60.00=180.00
    // over 9 pieces -> 20.00/piece -> 120.00/carton. The card must show
    // the per-carton figure, matching the catalog price basis, not the
    // per-piece 20.00.
    final now = DateTime(2026, 1, 1);
    final product = Product(
      id: 'p2',
      name: 'Soda',
      code: 'SKU-2',
      unit: 'Carton',
      packUnits: const [
        ProductPackUnit(unit: 'Piece', factorMilliunits: 6000),
      ],
      sellingPriceMinorUnits: 15000,
      boughtPriceMinorUnits: 11000,
      createdAt: now,
      updatedAt: now,
    );
    await tester.pumpWidget(
      _screen(
        product: product,
        purchases: _FakeDirectPurchases([
          _directPurchase('dp1', DateTime(2026, 1, 3)),
          _directPurchase('dp2', DateTime(2026, 1, 4)),
        ], {
          'dp1': [
            DirectPurchaseLine(
              id: 'dl-carton',
              purchaseId: 'dp1',
              lineNo: 1,
              productId: 'p2',
              productName: 'Soda',
              unit: 'Carton',
              quantityMilliunits: 1000,
              unitCostMinorUnits: 12000,
              unitFactorMilliunits: 6000,
            ),
          ],
          'dp2': [
            DirectPurchaseLine(
              id: 'dl-pieces',
              purchaseId: 'dp2',
              lineNo: 1,
              productId: 'p2',
              productName: 'Soda',
              unit: 'Piece',
              quantityMilliunits: 3000,
              unitCostMinorUnits: 2000,
              unitFactorMilliunits: 1000,
            ),
          ],
        }),
      ),
    );
    await tester.pumpAndSettle();

    // 180.00 total / 9 pieces = 20.00/piece = 120.00/carton.
    expect(find.text('Birr 120.00'), findsOneWidget);
    expect(find.text('Birr 20.00'), findsNothing);
  });

  testWidgets('General tab falls back to stored prices without history', (
    tester,
  ) async {
    await tester.pumpWidget(_screen());
    await tester.pumpAndSettle();

    expect(find.text('Birr 888.00'), findsOneWidget);
    expect(find.text('Birr 999.00'), findsOneWidget);
  });

  testWidgets('the unused Weight row is not shown', (tester) async {
    await tester.pumpWidget(_screen());
    await tester.pumpAndSettle();

    expect(find.text('Weight'), findsNothing);
  });
}
