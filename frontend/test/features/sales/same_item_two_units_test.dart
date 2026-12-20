import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SqfliteSaleRepository sales;

  const ownerId = 'u-owner';

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': ownerId,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Zeyt',
      unit: 'carton',
      sellingPriceMinorUnits: 12000,
      onHandMilliunits: 100000,
    );
    await db.update(
      'products',
      {
        'pack_units_json':
            '[{"unit":"fre","factor_milliunits":12000,"price_minor_units":1000}]',
      },
      where: 'id = ?',
      whereArgs: ['prod-1'],
    );
    sales = SqfliteSaleRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('the same item in two units stays two sale lines through an edit', () async {
    final now = DateTime.now();
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-1',
        cashierId: ownerId,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 27000,
        discountMinorUnits: 0,
        totalMinorUnits: 27000,
        amountPaidMinorUnits: 27000,
        changeMinorUnits: 0,
        createdAt: now,
        items: [
          SaleItem(
            id: 'item-carton',
            saleId: 'sale-1',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Zeyt',
            unitPriceSnapshotMinorUnits: 12000,
            quantityText: '2 carton',
            billingQuantityMilliunits: 2000,
            unitFactorMilliunits: 12000,
            lineTotalMinorUnits: 24000,
          ),
          SaleItem(
            id: 'item-fre',
            saleId: 'sale-1',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Zeyt',
            unitPriceSnapshotMinorUnits: 1000,
            quantityText: '3 fre',
            billingQuantityMilliunits: 3000,
            unitFactorMilliunits: 1000,
            lineTotalMinorUnits: 3000,
          ),
        ],
      ),
    );

    var items = await db.query(
      'sale_items',
      where: 'sale_id = ?',
      whereArgs: ['sale-1'],
      orderBy: 'rowid ASC',
    );
    expect(items.length, 2);
    var stock = await db.query(
      'store_inventory',
      where: 'product_id = ?',
      whereArgs: ['prod-1'],
    );
    // 100000 - (2 * 12000 + 3 * 1000) = 73000.
    expect(stock.first['on_hand_milliunits'], 73000);

    // Edit only the fre row: 3 -> 4 fre.
    await sales.editSale(
      const SaleEdit(
        saleId: 'sale-1',
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: [
          SaleEditLine(
            productId: 'prod-1',
            unitIndex: 0,
            quantityMilliunits: 2000,
            unitPriceMinorUnits: 12000,
          ),
          SaleEditLine(
            productId: 'prod-1',
            unitIndex: 1,
            quantityMilliunits: 4000,
            unitPriceMinorUnits: 1000,
          ),
        ],
        newPayments: SalePaymentSplit(cash: 28000, bank: 0, loan: 0),
      ),
      userId: ownerId,
    );

    items = await db.query(
      'sale_items',
      where: 'sale_id = ?',
      whereArgs: ['sale-1'],
      orderBy: 'rowid ASC',
    );
    expect(items.length, 2);
    final carton = items.firstWhere(
      (r) => r['unit_factor_milliunits'] == 12000,
    );
    final fre = items.firstWhere(
      (r) => r['unit_factor_milliunits'] == 1000,
    );
    expect(carton['billing_quantity_milliunits'], 2000);
    expect(fre['billing_quantity_milliunits'], 4000);

    stock = await db.query(
      'store_inventory',
      where: 'product_id = ?',
      whereArgs: ['prod-1'],
    );
    // 100000 - (24000 + 4000) = 72000.
    expect(stock.first['on_hand_milliunits'], 72000);
  });
}
