import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Throwing away a refused record takes it back completely: the device ends up
/// like one that never made it.
void main() {
  const at = '2026-12-20T09:00:00.000000+00:00';
  const owner = 'owner-1';
  late Database db;
  late Database other;
  late SqfliteSaleRepository sales;
  late SqfliteSyncOutboxRepository outbox;

  /// Everything stock, the Register, ቀሪ እቃ, Warehouse lists, loans and the
  /// reports are worked out from.
  Future<Map<String, List<Map<String, Object?>>>> shown(Database db) async => {
    for (final t in [
      'sales',
      'sale_items',
      'sale_payments',
      'sale_revisions',
      'sale_payment_changes',
      'sale_pickups',
      'void_requests',
      'picklists',
      'picklist_items',
      'credit_repayments',
      'pos_customers',
      'cash_movements',
      'cash_movement_photos',
      'workers_pay_entries',
      'stock_movements',
      'stock_operations',
      'inventory_sync_conflicts',
      'inventory_stock_adjustments',
      'store_inventory',
      'products',
      'shifts',
    ])
      t: [
        for (final r in await db.query(t))
          {
            for (final e in r.entries)
              // Seeded when each database is opened.
              if (e.key != 'updated_at' &&
                  !(t == 'pos_customers' && e.key == 'created_at'))
                e.key: e.value,
          },
      ]..sort((a, b) => '${a['id']}'.compareTo('${b['id']}')),
  };

  Future<void> sell(
    String id, {
    int takeNow = 4000,
    String method = 'CASH',
    String store = 'main',
  }) => sales.saveSale(
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: owner,
      deviceId: 'd-1',
      shiftId: 'sh-1',
      customerId: 'cust-1',
      paymentMethod: method,
      subtotalMinorUnits: 200000,
      discountMinorUnits: 0,
      totalMinorUnits: 200000,
      amountPaidMinorUnits: 200000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      collectLater: takeNow < 4000,
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'rice',
          stockStoreId: store,
          productNameSnapshot: 'Rice',
          unitPriceSnapshotMinorUnits: 50000,
          quantityText: '4',
          billingQuantityMilliunits: 4000,
          lineTotalMinorUnits: 200000,
          takeNowBillingMilliunits: takeNow,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-$id',
          saleId: id,
          method: method,
          amountMinorUnits: 200000,
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );

  Future<void> seed(Database db) async {
    await db.insert('users', {
      'id': owner,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': at,
    });
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'sh-1',
      'cashier_id': owner,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': at,
    });
    await db.insert('stores', {
      'id': 'main',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'auto_picklist': 1,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('products', {
      'id': 'rice',
      'name': 'Rice',
      'code': 'RC',
      'unit': 'kuntal',
      'selling_price_minor_units': 50000,
      'workers_price_minor_units': 1000,
      'is_active': 1,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('store_inventory', {
      'id': 'si',
      'store_id': 'main',
      'product_id': 'rice',
      'on_hand_milliunits': 100000,
      'cloud_on_hand_milliunits': 100000,
      'reorder_milliunits': 5000,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': at,
    });
  }

  Future<SyncOutboxEntry> refuse(String type) async {
    final entry = (await outbox.pending()).firstWhere(
      (e) => e.entityType == type,
    );
    await outbox.markQuarantined({entry.id: 'refused'});
    return entry;
  }

  Future<int> discard(String id, {String userId = owner}) =>
      outbox.discardQuarantined([id], userId: userId);

  setUp(() async {
    final dir = Directory.systemTemp.createTempSync('discard');
    addTearDown(() => dir.deleteSync(recursive: true));
    db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    other = await LocalDatabase.openAt('${dir.path}/other.db');
    addTearDown(other.close);
    sales = SqfliteSaleRepository(db);
    outbox = SqfliteSyncOutboxRepository(db);
    await seed(db);
    await seed(other);
  });

  Future<void> thrownAway(String question) async {
    final entry = await refuse(SyncEntities.sale);
    final preview = await outbox.previewDiscard(entry.id);
    expect(preview.canDiscard, isTrue);
    expect(preview.message, contains(question));
    expect(await discard(entry.id), 1);
    final a = await shown(db), b = await shown(other);
    for (final t in a.keys) {
      expect(a[t], b[t], reason: t);
    }
    // Only the seeded customers are still waiting.
    expect(
      (await outbox.pending()).map((e) => e.entityType).toSet(),
      {SyncEntities.posCustomer},
    );
    expect(await outbox.quarantined(), isEmpty);
    final audit = (await db.query(
      'audit_logs',
      where: "action = 'SYNC_RECORD_DISCARDED'",
    )).single;
    expect(audit['user_id'], owner);
    expect(audit['details'], contains('REC-s1'));
  }

  test('a cash sale', () async {
    await sell('s1');
    expect(await shown(db), isNot(await shown(other)));
    await thrownAway('Sale REC-s1, ');
  });

  test('a loan sale', () async {
    await sell('s1', method: 'LOAN');
    await thrownAway('removed from this device');
  });

  test('a ቀሪ እቃ sale partly collected', () async {
    await sell('s1', takeNow: 1000);
    await SqflitePickupRepository(db).recordPickup(
      saleId: 's1',
      quantitiesMilliunits: {'item-s1': 1000},
      userId: owner,
    );
    await thrownAway('hand-over');
  });

  test('a sale with an edit', () async {
    await sell('s1');
    await sales.editSale(
      const SaleEdit(
        saleId: 's1',
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: [
          SaleEditLine(
            productId: 'rice',
            unitIndex: 0,
            quantityMilliunits: 1000,
            unitPriceMinorUnits: 50000,
          ),
        ],
        newPayments: SalePaymentSplit(cash: 50000, bank: 0, loan: 0),
      ),
      userId: owner,
    );
    await thrownAway('Also removed: 1 edit');
  });

  test('a sale with its list partly given', () async {
    await sell('s1');
    final lists = SqflitePicklistRepository(db);
    final listId = (await db.query('picklists')).single['id'] as String;
    final item = (await lists.getItems(listId)).single;
    await lists.updateItemQuantities(listId, [
      item.copyWith(takenQty: 1),
    ], userId: owner);
    await thrownAway('1 Warehouse list');
  });

  test('ቀሪ እቃ given from another store moves back', () async {
    for (final d in [db, other]) {
      await d.insert('stores', {
        'id': 'counter',
        'name': 'Counter',
        'pos_direct_deduction': 1,
        'auto_picklist': 0,
        'created_at': at,
        'updated_at': at,
      });
      await d.insert('store_inventory', {
        'id': 'sc',
        'store_id': 'counter',
        'product_id': 'rice',
        'on_hand_milliunits': 100000,
        'cloud_on_hand_milliunits': 100000,
        'reorder_milliunits': 5000,
        'created_at': at,
        'updated_at': at,
      });
    }
    await sell('s1', takeNow: 0, store: 'counter');
    await SqflitePickupRepository(db).sendToWarehouse(
      saleId: 's1',
      quantitiesMilliunits: {'item-s1': 4000},
      warehouseStoreId: 'main',
      userId: owner,
    );
    final lists = SqflitePicklistRepository(db);
    final listId = (await db.query('picklists')).single['id'] as String;
    final item = (await lists.getItems(listId)).single;
    await lists.updateItemQuantities(listId, [
      item.copyWith(takenQty: item.requestedQty),
    ], userId: owner);
    expect(
      await db.query('stock_operations', where: "kind = 'TRANSFER'"),
      hasLength(1),
    );
    await thrownAway('1 Warehouse list');
  });

  test('a ቀሪ እቃ sale partly refunded', () async {
    await sell('s1', takeNow: 1000);
    await SqflitePickupRepository(db).cancelRemainder(
      saleId: 's1',
      cancelMilliunits: {'item-s1': 2000},
      refundMethod: 'CASH',
      userId: owner,
    );
    await thrownAway('Sale REC-s1, ');
  });

  test('a voided sale', () async {
    await sell('s1');
    await sales.voidSale('s1', owner, 'mistake', refund: RefundWay.cash);
    await thrownAway('Sale REC-s1, ');
  });

  test('a cash entry goes with its photo and workers pay', () async {
    await SqfliteShiftRepository(
      db,
    ).addCashMovement('sh-1', 'DEPOSIT', 5000, 'float', userId: owner);
    final entry = await refuse(SyncEntities.cashMovement);
    expect(await discard(entry.id), 1);
    expect(await shown(db), await shown(other));
  });

  test('a record the cloud never had stays; a sent one can go', () async {
    Future<SyncOutboxEntry> change(String id) async {
      await db.insert('sync_outbox', {
        'id': id,
        'entity_type': SyncEntities.product,
        'entity_id': 'rice',
        'operation': 'upsert',
        'payload': '{}',
        'created_at': at,
      });
      await outbox.markQuarantined({id: 'refused'});
      return (await outbox.quarantined()).singleWhere((e) => e.id == id);
    }

    final first = await change('a');
    expect(
      (await outbox.previewDiscard(first.id)).message,
      startsWith('This record exists only on this device.'),
    );
    await expectLater(discard(first.id), throwsA(isA<Exception>()));
    expect(await outbox.quarantined(), hasLength(1));
    // The cloud sends the product, so it has it.
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'products': [(await db.query('products')).single],
        },
      ),
    );
    expect(await discard(first.id), 1);
    // Sent and pruned: still known.
    await db.delete('settings', where: "key LIKE 'sent:%'");
    await db.insert('sync_outbox', {
      'id': 'b',
      'entity_type': SyncEntities.product,
      'entity_id': 'rice',
      'operation': 'upsert',
      'payload': '{}',
      'created_at': at,
    });
    await outbox.markSynced(['b']);
    await outbox.pruneSynced();
    expect(await discard((await change('c')).id), 1);
  });

  test('a new shift cannot be taken back', () async {
    await db.insert('sync_outbox', {
      'id': 'x',
      'entity_type': SyncEntities.shift,
      'entity_id': 'sh-1',
      'operation': 'upsert',
      'payload': '{}',
      'created_at': at,
    });
    await outbox.markQuarantined({'x': 'refused'});
    expect((await outbox.previewDiscard('x')).canDiscard, isFalse);
    await expectLater(discard('x'), throwsA(isA<Exception>()));
  });

  test('only the owner can throw away', () async {
    await db.insert('users', {
      'id': 'cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'is_active': 1,
      'created_at': at,
    });
    await sell('s1');
    final entry = await refuse(SyncEntities.sale);
    await expectLater(
      discard(entry.id, userId: 'cashier'),
      throwsA(predicate((e) => '$e'.contains('You may not do this: Throw away a refused sale.'))),
    );
    expect(await db.query('sales'), hasLength(1));
  });
}
