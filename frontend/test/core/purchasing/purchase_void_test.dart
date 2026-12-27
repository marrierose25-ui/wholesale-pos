import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A purchase entered by mistake is taken back. Real SQLite.
/// 20 kg of sugar at 0.50 are on the shelf, 80 kg at 1.00 are bought, so the
/// average is 0.90. A void has to bring back exactly 20 kg at 0.50.
void main() {
  late Database db;
  late SqfliteDirectPurchaseRepository purchases;
  late SqfliteSaleRepository sales;
  late SqfliteWorkersPayRepository pay;
  late DirectPurchase bought;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    purchases = SqfliteDirectPurchaseRepository(db);
    sales = SqfliteSaleRepository(db);
    pay = SqfliteWorkersPayRepository(db);
    final now = DateTime.now().toIso8601String();
    for (final (id, role, features) in [
      ('owner', 'OWNER', '[]'),
      ('sara', 'CASHIER', '["pos","inventory"]'),
      ('till', 'CASHIER', '["pos"]'),
    ]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'y',
        'role': role,
        'permissions': features,
        'created_at': now,
      });
    }
    await db.insert('devices', {'id': 'dev1', 'name': 'Till', 'platform': 'w'});
    await db.insert('shifts', {
      'id': 'sh1',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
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
      'unit': 'Kg',
      'selling_price_minor_units': 200,
      'workers_price_minor_units': 10,
      'avg_cost_mm': 50000,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si1',
      'store_id': 'st1',
      'product_id': 'p1',
      'on_hand_milliunits': 20000,
      'cloud_on_hand_milliunits': 20000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    bought = await purchases.createPurchase(
      storeId: 'st1',
      paymentMethod: 'CASH',
      userId: 'sara',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'p1',
          quantityMilliunits: 80000,
          unitCostMinorUnits: 100,
        ),
      ],
    );
  });

  tearDown(() async => db.close());

  Future<({int stock, int avg, int pay})> state() async => (
    stock:
        (await db.query('store_inventory')).single['on_hand_milliunits'] as int,
    avg: (await db.query('products')).single['avg_cost_mm'] as int,
    pay: await pay.balance(),
  );

  Future<void> sell(int kg) => sales.saveSale(
    Sale(
      id: 'sale-1',
      receiptNumber: 'R-1',
      cashierId: 'owner',
      deviceId: 'dev1',
      shiftId: 'sh1',
      subtotalMinorUnits: kg * 200,
      discountMinorUnits: 0,
      totalMinorUnits: kg * 200,
      amountPaidMinorUnits: kg * 200,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'i1',
          saleId: 'sale-1',
          productId: 'p1',
          stockStoreId: 'st1',
          productNameSnapshot: 'Sugar',
          unitPriceSnapshotMinorUnits: 200,
          quantityText: '$kg Kg',
          billingQuantityMilliunits: kg * 1000,
          lineTotalMinorUnits: kg * 200,
          takeNowBillingMilliunits: kg * 1000,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay1',
          saleId: 'sale-1',
          method: 'CASH',
          amountMinorUnits: kg * 200,
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );

  test('a void takes back stock, average cost and workers pay', () async {
    expect(await state(), (stock: 100000, avg: 90000, pay: 800));
    expect(await purchases.lastUnitCostPerSmallestUnitMm('p1'), 100000);

    await purchases.voidPurchase(
      bought.id,
      reason: 'wrong store',
      userId: 'owner',
    );

    expect(await state(), (stock: 20000, avg: 50000, pay: 0));
    expect(await purchases.lastUnitCostPerSmallestUnitMm('p1'), isNull);
    final voided = (await purchases.getPurchase(bought.id))!;
    expect(voided.isVoided, isTrue);
    expect(voided.voidReason, 'wrong store');
    expect(voided.voidDecidedBy, 'owner');
    final movement = (await db.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: ['pv-${bought.id}'],
    )).single;
    expect(movement['id'], 'pv-${bought.id}:mv:1');
    // The owner's decision waits for the server; the void rows are not queued.
    final action = (await PendingOwnerActions.load(db)).single;
    expect(action.dedupeKey, 'void_purchase:${bought.id}');
    expect(
      await db.query(
        'sync_outbox',
        where: "entity_id LIKE 'pv-%' OR entity_id LIKE 'wp:pvoid:%'",
      ),
      isEmpty,
    );
    await expectLater(
      purchases.voidPurchase(bought.id, reason: 'again', userId: 'owner'),
      throwsA(predicate((e) => '$e'.contains('already voided'))),
    );
    await expectLater(
      purchases.editPurchase(
        purchaseId: bought.id,
        lines: const [
          DirectPurchaseLineInput(
            productId: 'p1',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 100,
          ),
        ],
        expectedEditCount: 0,
        userId: 'owner',
      ),
      throwsException,
    );
    expect(await state(), (stock: 20000, avg: 50000, pay: 0));
  });

  test('an edited purchase is voided with its new lines', () async {
    await purchases.editPurchase(
      purchaseId: bought.id,
      lines: const [
        DirectPurchaseLineInput(
          productId: 'p1',
          quantityMilliunits: 60000,
          unitCostMinorUnits: 90,
        ),
      ],
      expectedEditCount: 0,
      userId: 'owner',
    );
    expect((await state()).pay, 600);
    await purchases.voidPurchase(bought.id, reason: 'x', userId: 'owner');
    expect(await state(), (stock: 20000, avg: 50000, pay: 0));
  });

  test('sold goods block it and name the sale; voiding the sale frees it',
      () async {
    await sell(90);
    final check = await purchases.purchaseVoidCheck(bought.id);
    expect(check.isBlocked, isTrue);
    expect(check.lines.single.shortMilliunits, 70000);
    expect(check.takers.single.id, 'sale-1');
    expect(check.takers.single.reference, 'R-1');
    expect(check.takers.single.customerName, 'Berari');
    expect(check.takers.single.quantityMilliunits, 90000);
    await expectLater(
      purchases.requestPurchaseVoid(bought.id, reason: 'x', userId: 'sara'),
      throwsA(isA<PurchaseVoidBlocked>()),
    );
    await expectLater(
      purchases.voidPurchase(bought.id, reason: 'x', userId: 'owner'),
      throwsA(isA<PurchaseVoidBlocked>()),
    );
    expect(await PendingOwnerActions.load(db), isEmpty);

    await sales.voidSale('sale-1', 'owner', 'back', refund: RefundWay.cash);
    await purchases.voidPurchase(bought.id, reason: 'x', userId: 'owner');
    expect(await state(), (stock: 20000, avg: 50000, pay: 0));
  });

  test('a sale out of the older stock does not block', () async {
    await sell(20);
    expect((await purchases.purchaseVoidCheck(bought.id)).isBlocked, isFalse);
    await purchases.voidPurchase(bought.id, reason: 'x', userId: 'owner');
    expect((await state()).stock, 0);
  });

  test('a cashier asks, the owner decides', () async {
    await expectLater(
      purchases.requestPurchaseVoid(bought.id, reason: 'x', userId: 'till'),
      throwsException,
    );
    await expectLater(
      purchases.requestPurchaseVoid(bought.id, reason: ' ', userId: 'sara'),
      throwsException,
    );
    await purchases.requestPurchaseVoid(
      bought.id,
      reason: 'entered twice',
      userId: 'sara',
    );
    final waiting = (await purchases.pendingPurchaseVoids()).single;
    expect(waiting.voidRequestedBy, 'sara');
    expect(waiting.voidRequestedByName, 'sara');
    expect(await state(), (stock: 100000, avg: 90000, pay: 800));
    final queued = (await db.query(
      'sync_outbox',
      where: "entity_type = 'purchase_void_request'",
    )).single;
    expect(queued['entity_id'], waiting.voidRequestId);
    expect(
      (jsonDecode(queued['payload'] as String) as Map)['purchase_void_request'],
      containsPair('purchase_id', bought.id),
    );
    await expectLater(
      purchases.requestPurchaseVoid(bought.id, reason: 'x', userId: 'sara'),
      throwsException,
    );
    await expectLater(
      purchases.approvePurchaseVoid(waiting.voidRequestId!, userId: 'sara'),
      throwsException,
    );

    await purchases.rejectPurchaseVoid(waiting.voidRequestId!, userId: 'owner');
    expect((await purchases.getPurchase(bought.id))!.voidStatus, 'REJECTED');
    expect(await state(), (stock: 100000, avg: 90000, pay: 800));

    await purchases.requestPurchaseVoid(bought.id, reason: 'y', userId: 'sara');
    final second = (await purchases.pendingPurchaseVoids()).single;
    expect(second.voidRequestId, isNot(waiting.voidRequestId));
    await purchases.approvePurchaseVoid(second.voidRequestId!, userId: 'owner');
    expect(await purchases.pendingPurchaseVoids(), isEmpty);
    expect(await state(), (stock: 20000, avg: 50000, pay: 0));
    expect(
      [for (final a in await PendingOwnerActions.load(db)) a.kind],
      ['reject_purchase_void', 'approve_purchase_void'],
    );
  });

  test('a pull keeps the void while it waits and matches the server rows',
      () async {
    await purchases.voidPurchase(bought.id, reason: 'x', userId: 'owner');
    await db.update('sync_outbox', {
      'synced_at': DateTime.now().toIso8601String(),
    });
    final now = DateTime.now().toUtc().toIso8601String();
    Map<String, dynamic> header(String status, String? voidStatus) => {
      'id': bought.id,
      'store_id': 'st1',
      'payment_method': 'CASH',
      'status': status,
      'void_status': voidStatus,
      'purchased_by': 'sara',
      'purchased_at': now,
      'created_at': now,
      'edit_count': 0,
      'received_at': now,
    };
    Map<String, dynamic> movement(String op, String kind, int n, int seq) => {
      'id': '$op:mv:$n',
      'operation_id': op,
      'kind': kind,
      'store_id': 'st1',
      'product_id': 'p1',
      'quantity_milliunits': 80000,
      'unit_cost_mm': 90000,
      'occurred_at': now,
      'created_at': now,
      'created_by': 'owner',
      'cloud_seq': seq,
      'status': 'APPLIED',
    };
    final applier = SyncPullApplier(db);
    Future<void> pull(Map<String, List<Map<String, dynamic>>> changes) =>
        applier.apply(SyncPullResult(changes: changes));
    // The purchase landed, the void did not yet: the old row must not win.
    await pull({
      'direct_purchases': [header('POSTED', null)],
      'stock_movements': [
        movement('dp-${bought.id}', 'PURCHASE_RECEIPT', 0, 1),
      ],
    });
    expect((await purchases.getPurchase(bought.id))!.isVoided, isTrue);
    expect((await state()).stock, 20000);

    await PendingOwnerActions.removeConfirmed(db, {
      'void_purchase:${bought.id}',
    });
    final serverVoid = {
      'direct_purchases': [header('VOIDED', 'APPROVED')],
      'stock_operations': [
        {
          'id': 'pv-${bought.id}',
          'kind': 'ADJUSTMENT',
          'status': 'POSTED',
          'store_id': 'st1',
          'created_by': 'owner',
          'created_at': now,
          'posted_at': now,
          'source_kind': 'PURCHASE_VOID',
          'source_id': bought.id,
        },
      ],
      'stock_movements': [
        movement('pv-${bought.id}', 'ADJUSTMENT_OUT', 1, 2),
      ],
      'workers_pay_entries': [
        {
          'id': 'wp:pvoid:${bought.id}',
          'kind': 'PURCHASE_EDIT',
          'source_id': bought.id,
          'amount_minor_units': -800,
          'created_by': 'owner',
          'created_at': now,
        },
      ],
    };
    await pull(serverVoid);
    await pull(serverVoid);
    expect((await purchases.getPurchase(bought.id))!.isVoided, isTrue);
    expect((await state()).stock, 20000);
    expect((await state()).pay, 0);
  });

  test('a void made here follows an edit of the workers\' price elsewhere',
      () async {
    final now = DateTime.now().toUtc().toIso8601String();
    Future<void> edited(int no, int delta) => SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'purchase_revisions': [
            {
              'id': 'rev-$no',
              'purchase_id': bought.id,
              'revision_no': no,
              'old_lines_json': '[]',
              'new_lines_json': '[]',
              'old_store_id': 'st1',
              'new_store_id': 'st1',
              'edited_by': 'owner',
              'created_at': now,
            },
          ],
          'workers_pay_entries': [
            {
              'id': 'wp:pedit:rev-$no',
              'kind': 'PURCHASE_EDIT',
              'source_id': 'rev-$no',
              'amount_minor_units': delta,
              'created_by': 'owner',
              'created_at': now,
            },
          ],
        },
      ),
    );
    Future<List<Object?>> voidRow() async => [
      for (final r in await db.query(
        'workers_pay_entries',
        where: 'id = ?',
        whereArgs: ['wp:pvoid:${bought.id}'],
      ))
        r['amount_minor_units'],
    ];
    await purchases.voidPurchase(bought.id, reason: 'x', userId: 'owner');
    expect(await voidRow(), [-800]);
    await edited(1, -300);
    expect(await voidRow(), [-500]);
    // No workers' price is left: the cloud writes no row for its void, so
    // there is nothing that would correct the one of this device.
    await edited(2, -500);
    expect(await voidRow(), isEmpty);
    expect((await state()).pay, 0);
  });
}
