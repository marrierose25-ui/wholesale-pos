import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

void main() {
  test('inventory pages by lower(name), id and page 2 starts after page 1', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('stores', {
      'id': 'store-0',
      'name': 'depot',
      'created_at': now,
      'updated_at': now,
    });
    final inventory = SqfliteInventoryRepository(db);
    for (final (id, name) in [
      ('p4', 'zeta'),
      ('p1', 'Alpha'),
      ('p2', 'beta'),
      ('p3', 'Gamma'),
    ]) {
      await inventory.createProductWithStock(
        product: ProductFactory.product(id: id, name: name),
        storeId: 'store-1',
        onHandMilliunits: 1000,
        reorderMilliunits: 0,
      );
    }

    final (page1, cursor1) = await inventory.getInventoryPage(limit: 2);
    expect(page1.map((i) => i.product.name).toList(), ['Alpha', 'beta']);
    expect(cursor1, isNotNull);

    final (page2, cursor2) = await inventory.getInventoryPage(
      limit: 2,
      cursor: cursor1,
    );
    expect(page2.map((i) => i.product.name).toList(), ['Gamma', 'zeta']);
    expect(cursor2, isNull);

    // The stores of an item by name, as in the browser.
    await db.insert('store_inventory', {
      'id': 'later',
      'store_id': 'store-0',
      'product_id': 'p1',
      'on_hand_milliunits': 1000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    final (again, _) = await inventory.getInventoryPage(limit: 1);
    expect([for (final s in again.single.stocks) s.storeName], [
      'depot',
      'Main',
    ]);
  });
}

class ProductFactory {
  static Product product({required String id, required String name}) {
    final now = DateTime.utc(2026);
    return Product(
      id: id,
      name: name,
      code: 'SKU-$id',
      unit: 'Pc',
      sellingPriceMinorUnits: 1000,
      boughtPriceMinorUnits: 500,
      isActive: true,
      createdAt: now,
      updatedAt: now,
    );
  }
}
