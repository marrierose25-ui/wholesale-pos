import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// What the cloud refuses is taken back on the device that did it, so all the
/// devices show the same. Found by integration/busy_shop_local_test.dart.
void main() {
  const shop = '00000000-0000-0000-0000-000000000001';
  const at = '2026-12-20T09:00:00.000000+00:00';
  const owner = 'owner-1';
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteSyncOutboxRepository outbox;

  /// Everything a page can show, without the times of the last change.
  Future<Map<String, List<Map<String, Object?>>>> shown() async => {
    for (final t in [
      'sales',
      'sale_items',
      'sale_payments',
      'sale_revisions',
      'sale_payment_changes',
      'sale_pickups',
      'picklists',
      'picklist_items',
      'direct_purchases',
      'direct_purchase_lines',
      'purchase_revisions',
      'workers_pay_entries',
      'stock_movements',
      'stock_operations',
      'store_inventory',
    ])
      t: [
        for (final r in await db.query(t))
          {
            for (final e in r.entries)
              if (e.key != 'updated_at') e.key: e.value,
          },
      ]..sort((a, b) => '${a['id']}'.compareTo('${b['id']}')),
  };

  Future<void> sent() async => outbox.markSynced([
    for (final e in await outbox.pending()) e.id,
  ]);

  Future<void> refuse(String type) async {
    final entry = (await outbox.pending()).singleWhere(
      (e) => e.entityType == type,
    );
    await outbox.markQuarantined({entry.id: 'changed on another device'});
    expect((await outbox.quarantined()).single.entityType, type);
  }

  Future<void> sell(String id, {int takeNow = 4000}) => sales.saveSale(
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: owner,
      deviceId: 'd-1',
      shiftId: 'sh-1',
      customerId: 'walk-in',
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
          stockStoreId: 'main',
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
          method: 'CASH',
          amountMinorUnits: 200000,
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    sales = SqfliteSaleRepository(db);
    outbox = SqfliteSyncOutboxRepository(db);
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
  });

  test('a sale edit', () async {
    await sell('s1');
    await sent();
    final before = await shown();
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
    expect(await shown(), isNot(before));
    await refuse(SyncEntities.saleEdit);
    expect(await shown(), before);
  });

  test('an edit made elsewhere waits until the one made here is answered', () async {
    Future<int?> stop(String table, Map<String, Object?> row) async =>
        (await SyncPullApplier(db).apply(
          SyncPullResult(
            changes: {
              table: [
                {...row, 'customer_id': shop},
              ],
            },
          ),
        )).orphanStop?.index;
    await sell('s1');
    final purchases = SqfliteDirectPurchaseRepository(db);
    DirectPurchaseLineInput buy(int qty) => DirectPurchaseLineInput(
      productId: 'rice',
      quantityMilliunits: qty * 1000,
      unitCostMinorUnits: 30000,
    );
    final p = await purchases.createPurchase(
      storeId: 'main',
      paymentMethod: 'CASH',
      userId: owner,
      lines: [buy(10)],
    );
    await sent();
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
    await purchases.editPurchase(
      purchaseId: p.id,
      lines: [buy(7)],
      expectedEditCount: 0,
      userId: owner,
    );
    final sale = {...(await db.query('sale_revisions')).single, 'id': 'their-1'};
    final purchase = {
      ...(await db.query('purchase_revisions')).single,
      'id': 'their-2',
      'old_lines_json': <Object>[],
      'new_lines_json': <Object>[],
    };
    expect(await stop('sale_revisions', sale), 0);
    expect(await stop('purchase_revisions', purchase), 0);
    await refuse(SyncEntities.saleEdit);
    await outbox.markQuarantined({
      for (final e in await outbox.pending())
        if (e.entityType == SyncEntities.purchaseEdit)
          e.id: 'changed on another device',
    });
    expect(await stop('sale_revisions', sale), isNull);
    expect(await stop('purchase_revisions', purchase), isNull);
    expect((await db.query('sale_revisions')).single['id'], 'their-1');
    expect((await db.query('purchase_revisions')).single['id'], 'their-2');
  });

  test('payments changed here on a sale voided elsewhere', () async {
    await sell('s1');
    await sent();
    // Part of it on credit: what was paid is less than the total.
    await db.update('sales', {
      'amount_paid_minor_units': 150000,
      'payment_method': 'MIXED',
    });
    final cloud = {
      ...(await db.query('sales')).single,
      'customer_id': shop,
      'credit_customer_id': 'walk-in',
      'status': 'VOIDED',
      'void_reason': 'wrong',
      'voided_at': at,
      'voided_by': owner,
      'voided_shift_id': 'sh-1',
    };
    await sales.editSale(
      const SaleEdit(
        saleId: 's1',
        expectedRevision: 0,
        kind: 'PAYMENTS',
        newLines: [
          SaleEditLine(
            productId: 'rice',
            unitIndex: 0,
            quantityMilliunits: 4000,
            unitPriceMinorUnits: 50000,
          ),
        ],
        newPayments: SalePaymentSplit(cash: 0, bank: 200000, loan: 0),
      ),
      userId: owner,
    );
    await refuse(SyncEntities.saleEdit);
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'sales': [cloud],
        },
      ),
    );
    final row = (await db.query('sales')).single;
    expect(row['status'], 'VOIDED');
    expect(row['amount_paid_minor_units'], 150000);
    expect(row['payment_method'], 'MIXED');
  });

  test('a line taken off here does not come back from a late answer', () async {
    await sell('s1');
    await sent();
    final late = {...(await db.query('sale_items')).single, 'customer_id': shop};
    await db.insert('products', {
      ...(await db.query('products')).single,
      'id': 'sugar',
      'name': 'Sugar',
      'code': 'SG',
    });
    await db.insert('store_inventory', {
      ...(await db.query('store_inventory')).single,
      'id': 'si-2',
      'product_id': 'sugar',
    });
    await sales.editSale(
      const SaleEdit(
        saleId: 's1',
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: [
          SaleEditLine(
            productId: 'sugar',
            unitIndex: 0,
            quantityMilliunits: 1000,
            unitPriceMinorUnits: 50000,
          ),
        ],
        newPayments: SalePaymentSplit(cash: 50000, bank: 0, loan: 0),
      ),
      userId: owner,
    );
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'sale_items': [late],
        },
      ),
    );
    expect((await db.query('sale_items')).single['product_id'], 'sugar');
  });

  test('a purchase edit', () async {
    final purchases = SqfliteDirectPurchaseRepository(db);
    DirectPurchaseLineInput buy(int qty) => DirectPurchaseLineInput(
      productId: 'rice',
      quantityMilliunits: qty * 1000,
      unitCostMinorUnits: 30000,
    );
    final p = await purchases.createPurchase(
      storeId: 'main',
      paymentMethod: 'CASH',
      userId: owner,
      lines: [buy(10)],
    );
    await sent();
    final before = await shown();
    await purchases.editPurchase(
      purchaseId: p.id,
      lines: [buy(7)],
      expectedEditCount: 0,
      userId: owner,
    );
    expect(await shown(), isNot(before));
    await refuse(SyncEntities.purchaseEdit);
    expect(await shown(), before);
  });

  test('an edited purchase shows the item name the cloud gave it', () async {
    final purchases = SqfliteDirectPurchaseRepository(db);
    DirectPurchaseLineInput buy(int qty) => DirectPurchaseLineInput(
      productId: 'rice',
      quantityMilliunits: qty * 1000,
      unitCostMinorUnits: 30000,
    );
    final p = await purchases.createPurchase(
      storeId: 'main',
      paymentMethod: 'CASH',
      userId: owner,
      lines: [buy(10)],
    );
    await purchases.editPurchase(
      purchaseId: p.id,
      lines: [buy(7)],
      expectedEditCount: 0,
      userId: owner,
    );
    await sent();
    // Someone renamed the item first, and the edit carries no name.
    final line = (await db.query('direct_purchase_lines')).single;
    final revision = (await db.query('purchase_revisions')).single;
    final named = {...line, 'product_name': 'Rice 5kg'};
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'direct_purchases': [
            {...(await db.query('direct_purchases')).single, 'customer_id': shop},
          ],
          'direct_purchase_lines': [
            {...named, 'customer_id': shop},
          ],
          'purchase_revisions': [
            {
              ...revision,
              'customer_id': shop,
              'old_lines_json': [line],
              'new_lines_json': [named],
            },
          ],
        },
      ),
    );
    expect(await db.query('direct_purchase_lines'), [named]);
    expect(
      (await db.query('purchase_revisions')).single['new_lines_json'],
      contains('Rice 5kg'),
    );
  });

  test('lines that arrive in the middle of an edit made elsewhere', () async {
    final purchases = SqfliteDirectPurchaseRepository(db);
    final p = await purchases.createPurchase(
      storeId: 'main',
      paymentMethod: 'CASH',
      userId: owner,
      lines: [
        const DirectPurchaseLineInput(
          productId: 'rice',
          quantityMilliunits: 10000,
          unitCostMinorUnits: 30000,
        ),
      ],
    );
    await sent();
    final header = (await db.query('direct_purchases')).single;
    final old = (await db.query('direct_purchase_lines')).single;
    final line = {...old, 'id': 'new-line', 'quantity_milliunits': 7000};
    final edited = {...header, 'edit_count': 1, 'edited_at': at};
    final revision = {
      'id': 'rev-1',
      'purchase_id': p.id,
      'revision_no': 1,
      'old_lines_json': [old],
      'new_lines_json': [line],
      'old_store_id': 'main',
      'new_store_id': 'main',
      'edited_by': owner,
      'created_at': at,
    };
    Future<void> pull(String table, Map<String, Object?> row) =>
        SyncPullApplier(db).apply(
          SyncPullResult(
            changes: {
              table: [
                {...row, 'customer_id': shop},
              ],
            },
          ),
        );
    Future<void> right() async =>
        expect(await db.query('direct_purchase_lines'), [line]);
    // The new line came before the edited purchase, which cleared the lines.
    await pull('direct_purchase_lines', line);
    await pull('direct_purchases', edited);
    await pull('purchase_revisions', revision);
    await right();
    // The lines were read before the edit and arrive after it.
    await pull('direct_purchase_lines', old);
    await right();
  });

  test('a purchase voided here after somebody edited it', () async {
    final purchases = SqfliteDirectPurchaseRepository(db);
    final p = await purchases.createPurchase(
      storeId: 'main',
      paymentMethod: 'CASH',
      userId: owner,
      lines: [
        const DirectPurchaseLineInput(
          productId: 'rice',
          quantityMilliunits: 10000,
          unitCostMinorUnits: 30000,
        ),
      ],
    );
    await sent();
    Future<Object?> onHand() async => (await db.query(
      'store_inventory',
    )).single['on_hand_milliunits'];
    expect(await onHand(), 110000);
    await purchases.voidPurchase(p.id, reason: 'wrong', userId: owner);
    await PendingOwnerActions.removeConfirmed(
      db,
      {for (final a in await PendingOwnerActions.load(db)) a.dedupeKey},
    );
    await sent();
    expect(await onHand(), 100000);
    // The edit had already taken the rice off: the cloud's void does not.
    final row = (await db.query('direct_purchases')).single;
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'direct_purchases': [
            {...row, 'customer_id': shop, 'status': 'VOIDED', 'edit_count': 1},
          ],
        },
      ),
    );
    expect(
      await db.query(
        'stock_movements',
        where: 'operation_id = ?',
        whereArgs: ['pv-${p.id}'],
      ),
      isEmpty,
    );
    expect(await onHand(), 110000);
  });

  test('waiting goods given', () async {
    await sell('s1', takeNow: 1000);
    await sent();
    final before = await shown();
    await SqflitePickupRepository(db).recordPickup(
      saleId: 's1',
      quantitiesMilliunits: {'item-s1': 2000},
      userId: owner,
    );
    expect(await shown(), isNot(before));
    await refuse(SyncEntities.salePickup);
    expect(await shown(), before);
    // The ledger is guarded again.
    expect(
      await db.query('sqlite_master', where: "name = 'sale_pickups_no_delete'"),
      hasLength(1),
    );
  });

  test('faktur goods another device had given', () async {
    final now = DateTime.now();
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Omer',
      'created_at': at,
      'updated_at': at,
    });
    final repo = SqfliteBulkOrderRepository(db);
    final city = await repo.saveCity(name: 'Jigjiga', userId: owner);
    await repo.addBulkCustomer('c-1', cityId: city.id, userId: owner);
    await repo.save(
      order: BulkOrder(
        id: 'f-1',
        customerId: 'c-1',
        storeId: 'main',
        createdBy: owner,
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'l-1',
            orderId: 'f-1',
            lineNo: 1,
            productId: 'rice',
            productNameSnapshot: 'Rice',
            unitFactorMilliunits: 1000,
            quantityMilliunits: 5000,
            listPriceMinorUnits: 50000,
            unitPriceMinorUnits: 50000,
            workersPriceMinorUnits: 1000,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: owner,
    );
    await repo.release('f-1', userId: owner);
    await sent();
    final before = await shown();
    await repo.take(lineId: 'l-1', quantityMilliunits: 5000, userId: owner);
    expect(await shown(), isNot(before));
    await refuse(SyncEntities.bulkOrderTake);
    expect(await shown(), before);
    expect(await db.query('bulk_order_takes'), isEmpty);
    expect(
      await db.query('sqlite_master', where: "name = 'bulk_order_takes_no_delete'"),
      hasLength(1),
    );
  });

  test('the cloud decides a movement this device had guessed', () async {
    await sell('s1');
    final guess = (await db.query('stock_movements')).single;
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'stock_movements': [
            {
              ...guess,
              'customer_id': shop,
              'quantity_milliunits': 3000,
              'cloud_seq': 9,
              'status': 'APPLIED',
              'occurred_at': at,
              'created_at': at,
            },
          ],
        },
      ),
    );
    final now = (await db.query('stock_movements')).single;
    expect((now['quantity_milliunits'], now['cloud_seq']), (3000, 9));
  });

  test('a stock row known here under another id takes the cloud id', () async {
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'store_inventory': [
            {
              'id': 'cloud-si',
              'customer_id': shop,
              'store_id': 'main',
              'product_id': 'rice',
              'on_hand_milliunits': 100000,
              'reorder_milliunits': 8000,
              'movement_sync_seq': 0,
              // Older than the row here: the cloud's still counts.
              'created_at': '2026-12-01T00:00:00Z',
              'updated_at': '2026-12-01T00:00:00Z',
            },
          ],
        },
      ),
    );
    final row = (await db.query('store_inventory')).single;
    expect((row['id'], row['reorder_milliunits']), ('cloud-si', 8000));
  });
}
