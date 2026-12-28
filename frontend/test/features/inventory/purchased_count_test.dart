import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';

/// The purchased count includes every purchase in the range even
/// when purchased_at mixes local and UTC text formats.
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
      'is_active': 1,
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
      'workers_price_minor_units': 0,
      'avg_cost_mm': 1000,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si1',
      'store_id': 'st1',
      'product_id': 'p1',
      'on_hand_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  Future<void> create(String id) => purchases.createPurchase(
    storeId: 'st1',
    paymentMethod: 'CASH',
    purchaseId: id,
    userId: 'owner',
    lines: const [
      DirectPurchaseLineInput(
        productId: 'p1',
        quantityMilliunits: 1000,
        unitCostMinorUnits: 1000,
        unitFactorMilliunits: 1000,
      ),
    ],
  );

  test('load(thisMonth) returns all three purchases', () async {
    await create('dp-1');
    await create('dp-2');
    await create('dp-3');
    // One row stored as a local naive timestamp string.
    await db.update(
      'direct_purchases',
      {'purchased_at': DateTime.now().toLocal().toIso8601String()},
      where: 'id = ?',
      whereArgs: ['dp-2'],
    );
    final owner = User(
      id: 'owner',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
      permissions: const [],
    );
    final source = PurchaseHistorySource(
      repository: purchases,
      inventoryRepository: null,
      currentUser: owner,
    );
    final entries = await source.load(DateRange.thisMonth());
    expect(entries, hasLength(3));

    // A read that fails keeps what is on the page, not a day of 0.
    expect(source.summarize(entries).items.first.label, contains('3'));
    await db.execute('ALTER TABLE direct_purchases RENAME TO gone');
    await expectLater(source.load(DateRange.thisMonth()), throwsA(anything));
    expect(source.summarize(entries).items.first.label, contains('3'));
  });
}
