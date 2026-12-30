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

  test('undo give moves the goods back to the warehouse', () async {
    await saveSale(
      id: 'undo-sale',
      storeId: 'counter',
      qtyBilling: 10,
      takeNowBilling: 6000,
    );
    await pickups.sendToWarehouse(
      saleId: 'undo-sale',
      quantitiesMilliunits: {'item-undo-sale': 4000},
      warehouseStoreId: 'wh',
      userId: 'owner-1',
    );
    final list = (await picklists.getPicklists()).single;
    final item = (await picklists.getItems(list.id)).single;
    final counter = await onHand('counter');
    final warehouse = await onHand('wh');
    await picklists.updateItemQuantities(list.id, [
      item.copyWith(takenQty: item.requestedQty),
    ]);
    expect(await onHand('wh'), warehouse - 4000);
    await picklists.undoGive(
      list.id,
      item.id,
      item.requestedQty,
      userId: 'owner-1',
    );
    expect(await onHand('counter'), counter);
    expect(await onHand('wh'), warehouse);
    expect((await picklists.getPicklists()).single.status, 'PENDING');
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

  test('a fractional warehouse give and refund preserve stock', () async {
    await saveSale(id: 'fraction', storeId: 'counter', qtyBilling: 2, takeNowBilling: 500);
    await pickups.sendToWarehouse(
      saleId: 'fraction', quantitiesMilliunits: {'item-fraction': 1500},
      warehouseStoreId: 'wh', userId: 'owner-1',
    );
    final list = (await picklists.getPicklists()).single;
    final item = (await picklists.getItems(list.id)).single;
    expect((item.requestedQty, item.qtyScale), (1500, 1000));
    await picklists.updateItemQuantities(list.id, [item.copyWith(takenQty: 750)]);
    await pickups.cancelRemainder(
      saleId: 'fraction', cancelMilliunits: {'item-fraction': 750},
      refundMethod: 'CASH', userId: 'owner-1',
    );
    expect(await pickups.listWaiting(), isEmpty);
    expect(await onHand('counter'), 19500);
    expect(await onHand('wh'), 49250);
    final rows = await db.query('sale_pickups', where: "sale_id = 'fraction'");
    expect(rows.where((r) => r['kind'] == 'CANCEL').single['quantity_milliunits'], 750);
  });

  test('part of a partly given list can be refunded in thousandths', () async {
    await saveSale(id: 'part', storeId: 'counter', qtyBilling: 2, takeNowBilling: 0);
    await pickups.sendToWarehouse(
      saleId: 'part', quantitiesMilliunits: {'item-part': 2000},
      warehouseStoreId: 'wh', userId: 'owner-1',
    );
    final list = (await picklists.getPicklists()).single;
    final item = (await picklists.getItems(list.id)).single;
    expect((item.requestedQty, item.takenQty, item.qtyScale), (2, 0, 1));
    await picklists.updateItemQuantities(list.id, [item.copyWith(takenQty: 1)]);
    await pickups.cancelRemainder(
      saleId: 'part', cancelMilliunits: {'item-part': 500},
      refundMethod: 'CASH', userId: 'owner-1',
    );
    final updated = (await picklists.getItems(list.id)).single;
    expect(
      (updated.requestedQty, updated.takenQty, updated.qtyScale),
      (1500, 1000, 1000),
    );
    expect(updated.leftMilliunits, 500);
    final line = (await pickups.listWaiting()).single.lines.single;
    expect((line.waitingMilliunits, line.atWarehouseMilliunits), (500, 500));
    expect(await onHand('counter'), 19500);
    expect(await onHand('wh'), 49000);
    final cancel = await db.query(
      'sale_pickups', where: "sale_id = 'part' AND kind = 'CANCEL'",
    );
    expect(cancel.single['quantity_milliunits'], 500);
  });

  test('refunds are listed by the day they were made with items and money', () async {
    await saveSale(id: 'ref', storeId: 'counter', qtyBilling: 3, takeNowBilling: 0);
    await pickups.cancelRemainder(
      saleId: 'ref', cancelMilliunits: {'item-ref': 500},
      refundMethod: 'CASH', userId: 'owner-1',
    );
    await pickups.cancelRemainder(
      saleId: 'ref', cancelMilliunits: {'item-ref': 250},
      refundMethod: 'BOTH', refundCashMinor: 100, bankName: 'CBE',
      userId: 'owner-1',
    );
    // A swap writes CANCEL rows marked with SWAP:<receipt>.
    await db.insert('sale_pickups', {
      'id': 'swap-row', 'sale_id': 'ref', 'sale_item_id': 'item-ref',
      'kind': 'CANCEL', 'quantity_milliunits': 100, 'refund_minor_units': 100,
      'refund_method': 'CASH', 'created_by': 'owner-1',
      'created_at': DateTime.now().add(const Duration(seconds: 2)).toIso8601String(),
      'note': 'SWAP:R-99',
    });
    final now = DateTime.now();
    final list = await pickups.listRefunds(
      from: now.subtract(const Duration(days: 1)),
      to: now.add(const Duration(days: 1)),
    );
    expect(list, hasLength(3));
    final swap = list.firstWhere((r) => r.id == 'swap-row');
    expect(swap.isSwap, isTrue);
    final both = list.firstWhere((r) => !r.isSwap && r.refundMinorUnits == 250);
    expect(
      [for (final p in both.parts) (p.method, p.bankName, p.amountMinorUnits)],
      [('CASH', null, 100), ('BANK', 'CBE', 150)],
    );
    expect(both.lines.single.quantityMilliunits, 250);
    expect(both.lines.single.amountMinorUnits, 250);
    expect(both.actorName, 'owner');
    expect(both.receiptNumber, 'R-ref');
    expect(both.customerName, 'Walk-in Customer');
    final cash = list.firstWhere((r) => !r.isSwap && r.refundMinorUnits == 500);
    expect(
      [for (final p in cash.parts) (p.method, p.amountMinorUnits)],
      [('CASH', 500)],
    );
    expect(cash.lines.single.productName, 'Flour');
    expect(cash.lines.single.qtyText, '0.5 piece');
    // A refund made today of an older sale is listed today.
    expect(cash.createdAt.isAfter(cash.saleDate.subtract(const Duration(seconds: 1))), isTrue);
  });

  test('items refunded together are one part, and two banks are two parts', () async {
    await saveSale(id: 'two', storeId: 'counter', qtyBilling: 5, takeNowBilling: 0);
    Future<void> row(String id, int amount, String method, String? bank, DateTime at) =>
        db.insert('sale_pickups', {
          'id': id, 'sale_id': 'two', 'sale_item_id': 'item-two',
          'kind': 'CANCEL', 'quantity_milliunits': amount,
          'refund_minor_units': amount, 'refund_method': method,
          'bank_name': bank, 'created_by': 'owner-1',
          'created_at': at.toIso8601String(),
        });
    final now = DateTime.now();
    final later = now.add(const Duration(seconds: 1));
    await row('a', 200, 'CASH', null, now);
    await row('b', 300, 'CASH', null, now);
    await row('c', 200, 'BANK', 'CBE', later);
    await row('d', 300, 'BANK', 'Awash', later);
    final list = await pickups.listRefunds(
      from: now.subtract(const Duration(days: 1)),
      to: now.add(const Duration(days: 1)),
    );
    expect(
      [for (final r in list) [for (final p in r.parts) '${p.method} ${p.bankName} ${p.amountMinorUnits}']],
      [
        unorderedEquals(['BANK CBE 200', 'BANK Awash 300']),
        ['CASH null 500'],
      ],
    );
  });

  test('an edit and a refund bring a deleted store back', () async {
    await saveSale(id: 'del', storeId: 'counter', qtyBilling: 3, takeNowBilling: 0);
    Future<void> delete() => db.update(
        'stores', {'deleted_at': DateTime.now().toIso8601String()},
        where: "id = 'counter'");
    Future<Object?> deleted() async =>
        (await db.query('stores', where: "id = 'counter'")).single['deleted_at'];
    await delete();
    await sales.editSale(const SaleEdit(
      saleId: 'del', expectedRevision: 0, kind: 'ITEMS',
      newLines: [SaleEditLine(productId: 'prod-1', unitIndex: 0,
          quantityMilliunits: 2000, unitPriceMinorUnits: 1000)],
      newPayments: SalePaymentSplit(cash: 2000, bank: 0, loan: 0),
    ), userId: 'owner-1');
    expect(await deleted(), isNull);
    await delete();
    final item = (await db.query('sale_items', where: "sale_id = 'del'")).single['id'] as String;
    await pickups.cancelRemainder(
      saleId: 'del', cancelMilliunits: {item: 1000},
      refundMethod: 'BANK', userId: 'owner-1',
    );
    expect(await deleted(), isNull);
  });

  test('half a carton is sent in kg, and a refund ends the list', () async {
    await db.update('products', {
      'unit': 'carton',
      'pack_units_json': '[{"unit":"kg","factor_milliunits":50000}]',
    });
    await db.update('store_inventory', {'on_hand_milliunits': 100000});
    await sales.saveSale(
      Sale(
        id: 'half',
        receiptNumber: 'R-half',
        cashierId: 'owner-1',
        deviceId: 'd-1',
        shiftId: 'shift-1',
        customerId: 'c-1',
        customerName: 'Walk-in Customer',
        collectLater: true,
        subtotalMinorUnits: 20000,
        discountMinorUnits: 0,
        totalMinorUnits: 20000,
        amountPaidMinorUnits: 20000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'line',
            saleId: 'half',
            productId: 'prod-1',
            stockStoreId: 'counter',
            productNameSnapshot: 'Flour',
            unitPriceSnapshotMinorUnits: 10000,
            quantityText: '2 carton',
            billingQuantityMilliunits: 2000,
            unitFactorMilliunits: 50000,
            lineTotalMinorUnits: 20000,
            takeNowBillingMilliunits: 0,
          ),
        ],
      ),
    );
    Future<List<String>> lists() async => [
      for (final list in await picklists.getPicklists())
        for (final i in await picklists.getItems(list.id))
          '${i.takenQty}/${i.requestedQty} ${i.unit} ${i.lineTotalMinorUnits} '
              '${list.status}',
    ];
    Future<void> send(int qty) => pickups.sendToWarehouse(
      saleId: 'half',
      quantitiesMilliunits: {'line': qty},
      warehouseStoreId: 'wh',
      userId: 'owner-1',
    );
    Future<void> refund(int qty) => pickups.cancelRemainder(
      saleId: 'half',
      cancelMilliunits: {'line': qty},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    await send(50000);
    expect(await lists(), ['0/1 carton 10000 PENDING']);
    await refund(75000);
    expect(await lists(), ['0/25 kg 5000 PENDING']);
    // The rest of a list that was partly given can be refunded too.
    final list = (await picklists.getPicklists()).single;
    final item = (await picklists.getItems(list.id)).single;
    await picklists.updateItemQuantities(list.id, [item.copyWith(takenQty: 10)]);
    await refund(5000);
    expect(await lists(), ['10/20 kg 4000 PARTIAL']);
    await refund(10000);
    expect(await lists(), ['10/10 kg 2000 COMPLETED']);
    expect(await pickups.listWaiting(), isEmpty);
  });

  test('a list whose goods were all refunded is gone', () async {
    await saveSale(id: 'all', storeId: 'counter', qtyBilling: 4, takeNowBilling: 0);
    await pickups.sendToWarehouse(
      saleId: 'all',
      quantitiesMilliunits: {'item-all': 4000},
      warehouseStoreId: 'wh',
      userId: 'owner-1',
    );
    await pickups.cancelRemainder(
      saleId: 'all',
      cancelMilliunits: {'item-all': 4000},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    expect(await picklists.getPicklists(), isEmpty);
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
