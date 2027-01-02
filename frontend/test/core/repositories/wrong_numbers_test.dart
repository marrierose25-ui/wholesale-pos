import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// "Check the numbers" says nothing about a good shop, and finds each kind of
/// damage. The busy shop test proves the first on random shops.
void main() {
  late Database db;
  late SqfliteReportingRepository reporting;
  const unsold = 'Flour in Store: the stock says 98.5, '
      'what went in and out makes 100.';

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    db = await LocalDatabase.openInMemory();
    reporting = SqfliteReportingRepository(db);
    final now = DateTime.now().toIso8601String();
    for (final (id, role) in [('owner', 'OWNER'), ('staff', 'CASHIER')]) {
      await db.insert('users', {
        'id': id, 'username': id, 'password_hash': 'x', 'salt': 'x', //
        'role': role, 'created_at': now,
      });
    }
    await db.insert('devices', {'id': 'd', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 'shift', 'cashier_id': 'owner', 'status': 'OPEN', //
      'opening_cash_minor_units': 0, 'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'store', 'name': 'Store', 'pos_direct_deduction': 1, //
      'auto_picklist': 1, 'created_at': now, 'updated_at': now,
    });
    await db.insert('products', {
      'id': 'flour', 'name': 'Flour', 'code': 'f', 'is_active': 1, //
      'unit': 'kg', 'selling_price_minor_units': 10000,
      'created_at': now, 'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 's', 'store_id': 'store', 'product_id': 'flour', //
      'on_hand_milliunits': 100000, 'cloud_on_hand_milliunits': 100000,
      'reorder_milliunits': 0, 'created_at': now, 'updated_at': now,
    });
    await SqfliteSaleRepository(db).saveSale(
      Sale(
        id: 'sale', receiptNumber: '7', cashierId: 'owner', deviceId: 'd', //
        shiftId: 'shift', subtotalMinorUnits: 15000, totalMinorUnits: 15000,
        discountMinorUnits: 0, amountPaidMinorUnits: 15000,
        changeMinorUnits: 0, createdAt: DateTime.now(),
        payments: [
          SalePayment(
            id: 'pay', saleId: 'sale', method: 'CASH', //
            amountMinorUnits: 15000, createdAt: DateTime.now(),
          ),
        ],
        items: [
          SaleItem(
            id: 'line', saleId: 'sale', productId: 'flour', //
            productNameSnapshot: 'Flour', unitPriceSnapshotMinorUnits: 10000,
            quantityText: '1.5 kg', billingQuantityMilliunits: 1500,
            lineTotalMinorUnits: 15000, stockStoreId: 'store',
            unitFactorMilliunits: 1000,
          ),
        ],
      ),
    );
  });
  tearDown(() => db.close());

  Future<List<String>> check() => reporting.wrongNumbers(userId: 'owner');

  test('a good shop, and only the owner asks', () async {
    expect(await check(), isEmpty);
    expect(reporting.wrongNumbers(userId: 'staff'), throwsException);
  });

  for (final (sql, lines) in [
    (
      'UPDATE sales SET total_minor_units = 14000',
      [
        'Sale 7: its items make 150.00, the sale says 140.00.',
        'Sale 7: 150.00 was paid, the sale says 140.00.',
      ],
    ),
    (
      'UPDATE picklist_items SET requested_qty = 2, qty_scale = 1',
      ['Sale 7, Flour: Warehouse gets 2, sold were 1.5 (smallest unit).'],
    ),
    ("UPDATE stock_movements SET status = 'REJECTED'", [unsold]),
    (
      'INSERT INTO sale_pickups (id, sale_id, sale_item_id, kind, '
          'quantity_milliunits, created_at, created_by) '
          "VALUES ('k', 'sale', 'line', 'PICKUP', 2000, '2027-01-01', 'owner')",
      ['Sale 7, Flour: 2 left ቀሪ እቃ, only 1.5 were sold.'],
    ),
  ]) {
    test('finds: $sql', () async {
      await db.execute(sql);
      expect(await check(), lines);
    });
  }
}
