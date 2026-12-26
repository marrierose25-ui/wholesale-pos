import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SaleRepository sales;
  late PickupRepository pickups;
  late PicklistRepository picklists;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    pickups = SqflitePickupRepository(db);
    picklists = SqflitePicklistRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'owner-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'counter',
      'name': 'Counter',
      'pos_direct_deduction': 1,
      'auto_picklist': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('stores', {
      'id': 'wh',
      'name': 'Warehouse',
      'pos_direct_deduction': 1,
      'auto_picklist': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 1000,
      'bought_price_minor_units': 500,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Walk-in Customer',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-counter',
      'store_id': 'counter',
      'product_id': 'prod-1',
      'on_hand_milliunits': 20000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-wh',
      'store_id': 'wh',
      'product_id': 'prod-1',
      'on_hand_milliunits': 50000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  Future<void> saveSale({
    required String id,
    required String storeId,
    required int qtyBilling,
    int? takeNowBilling,
    bool collectLater = true,
  }) {
    final isCl = collectLater;
    return sales.saveSale(
      Sale(
        id: id,
        receiptNumber: 'R-$id',
        cashierId: 'owner-1',
        deviceId: 'd-1',
        shiftId: 'shift-1',
        customerId: 'c-1',
        customerName: 'Walk-in Customer',
        collectLater: collectLater,
        subtotalMinorUnits: 1000 * qtyBilling,
        discountMinorUnits: 0,
        totalMinorUnits: 1000 * qtyBilling,
        amountPaidMinorUnits: 1000 * qtyBilling,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'item-$id',
            saleId: id,
            productId: 'prod-1',
            stockStoreId: storeId,
            productNameSnapshot: 'Flour',
            unitPriceSnapshotMinorUnits: 1000,
            quantityText: '$qtyBilling',
            billingQuantityMilliunits: qtyBilling * 1000,
            lineTotalMinorUnits: 1000 * qtyBilling,
            takeNowBillingMilliunits: isCl ? takeNowBilling : null,
          ),
        ],
      ),
    );
  }

  Future<int> onHand(String storeId) async {
    final rows = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: [storeId, 'prod-1'],
    );
    return (rows.single['on_hand_milliunits'] as num).toInt();
  }

  test('warehouse store take-now 5 of 12, tick, send 4, tick', () async {
    await saveSale(
      id: 'wh-sale',
      storeId: 'wh',
      qtyBilling: 12,
      takeNowBilling: 5000,
    );
    // Full stock left the warehouse at sale; no PICKUP yet.
    expect(await onHand('wh'), 38000);
    expect(await db.query('sale_pickups'), isEmpty);
    final list = (await picklists.getPicklists()).single;
    final item = (await picklists.getItems(list.id)).single;
    expect(item.pickupMilliunits, 5000);

    var waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.waitingMilliunits, 12000);
    expect(waiting.atWarehouseMilliunits, 5000);
    expect(waiting.freeMilliunits, 7000);

    await picklists.updateItemQuantities(list.id, [
      item.copyWith(takenQty: item.requestedQty),
    ]);
    waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.collectedMilliunits, 5000);
    expect(waiting.waitingMilliunits, 7000);
    expect(waiting.atWarehouseMilliunits, 0);

    await pickups.sendToWarehouse(
      saleId: 'wh-sale',
      quantitiesMilliunits: {'item-wh-sale': 4000},
      warehouseStoreId: 'wh',
      userId: 'owner-1',
    );
    waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.atWarehouseMilliunits, 4000);
    expect(waiting.freeMilliunits, 3000);
    await expectLater(
      pickups.sendToWarehouse(
        saleId: 'wh-sale',
        quantitiesMilliunits: {'item-wh-sale': 3001},
        warehouseStoreId: 'wh',
        userId: 'owner-1',
      ),
      throwsA(anything),
    );

    final sent = (await picklists.getPicklists())
        .firstWhere((p) => p.id != list.id);
    final sentItem = (await picklists.getItems(sent.id)).single;
    await picklists.updateItemQuantities(sent.id, [
      sentItem.copyWith(takenQty: sentItem.requestedQty),
    ]);
    waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.collectedMilliunits, 9000);
    expect(waiting.waitingMilliunits, 3000);
  });

  test('counter store take-now 6 of 10, send 4, tick transfers stock', () async {
    await saveSale(
      id: 'counter-sale',
      storeId: 'counter',
      qtyBilling: 10,
      takeNowBilling: 6000,
    );
    expect(await onHand('counter'), 10000);
    final initial = await db.query(
      'sale_pickups',
      where: "kind = 'PICKUP' AND sale_id = 'counter-sale'",
    );
    expect(initial.single['quantity_milliunits'], 6000);

    await pickups.sendToWarehouse(
      saleId: 'counter-sale',
      quantitiesMilliunits: {'item-counter-sale': 4000},
      warehouseStoreId: 'wh',
      userId: 'owner-1',
    );
    final sent = (await picklists.getPicklists()).single;
    final sentItem = (await picklists.getItems(sent.id)).single;
    expect(sentItem.pickupMilliunits, 4000);
    expect(sentItem.pickupStoreId, 'wh');

    await picklists.updateItemQuantities(sent.id, [
      sentItem.copyWith(takenQty: sentItem.requestedQty),
    ]);

    final lines = (await pickups.listWaiting());
    expect(lines, isEmpty);
    final pickupsRows = await db.query(
      'sale_pickups',
      where: "kind = 'PICKUP' AND sale_id = 'counter-sale'",
    );
    final total = pickupsRows.fold<int>(
      0,
      (sum, row) => sum + (row['quantity_milliunits'] as int),
    );
    expect(total, 10000);
    // Counter store made whole (+4000), warehouse store down (-4000).
    expect(await onHand('counter'), 14000);
    expect(await onHand('wh'), 46000);
    final op = await db.query(
      'stock_operations',
      where: "source_kind = 'PICKUP_TO_WAREHOUSE'",
    );
    expect(op.single['kind'], 'TRANSFER');
    expect(op.single['store_id'], 'wh');
    expect(op.single['to_store_id'], 'counter');
    expect(op.single['source_id'], sentItem.id);
  });

  test('deleting a sent list before tick frees the quantity again', () async {
    await saveSale(
      id: 'del-sale',
      storeId: 'counter',
      qtyBilling: 10,
      takeNowBilling: 0,
    );
    await pickups.sendToWarehouse(
      saleId: 'del-sale',
      quantitiesMilliunits: {'item-del-sale': 8000},
      warehouseStoreId: 'wh',
      userId: 'owner-1',
    );
    var line = (await pickups.listWaiting()).single.lines.single;
    expect(line.atWarehouseMilliunits, 8000);
    expect(line.freeMilliunits, 2000);

    final sent = (await picklists.getPicklists()).single;
    await picklists.deletePicklist(sent.id);
    line = (await pickups.listWaiting()).single.lines.single;
    expect(line.atWarehouseMilliunits, 0);
    expect(line.freeMilliunits, 10000);
  });

  test('a sale without ቀሪ እቃ gets a list of the whole sale',
      () async {
    await saveSale(
      id: 'old-sale',
      storeId: 'wh',
      qtyBilling: 3,
      collectLater: false,
    );
    expect(await db.query('sale_pickups'), isEmpty);
    final list = (await picklists.getPicklists()).single;
    final item = (await picklists.getItems(list.id)).single;
    expect(item.pickupMilliunits, isNull);
    await picklists.updateItemQuantities(list.id, [
      item.copyWith(takenQty: item.requestedQty),
    ]);
    // Everything was sold and taken: nothing of it was ever waiting.
    expect(await db.query('sale_pickups'), isEmpty);
    expect(
      (await picklists.getPicklists()).single.status,
      Picklist.statusCompleted,
    );
  });

  test('more goods in the sale leave the stock and wait in ቀሪ እቃ', () async {
    await saveSale(id: 's-more', storeId: 'wh', qtyBilling: 5, takeNowBilling: 5000);
    await sales.editSale(
      const SaleEdit(
        saleId: 's-more',
        expectedRevision: 0,
        newLines: [
          SaleEditLine(
            productId: 'prod-1',
            unitIndex: 0,
            quantityMilliunits: 8000,
            unitPriceMinorUnits: 1000,
          ),
        ],
        newPayments: SalePaymentSplit(cash: 8000, bank: 0, loan: 0),
        kind: 'ITEMS',
      ),
      userId: 'owner-1',
    );
    final stock = await db.query('store_inventory', where: "store_id = 'wh'");
    expect(stock.single['on_hand_milliunits'], 42000);
    final waiting = (await SqflitePickupRepository(db).listWaiting()).single;
    expect(waiting.lines.single.waitingMilliunits, 8000);
    expect(waiting.lines.single.atWarehouseMilliunits, 5000);
  });
}
