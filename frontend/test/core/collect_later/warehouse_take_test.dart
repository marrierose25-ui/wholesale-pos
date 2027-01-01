import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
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
    // Line total is the take-now share (30 of 60).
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
      (await picklists.getItems(picklistId)).single.copyWith(takenQty: 30),
    ]);
    rows = await db.query(
      'sale_pickups',
      where: "kind = 'PICKUP'",
      orderBy: 'rowid ASC',
    );
    expect(rows.length, 2);
    expect(rows[1]['quantity_milliunits'], 20000);

    // A screen still showing 0 given can not give its 10 again.
    for (final stale in [line, (await picklists.getItems(picklistId)).single]) {
      await expectLater(
        picklists.updateItemQuantities(picklistId, [
          stale.copyWith(takenQty: 10),
        ]),
        throwsA(isA<Exception>()),
      );
    }
  });

  test('undo give puts the ቀሪ እቃ and the list back', () async {
    final listId = await saleCollectLater('sale-3');
    final line = (await picklists.getItems(listId)).single;
    await picklists.updateItemQuantities(listId, [
      line.copyWith(takenQty: 30),
    ]);
    Future<void> undo(int quantity, {String by = ownerId}) =>
        picklists.undoGive(
          listId,
          line.id,
          quantity,
          userId: by,
        );
    Matcher says(String text) => throwsA(
      predicate((e) => '$e'.contains(text), 'says "$text"'),
    );
    await expectLater(undo(1, by: 'nobody'), says('User not found.'));
    await expectLater(undo(31), says('Only 30 can be undone.'));

    await undo(10);
    expect((await picklists.getItems(listId)).single.takenQty, 20);
    expect((await picklists.getPicklists()).single.status, 'PARTIAL');
    var waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.collectedMilliunits, 20000);
    expect(waiting.waitingMilliunits, 40000);
    expect(waiting.atWarehouseMilliunits, 10000);
    // The row reaches the server like every hand-over.
    final row = (await db.query(
      'sale_pickups',
      where: "kind = 'UNDO_PICKUP'",
    )).single;
    expect(row['quantity_milliunits'], 10000);
    expect(
      await db.query('sync_outbox', where: 'entity_id = ?', whereArgs: [
        row['id'],
      ]),
      hasLength(1),
    );
    expect(
      (await db.query(
        'audit_logs',
        where: "action = 'PICKLIST_GIVE_UNDONE'",
      )).single['details'],
      contains('of Zeyt to Abebe Kebede.'),
    );

    // Given again, it is as if nothing was undone.
    await picklists.updateItemQuantities(listId, [
      (await picklists.getItems(listId)).single.copyWith(takenQty: 30),
    ]);
    waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.collectedMilliunits, 30000);

    await db.update('sales', {'status': 'VOIDED'});
    await expectLater(undo(1), says('This sale is voided.'));
  });

  test('undo of a hand-over from ቀሪ እቃ', () async {
    final listId = await saleCollectLater('sale-4');
    final line = (await picklists.getItems(listId)).single;
    await picklists.updateItemQuantities(listId, [
      line.copyWith(takenQty: 30),
    ]);
    await pickups.recordPickup(
      saleId: 'sale-4',
      quantitiesMilliunits: {'item-sale-4': 12000},
      userId: ownerId,
    );
    Future<void> undo(int quantity, {String by = ownerId}) =>
        pickups.undoPickup(
          saleId: 'sale-4',
          saleItemId: 'item-sale-4',
          quantityMilliunits: quantity,
          userId: by,
        );
    Matcher says(String text) => throwsA(
      predicate((e) => '$e'.contains(text), 'says "$text"'),
    );
    await expectLater(undo(1000, by: ''), says('User not found.'));
    // The 30 of the list are undone on the list.
    await expectLater(undo(12001), says('Undo them there.'));
    await undo(12000);
    final waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.collectedMilliunits, 30000);
    expect(waiting.waitingMilliunits, 30000);
    expect(
      (await db.query(
        'audit_logs',
        where: "action = 'PICKUP_UNDONE'",
      )).single['details'],
      'Undid handing over 12 of Zeyt to Abebe Kebede.',
    );
  });

  test('an undo made on another device arrives', () async {
    await saleCollectLater('sale-5');
    Map<String, dynamic> row(String id, String kind, int quantity) => {
      'id': id,
      'sale_id': 'sale-5',
      'sale_item_id': 'item-sale-5',
      'kind': kind,
      'quantity_milliunits': quantity,
      'refund_minor_units': 0,
      'created_by': ownerId,
      'created_at': '2026-12-30T08:00:00Z',
    };
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'sale_pickups': [
            row('p-1', 'PICKUP', 9000),
            row('p-2', 'UNDO_PICKUP', 4000),
          ],
        },
      ),
    );
    final waiting = (await pickups.listWaiting()).single.lines.single;
    expect(waiting.collectedMilliunits, 5000);
  });
}
