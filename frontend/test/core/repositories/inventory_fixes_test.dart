import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Phase 8.1 inventory fixes: INV-01 idempotent receipts without an explicit
/// id, INV-02 no posting into a deleted store, INV-03 setOnHand read-back,
/// INV-05 multi-store create refuses deleted stores.
void main() {
  late Database db;
  const ownerId = 'u-owner';
  final now = DateTime.now().toIso8601String();

  Future<void> addStore(String id, {bool deleted = false}) async {
    await db.insert('stores', {
      'id': id,
      'name': 'Store $id',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
      'deleted_at': deleted ? now : null,
    });
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await db.insert('users', {
      'id': ownerId,
      'username': 'o',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'permissions': '[]',
      'created_at': now,
    });
    await addStore('store-a');
    await addStore('store-gone', deleted: true);
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Flour',
      'code': 'F-1',
      'unit': 'Kg',
      'selling_price_minor_units': 100,
      'bought_price_minor_units': 60,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si-1',
      'store_id': 'store-a',
      'product_id': 'prod-1',
      'on_hand_milliunits': 0,
      'cloud_on_hand_milliunits': 0,
      'reorder_milliunits': 0,
      'movement_sync_seq': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
  });

  tearDown(() => db.close());

  Future<PurchaseOrder> submittedOrder(String storeId) async {
    final supplier = await SqfliteSupplierRepository(
      db,
    ).createSupplier(name: 'Acme', userId: ownerId);
    final orders = SqflitePurchaseOrderRepository(db);
    final order = await orders.createOrder(
      supplierId: supplier.id,
      storeId: storeId,
      lines: const [
        PurchaseOrderLineInput(
          productId: 'prod-1',
          orderedMilliunits: 10000,
          unitCostMinorUnits: 500,
        ),
      ],
      userId: ownerId,
    );
    return orders.submitOrder(id: order.id, userId: ownerId);
  }

  Future<int> onHand() async =>
      (await db.query(
            'store_inventory',
            where: 'id = ?',
            whereArgs: ['si-1'],
          )).single['on_hand_milliunits']
          as int;

  test('INV-01 a double post without a receipt id books once', () async {
    final order = await submittedOrder('store-a');
    final receipts = SqflitePurchaseReceiptRepository(db);
    final lines = [
      ReceiptLineInput(
        orderLineId: order.lines.single.id,
        quantityMilliunits: 4000,
      ),
    ];
    final first = await receipts.postReceipt(
      orderId: order.id,
      storeId: 'store-a',
      lines: lines,
      userId: ownerId,
    );
    final second = await receipts.postReceipt(
      orderId: order.id,
      storeId: 'store-a',
      lines: lines,
      userId: ownerId,
    );
    expect(second.id, first.id);
    expect(await receipts.getReceiptsForOrder(order.id), hasLength(1));
    expect(await onHand(), 4000);
  });

  test('INV-02 stock cannot be received into a deleted store', () async {
    final order = await submittedOrder('store-a');
    await expectLater(
      SqflitePurchaseReceiptRepository(db).postReceipt(
        orderId: order.id,
        storeId: 'store-gone',
        destinationOverrideReason: 'overflow',
        lines: [
          ReceiptLineInput(
            orderLineId: order.lines.single.id,
            quantityMilliunits: 1000,
          ),
        ],
        userId: ownerId,
      ),
      throwsA(
        isA<Exception>().having(
          (e) => '$e',
          'message',
          contains('no longer exists'),
        ),
      ),
    );
    expect(
      await db.query(
        'stock_movements',
        where: 'store_id = ?',
        whereArgs: ['store-gone'],
      ),
      isEmpty,
    );
  });

  test('INV-03 setOnHandThroughLedger returns the updated row', () async {
    final item = await SqfliteInventoryRepository(db).setOnHandThroughLedger(
      productId: 'prod-1',
      storeId: 'store-a',
      deltaMilliunits: 2500,
      reason: 'count',
      userId: ownerId,
    );
    expect(item.product.id, 'prod-1');
    expect(item.stocks.single.onHandMilliunits, 2500);
  });

  test('INV-05 multi-store create refuses a deleted store', () async {
    final draft = Product(
      id: '',
      name: 'Sugar',
      code: '',
      unit: 'Kg',
      sellingPriceMinorUnits: 100,
      boughtPriceMinorUnits: 60,
      createdAt: DateTime(2026, 12, 1),
      updatedAt: DateTime(2026, 12, 1),
    );
    await expectLater(
      SqfliteInventoryRepository(db).createProductWithStockMulti(
        product: draft,
        storeStocks: const [
          MultiStoreStock(
            storeId: 'store-a',
            onHandMilliunits: 1000,
            reorderMilliunits: 0,
          ),
          MultiStoreStock(
            storeId: 'store-gone',
            onHandMilliunits: 1000,
            reorderMilliunits: 0,
          ),
        ],
      ),
      throwsA(isA<Exception>()),
    );
    final products = await db.query(
      'products',
      where: 'name = ?',
      whereArgs: ['Sugar'],
    );
    expect(products, isEmpty);
  });
}
