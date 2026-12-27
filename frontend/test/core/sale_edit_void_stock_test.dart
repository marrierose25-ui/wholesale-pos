import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/sale_fixtures.dart';

/// Every way to change a saved sale's items, then a void: stock must follow
/// the edited sale exactly and come back exactly once.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  const owner = 'u-owner';

  SaleItem item(String product, int qty) => SaleItem(
    id: 'i-$product',
    saleId: 's',
    productId: product,
    stockStoreId: 'store-1',
    productNameSnapshot: 'P$product',
    unitPriceSnapshotMinorUnits: 1000,
    quantityText: '$qty pc',
    billingQuantityMilliunits: qty * 1000,
    unitFactorMilliunits: 1000,
    lineTotalMinorUnits: qty * 1000,
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': owner,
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
      'cashier_id': owner,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'a',
      productName: 'Pa',
    );
    for (final p in ['b', 'c']) {
      await db.insert('products', {
        'id': p,
        'name': 'P$p',
        'code': p,
        'unit': 'pc',
        'selling_price_minor_units': 1000,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('store_inventory', {
        'id': 'st-$p',
        'store_id': 'store-1',
        'product_id': p,
        'on_hand_milliunits': 100000,
        'reorder_milliunits': 0,
        'created_at': now,
        'updated_at': now,
      });
    }
    await db.update('products', {'avg_cost_mm': 700});
    sales = SqfliteSaleRepository(db);
    await sales.saveSale(
      Sale(
        id: 's',
        receiptNumber: 'REC-1',
        cashierId: owner,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 15000,
        discountMinorUnits: 0,
        totalMinorUnits: 15000,
        amountPaidMinorUnits: 15000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [item('a', 10), item('b', 5)],
      ),
    );
  });

  tearDown(() => db.close());

  Future<Map<String, int>> stock() async => {
    for (final r in await db.query('store_inventory'))
      r['product_id'] as String: (r['on_hand_milliunits'] as int) ~/ 1000,
  };

  /// What the ledger says left the shop, per product.
  Future<Map<String, int>> ledgerOut() async => {
    for (final r in await db.rawQuery(
      'SELECT product_id, SUM(CASE WHEN kind IN '
      "('SALE_DEDUCTION', 'ADJUSTMENT_OUT') THEN quantity_milliunits "
      'ELSE -quantity_milliunits END) AS q '
      'FROM stock_movements GROUP BY product_id',
    ))
      r['product_id'] as String: (r['q'] as int) ~/ 1000,
  };

  Future<void> edit(Map<String, int> qty, {int revision = 0}) =>
      sales.editSale(
        SaleEdit(
          saleId: 's',
          expectedRevision: revision,
          kind: 'ITEMS',
          newLines: [
            for (final e in qty.entries)
              SaleEditLine(
                productId: e.key,
                unitIndex: 0,
                quantityMilliunits: e.value * 1000,
                unitPriceMinorUnits: 1000,
              ),
          ],
          newPayments: SalePaymentSplit(
            cash: qty.values.fold(0, (a, b) => a + b * 1000),
            bank: 0,
            loan: 0,
          ),
        ),
        userId: owner,
      );

  for (final (name, steps) in <(String, List<Map<String, int>>)>[
    ('not edited', []),
    ('item removed', [{'a': 10}]),
    ('item added', [{'a': 10, 'b': 5, 'c': 2}]),
    ('item replaced', [{'a': 10, 'c': 5}]),
    ('more of an item', [{'a': 12, 'b': 5}]),
    ('less of an item', [{'a': 8, 'b': 5}]),
    ('removed, then added back', [{'a': 10}, {'a': 9, 'b': 7}]),
  ]) {
    test('$name: stock follows the sale, and a void returns it once', () async {
      var last = {'a': 10, 'b': 5};
      for (final (revision, qty) in steps.indexed) {
        await edit(qty, revision: revision);
        last = qty;
      }
      expect(await stock(), {
        for (final p in ['a', 'b', 'c']) p: 100 - (last[p] ?? 0),
      });
      expect(
        (await db.query('sale_items')).map((r) => r['product_id']).toSet(),
        last.keys.toSet(),
      );

      await sales.voidSale('s', owner, 'mistake', refund: RefundWay.cash);
      expect(await stock(), {'a': 100, 'b': 100, 'c': 100});
      expect((await ledgerOut()).values, everyElement(0));
      expect(
        (await db.query('products')).map((r) => r['avg_cost_mm']),
        everyElement(700),
      );
      expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    });
  }

  test('voiding an edited sale averages the cost of what really came back',
      () async {
    await edit({'a': 2, 'b': 5}); // 98 on hand at 700
    await db.update(
      'products',
      {'avg_cost_mm': 1400},
      where: 'id = ?',
      whereArgs: ['a'],
    );
    await sales.voidSale('s', owner, 'mistake', refund: RefundWay.cash);
    final a = (await db.query('products', where: "id = 'a'")).single;
    // (98 x 1400 + 2 x 700) / 100, not the 10 of the first deduction.
    expect(a['avg_cost_mm'], 1386);
  });

  test('goods handed over or at the warehouse can not be edited away',
      () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('sale_pickups', {
      'id': 'pk-1',
      'sale_id': 's',
      'sale_item_id': 'i-b',
      'kind': 'PICKUP',
      'quantity_milliunits': 2000,
      'created_by': owner,
      'created_at': now,
    });
    final handed = throwsA(
      isA<Exception>().having(
        (e) => '$e',
        'message',
        contains('Pb: 2 already handed over'),
      ),
    );
    await expectLater(edit({'a': 10}), handed);
    await expectLater(edit({'a': 10, 'b': 1}), handed);

    await db.insert('picklists', {
      'id': 'pl-1',
      'customer_name': 'x',
      'status': 'PENDING',
      'sale_id': 's',
      'created_by': owner,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('picklist_items', {
      'id': 'pi-1',
      'picklist_id': 'pl-1',
      'product_name': 'Pb',
      'requested_qty': 2,
      'taken_qty': 0,
      'sale_item_id': 'i-b',
      'pickup_milliunits': 2000,
      'updated_at': now,
    });
    await expectLater(
      edit({'a': 10, 'b': 3}),
      throwsA(
        isA<Exception>().having(
          (e) => '$e',
          'message',
          contains('2 is at the warehouse'),
        ),
      ),
    );
    expect(await stock(), {'a': 90, 'b': 95, 'c': 100});
    await edit({'a': 10, 'b': 4});
    expect(await stock(), {'a': 90, 'b': 96, 'c': 100});
  });

  test('a list partly given in the smallest unit follows a sale in cartons',
      () async {
    final now = DateTime.now().toIso8601String();
    await db.update(
      'products',
      {
        'unit': 'carton',
        'pack_units_json': '[{"unit":"kg","factor_milliunits":50000}]',
      },
      where: "id = 'a'",
    );
    await db.update(
      'store_inventory',
      {'on_hand_milliunits': 1000000},
      where: "product_id = 'a'",
    );
    // 3.5 cartons are 175 kg on the list; 149 kg are given.
    await db.update(
      'sale_items',
      {'billing_quantity_milliunits': 3500, 'unit_factor_milliunits': 50000},
      where: "id = 'i-a'",
    );
    await db.insert('picklists', {
      'id': 'pl-1',
      'customer_name': 'x',
      'status': 'PARTIAL',
      'sale_id': 's',
      'created_by': owner,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('picklist_items', {
      'id': 'pi-1',
      'picklist_id': 'pl-1',
      'product_name': 'Pa',
      'requested_qty': 175,
      'taken_qty': 149,
      'unit': 'kg',
      'sale_item_id': 'i-a',
      'updated_at': now,
    });
    await edit({'a': 5, 'b': 5});
    final row = (await db.query('picklist_items', where: "id = 'pi-1'")).single;
    expect((row['requested_qty'], row['taken_qty'], row['unit']), (
      250,
      149,
      'kg',
    ));
  });

  test('another device\'s removal reaches a till that sold the item', () async {
    await db.delete('sync_outbox'); // this till's sale is already in the cloud
    final line = (await db.query('sale_items', where: "id = 'i-a'")).single;
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'sale_revisions': [
            {
              'id': 'rev-1',
              'sale_id': 's',
              'revision_no': 1,
              'edited_by': owner,
              'edited_at': '2026-12-22T09:00:00+00:00',
              'kind': 'ITEMS',
              'before_json': <String, Object?>{},
              'after_json': {
                'lines': [line],
                'payments': [
                  {'method': 'CASH', 'amount_minor_units': 10000},
                ],
                'totals': {'subtotal': 10000, 'discount': 0, 'total': 10000},
              },
            },
          ],
        },
      ),
    );
    final sale = (await db.query('sales')).single;
    expect(sale['edit_count'], 1);
    expect(sale['total_minor_units'], 10000);
    expect((await db.query('sale_items')).single['id'], 'i-a');
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });
}
