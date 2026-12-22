import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Round 5 A4: a purchase edit verifies only the delta it applied, so an
/// older stock drift no longer fails a valid edit; an edit that would make
/// stock negative is still refused and changes nothing.
void main() {
  late Database db;
  late SqfliteDirectPurchaseRepository purchases;
  final now = DateTime.now().toIso8601String();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    purchases = SqfliteDirectPurchaseRepository(db);
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('stores', {
      'id': 'st1',
      'name': 'Main',
      'code': 'MAIN',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'p1',
      'name': 'Sugar',
      'code': 'SUG',
      'unit': 'Karton',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 5000,
      'workers_price_minor_units': 0,
      'avg_cost_mm': null,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si1',
      'store_id': 'st1',
      'product_id': 'p1',
      'on_hand_milliunits': 0,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  Future<void> createPurchase() => purchases.createPurchase(
    storeId: 'st1',
    paymentMethod: 'CASH',
    purchaseId: 'dp-1',
    userId: 'owner',
    lines: const [
      DirectPurchaseLineInput(
        productId: 'p1',
        quantityMilliunits: 120000,
        unitCostMinorUnits: 1000,
        unitFactorMilliunits: 1000,
      ),
    ],
  );

  Future<void> editTo(int qty, {int expected = 0}) => purchases.editPurchase(
    purchaseId: 'dp-1',
    expectedEditCount: expected,
    userId: 'owner',
    lines: [
      DirectPurchaseLineInput(
        productId: 'p1',
        quantityMilliunits: qty,
        unitCostMinorUnits: 1000,
        unitFactorMilliunits: 1000,
      ),
    ],
  );

  test('edit with drifted history passes; negative edit is refused', () async {
    await createPurchase();
    // Inject drift: on_hand no longer matches the movement sum.
    await db.update(
      'store_inventory',
      {'on_hand_milliunits': 5000},
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['st1', 'p1'],
    );
    await editTo(125000);
    var stock = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['st1', 'p1'],
    );
    expect(stock.single['on_hand_milliunits'], 10000);
    final lines = await db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: ['dp-1'],
    );
    expect(lines.single['quantity_milliunits'], 125000);

    // 1 Karton would need 124,000 out of 10,000 on hand.
    await expectLater(
      editTo(1000, expected: 1),
      throwsA(
        predicate(
          (e) =>
              e.toString().contains('This change would make Sugar negative') &&
              e.toString().contains('Main'),
        ),
      ),
    );
    stock = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['st1', 'p1'],
    );
    expect(stock.single['on_hand_milliunits'], 10000);
    final after = await db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: ['dp-1'],
    );
    expect(after.single['quantity_milliunits'], 125000);
    final purchase = await db.query(
      'direct_purchases',
      where: 'id = ?',
      whereArgs: ['dp-1'],
    );
    expect(purchase.single['edit_count'], 1);
  });
}
