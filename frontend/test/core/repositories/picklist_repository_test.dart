import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';

import '../../helpers/sale_fixtures.dart';

// Soft-delete + edit behaviour of the Warehouse picklist store. A delete must
// never physically remove a row: it writes a tombstone that syncs to every
// device, and every read filters it out.
void main() {
  late Database db;
  late SqflitePicklistRepository repository;

  final now = DateTime(2026, 11, 11, 10);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqflitePicklistRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  Picklist header({String status = Picklist.statusPending, String id = 'p1'}) =>
      Picklist(
        id: id,
        customerName: 'Aymen',
        status: status,
        createdBy: 'u1',
        createdAt: now,
        updatedAt: now,
      );

  PicklistItem item({
    String id = 'i1',
    String product = 'Sugar',
    int requested = 5,
    int taken = 0,
    int price = 4550,
  }) => PicklistItem(
    id: id,
    picklistId: 'p1',
    productName: product,
    requestedQty: requested,
    takenQty: taken,
    unit: 'Karton',
    unitPriceMinorUnits: price,
    lineTotalMinorUnits: price * requested,
    updatedAt: now,
  );

  Future<List<Map<String, Object?>>> outbox(String entityType) async {
    final rows = await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [entityType],
    );
    return rows;
  }

  test('more than the list has can not be given', () async {
    await repository.createPicklist(header(), [item(requested: 5)]);
    await expectLater(
      repository.updateItemQuantities('p1', [item(requested: 5, taken: 6)]),
      throwsA(isA<Exception>()),
    );
    expect((await repository.getItems('p1')).single.takenQty, 0);
  });

  test('a list whose line total cannot be represented is rejected', () async {
    await expectLater(
      // 2,000,000,000 x 2 is above the cloud's 32-bit money column.
      repository.createPicklist(header(), [
        item(requested: 2, price: 2000000000),
      ]),
      throwsA(isA<Exception>()),
    );
    expect(await repository.getPicklists(), isEmpty);
  });

  test(
    'creating a list recomputes the total and clamps taken progress',
    () async {
      await repository.createPicklist(header(), [
        PicklistItem(
          id: 'i1',
          picklistId: 'p1',
          productName: '  Sugar  ',
          requestedQty: 5,
          takenQty: 9,
          unit: 'Karton',
          unitPriceMinorUnits: 4550,
          lineTotalMinorUnits: 1,
          updatedAt: now,
        ),
      ]);

      final line = (await repository.getItems('p1')).single;
      expect(line.productName, 'Sugar');
      expect(line.takenQty, 5);
      expect(line.lineTotalMinorUnits, 4550 * 5);
    },
  );

  test('deleting the last active line also tombstones the header', () async {
    await repository.createPicklist(header(), [item()]);

    await repository.deletePicklistItem('p1', 'i1');

    expect(await repository.getItems('p1'), isEmpty);
    expect(await repository.getPicklists(), isEmpty);
    final rows = await db.query('picklists');
    expect(rows.single['deleted_at'], isNotNull);

    // The tombstone travels as an UPSERT, not a DELETE (the cloud refuses a
    // device DELETE), and its payload carries the timestamp.
    final payloads = (await outbox('picklist_item'))
        .map((row) => jsonDecode(row['payload'] as String) as Map)
        .toList();
    final deleted = payloads.last['picklist_item'] as Map;
    expect(deleted['deleted_at'], isNotNull);
  });

  test('deleting a whole list hides the header and every line', () async {
    await repository.createPicklist(header(), [
      item(id: 'i1'),
      item(id: 'i2', product: 'Flour'),
    ]);

    await repository.deletePicklist('p1');

    expect(await repository.getPicklists(), isEmpty);
    expect(await repository.getItems('p1'), isEmpty);
    final lines = await db.query('picklist_items');
    expect(lines, hasLength(2));
    expect(lines.every((row) => row['deleted_at'] != null), isTrue);
  });

  test('a completed list stays frozen for giving and delete', () async {
    await repository.createPicklist(header(status: Picklist.statusCompleted), [
      item(taken: 5),
    ]);

    await expectLater(
      repository.updateItemQuantities('p1', [item(taken: 1)]),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      repository.deletePicklistItem('p1', 'i1'),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      repository.deletePicklist('p1'),
      throwsA(isA<Exception>()),
    );
    expect(await repository.getPicklists(), hasLength(1));
    expect(await repository.getItems('p1'), hasLength(1));
  });

  // An auto-picklist line is linked to its sale line (`sale_item_id`),
  // so giving it records a PICKUP for the line's waiting quantity in the
  // same transaction. Manual lists carry no link and stay untouched.
  group('auto-picklist pickup link', () {
    Future<void> seedCollectLaterSale() async {
      final stamp = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 'owner-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'created_at': stamp,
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
        'opened_at': stamp,
      });
      await db.insert('pos_customers', {
        'id': 'c-1',
        'name': 'Walk-in Customer',
        'created_at': stamp,
        'updated_at': stamp,
      });
      await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
      await SqfliteSaleRepository(db).saveSale(
        Sale(
          id: 'sale-1',
          receiptNumber: 'CL-1',
          cashierId: 'owner-1',
          deviceId: 'd-1',
          shiftId: 'shift-1',
          customerId: 'c-1',
          customerName: 'Walk-in Customer',
          collectLater: true,
          subtotalMinorUnits: 10000,
          discountMinorUnits: 0,
          totalMinorUnits: 10000,
          amountPaidMinorUnits: 10000,
          changeMinorUnits: 0,
          createdAt: DateTime.now(),
          items: [
            SaleItem(
              id: 'item-1',
              saleId: 'sale-1',
              productId: 'prod-1',
              stockStoreId: 'store-1',
              productNameSnapshot: 'Test Product',
              unitPriceSnapshotMinorUnits: 10000,
              quantityText: '1',
              billingQuantityMilliunits: 1000,
              lineTotalMinorUnits: 10000,
              takeNowBillingMilliunits: 0,
            ),
          ],
        ),
      );
    }

    Future<void> linkItemToSale(String itemId) => db.update(
      'picklist_items',
      {'sale_item_id': 'item-1', 'pickup_milliunits': 1000},
      where: 'id = ?',
      whereArgs: [itemId],
    );

    Future<void> give(int taken) =>
        repository.updateItemQuantities('p1', [item(taken: taken)]);

    Future<List<Map<String, Object?>>> pickupRows() =>
        db.query('sale_pickups');

    test('giving a linked line records a PICKUP for the waiting qty', () async {
      await seedCollectLaterSale();
      await repository.createPicklist(header(), [item()]);
      await linkItemToSale('i1');

      await give(5);

      final pickups = await pickupRows();
      expect(pickups, hasLength(1));
      expect(pickups.single['kind'], 'PICKUP');
      expect(pickups.single['sale_id'], 'sale-1');
      expect(pickups.single['sale_item_id'], 'item-1');
      // Ordered 1 unit = 1000 smallest-unit milliunits, all still waiting.
      expect(pickups.single['quantity_milliunits'], 1000);
      // The pickup row travels through the transactional outbox.
      final outbox = await db.query(
        'sync_outbox',
        where: 'entity_type = ?',
        whereArgs: [SyncEntities.salePickup],
      );
      expect(outbox, hasLength(1));
    });

    test('a manual picklist line writes no pickup row', () async {
      await seedCollectLaterSale();
      await repository.createPicklist(header(), [item()]);

      await give(5);

      expect(await pickupRows(), isEmpty);
      expect(
        await db.query(
          'sync_outbox',
          where: 'entity_type = ?',
          whereArgs: [SyncEntities.salePickup],
        ),
        isEmpty,
      );
    });

    test('taking back a collected line is refused', () async {
      await seedCollectLaterSale();
      await repository.createPicklist(header(), [item()]);
      await linkItemToSale('i1');

      await give(3);
      await expectLater(
        give(0),
        throwsA(isA<Exception>()),
      );

      // The PICKUP row stays; the ledger is append-only.
      expect(await pickupRows(), hasLength(1));
    });
  });

  Future<void> seedOwner(Database d) => d.insert('users', {
    'id': 'u1',
    'username': 'owner',
    'password_hash': 'x',
    'salt': 'x',
    'role': 'OWNER',
    'permissions': '[]',
    'created_at': now.toIso8601String(),
  });

  test('1.5 kg given, 0.5 undone: 1 kg stays given', () async {
    await seedOwner(db);
    final line = PicklistItem(
      id: 'i1',
      picklistId: 'p1',
      productName: 'Sugar',
      requestedQty: 2000,
      takenQty: 0,
      qtyScale: 1000,
      unit: 'Kg',
      updatedAt: now,
    );
    await repository.createPicklist(header(), [line]);
    await repository.updateItemQuantities('p1', [
      line.copyWith(takenQty: 1500),
    ], userId: 'u1');
    await repository.undoGive('p1', 'i1', 500, userId: 'u1');
    final row = (await db.query('picklist_items')).single;
    expect(row['taken_qty'], 1000);
    expect(row['undone_qty'], 500);
    expect(row['qty_scale'], 1000);
  });

  test('gives from two open screens add up, and say how much', () async {
    await seedOwner(db);
    await repository.createPicklist(header(), [item()]);
    final seen = (await repository.getItems('p1')).single;
    Future<void> give(int n) => repository.updateItemQuantities('p1', [
      seen.copyWith(takenQty: seen.takenQty + n),
    ], userId: 'u1');
    await db.delete('sync_outbox');
    await give(2);
    await give(2);
    await expectLater(give(2), throwsException);
    await repository.undoGive('p1', 'i1', 1, userId: 'u1');

    expect((await repository.getItems('p1')).single.takenQty, 3);
    final gives = [
      for (final row in await outbox(SyncEntities.picklistItem))
        (jsonDecode(row['payload'] as String) as Map)['give'] as Map,
    ];
    expect([for (final g in gives) (g['qty'], g['undone'])],
        [(2, 0), (2, 0), (-1, 1)]);
    expect({for (final g in gives) g['id']}, hasLength(3));
  });

  test('a waiting give of 5 and an undo of 2 end at 3 on both', () async {
    await seedOwner(db);
    final dir = await Directory.systemTemp.createTemp('undo');
    final other = await LocalDatabase.openAt('${dir.path}/b.db');
    addTearDown(() async {
      await other.close();
      await dir.delete(recursive: true);
    });
    await seedOwner(other);
    final b = SqflitePicklistRepository(other);
    for (final r in [repository, b]) {
      await r.createPicklist(header(), [item()]);
      await r.updateItemQuantities('p1', [item(taken: 5)], userId: 'u1');
    }
    await repository.undoGive('p1', 'i1', 2, userId: 'u1');
    final undone = Map<String, dynamic>.of(
      (await db.query('picklist_items')).single,
    );
    Future<void> pull() => SyncPullApplier(
      other,
    ).apply(SyncPullResult(changes: {'picklist_items': [undone]}));

    // B's own give has not reached the server: its row is left alone.
    await pull();
    expect((await b.getItems('p1')).single.takenQty, 5);
    // Sent, so the server's row (the undo) arrives.
    await other.delete('sync_outbox');
    await pull();
    expect((await b.getItems('p1')).single.takenQty, 3);
    expect((await repository.getItems('p1')).single.takenQty, 3);
  });

  test('a line that left its sale cannot be given back to the list', () async {
    await seedOwner(db);
    await db.execute('PRAGMA foreign_keys = OFF');
    await db.insert('sales', {
      'id': 's1',
      'receipt_number': 'R-1',
      'cashier_id': 'u1',
      'device_id': 'd',
      'shift_id': 'sh',
      'subtotal_minor_units': 0,
      'discount_minor_units': 0,
      'total_minor_units': 0,
      'amount_paid_minor_units': 0,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now.toIso8601String(),
    });
    await repository.createPicklist(header(), [item()]);
    await repository.updateItemQuantities('p1', [item(taken: 5)], userId: 'u1');
    // Its sale has no such line any more, as after a swap.
    await db.update('picklists', {'sale_id': 's1'});
    await expectLater(
      repository.undoGive('p1', 'i1', 2, userId: 'u1'),
      throwsA(predicate((e) => '$e'.contains('no longer on the sale'))),
    );
    expect((await repository.getItems('p1')).single.takenQty, 5);
  });
}
