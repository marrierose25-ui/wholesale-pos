import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqflitePicklistRepository picklists;
  late SqflitePickupRepository pickups;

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
      storeName: 'Warehouse',
      productId: 'prod-1',
      productName: 'Zeyt',
      sellingPriceMinorUnits: 1000,
      onHandMilliunits: 100000,
    );
    await db.update(
      'stores',
      {'auto_picklist': 1},
      where: 'id = ?',
      whereArgs: ['store-1'],
    );
    sales = SqfliteSaleRepository(db);
    picklists = SqflitePicklistRepository(db);
    pickups = SqflitePickupRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  Future<String> saleCollectLater(String id) async {
    await sales.saveSale(
      Sale(
        id: id,
        receiptNumber: 'REC-$id',
        cashierId: ownerId,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerName: 'Abebe Kebede',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 60000,
        discountMinorUnits: 0,
        totalMinorUnits: 60000,
        amountPaidMinorUnits: 60000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        collectLater: true,
        items: [
          SaleItem(
            id: 'item-$id',
            saleId: id,
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Zeyt',
            unitPriceSnapshotMinorUnits: 1000,
            quantityText: '60',
            billingQuantityMilliunits: 60000,
            takeNowBillingMilliunits: 30000,
            lineTotalMinorUnits: 60000,
          ),
        ],
      ),
    );
    final list = await picklists.getPicklists();
    return list.first.id;
  }

  test('taking the whole warehouse line writes one PICKUP of 30', () async {
    final picklistId = await saleCollectLater('sale-1');
    final items = await picklists.getItems(picklistId);
    expect(items.length, 1);
    expect(items.first.requestedQty, 30);
    // A8: line total is the take-now share (30 of 60).
    expect(items.first.lineTotalMinorUnits, 30000);

    await picklists.updateItemQuantities(picklistId, [
      items.first.copyWith(takenQty: 30),
    ]);

    final rows = await db.query(
      'sale_pickups',
      where: "kind = 'PICKUP'",
    );
    expect(rows.length, 1);
    expect(rows.first['quantity_milliunits'], 30000);

    final waiting = await pickups.listWaiting();
    expect(waiting.length, 1);
    expect(waiting.first.lines.single.waitingMilliunits, 30000);
    expect(waiting.first.lines.single.atWarehouseMilliunits, 0);
    final unit = (await db.query('products')).single['unit'];
    expect(waiting.first.lines.single.qtyText(30000), '30 $unit');
  });

  test('partial takes write the delta and lowering throws', () async {
    final picklistId = await saleCollectLater('sale-2');
    final items = await picklists.getItems(picklistId);
    final line = items.first;

    await picklists.updateItemQuantities(picklistId, [
      line.copyWith(takenQty: 10),
    ]);
    var rows = await db.query(
      'sale_pickups',
      where: "kind = 'PICKUP'",
      orderBy: 'rowid ASC',
    );
    expect(rows.length, 1);
    expect(rows.first['quantity_milliunits'], 10000);

    await picklists.updateItemQuantities(picklistId, [
      line.copyWith(takenQty: 30),
    ]);
    rows = await db.query(
      'sale_pickups',
      where: "kind = 'PICKUP'",
      orderBy: 'rowid ASC',
    );
    expect(rows.length, 2);
    expect(rows[1]['quantity_milliunits'], 20000);

    await expectLater(
      picklists.updateItemQuantities(picklistId, [
        line.copyWith(takenQty: 10),
      ]),
      throwsA(isA<Exception>()),
    );
  });
}
