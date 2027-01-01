import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// The workers' price of a faktur goes into the workers' pay ledger once, in
/// full, when the faktur is finished (everything given or sent to ቀሪ እቃ).
/// Only goods refunded before they are taken are deducted. The server's half
/// is in backend/supabase/tests/faktur_test.sql and bulk_orders_test.sql.
void main() {
  const shop = '00000000-0000-0000-0000-000000000001';
  const owner = 'owner-1';
  late Database db;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteWorkersPayRepository workers;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    bulk = SqfliteBulkOrderRepository(db);
    workers = SqfliteWorkersPayRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': owner,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('stores', {
      'id': 'main',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    for (final id in ['sugar', 'flour']) {
      await db.insert('products', {
        'id': id,
        'name': id,
        'code': id,
        'unit': 'kuntal',
        'selling_price_minor_units': 10000,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('store_inventory', {
        'id': 'si-$id',
        'store_id': 'main',
        'product_id': id,
        'on_hand_milliunits': 100000,
        'reorder_milliunits': 0,
        'created_at': now,
        'updated_at': now,
      });
    }
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': now,
      'updated_at': now,
    });
    final city = await bulk.saveCity(name: 'Jigjiga', userId: owner);
    await bulk.addBulkCustomer('c-1', cityId: city.id, userId: owner);
  });

  /// Saves faktur `f` with lines named after their product.
  Future<void> save(
    Map<String, int> quantities, {
    int sugarWorkers = 1001,
    int flourWorkers = 777,
  }) {
    final now = DateTime.now();
    return bulk.save(
      order: BulkOrder(
        id: 'f',
        customerId: 'c-1',
        storeId: 'main',
        createdBy: owner,
        createdAt: now,
        updatedAt: now,
        lines: [
          for (final (i, e) in quantities.entries.indexed)
            BulkOrderLine(
              id: e.key,
              orderId: 'f',
              lineNo: i + 1,
              productId: e.key,
              productNameSnapshot: e.key,
              unitLabel: 'kuntal',
              unitFactorMilliunits: 1000,
              quantityMilliunits: e.value,
              listPriceMinorUnits: 10000,
              unitPriceMinorUnits: 10000,
              workersPriceMinorUnits: e.key == 'sugar'
                  ? sugarWorkers
                  : flourWorkers,
              createdAt: now,
              updatedAt: now,
            ),
        ],
      ),
      userId: owner,
    );
  }

  Future<void> give(String line, int qty) =>
      bulk.take(lineId: line, quantityMilliunits: qty, userId: owner);
  Future<void> undo(String line, int qty) =>
      bulk.untake(lineId: line, quantityMilliunits: qty, userId: owner);
  Future<void> sendRest() => bulk.leaveForPickup(orderId: 'f', userId: owner);
  Future<void> refund(Map<String, int>? quantities) => bulk.cancelLines(
    orderId: 'f',
    quantitiesMilliunits: quantities,
    refundMethod: 'REST',
    userId: owner,
  );
  Future<List<int>> ledger() async => [
    for (final r in await db.query('workers_pay_entries', orderBy: 'rowid'))
      (r['amount_minor_units'] as num).toInt(),
  ];

  test('recorded once in full when finished; giving ቀሪ እቃ adds nothing',
      () async {
    await save({'sugar': 2500, 'flour': 1333});
    await bulk.release('f', userId: owner);
    await give('sugar', 1000);
    await give('flour', 1333);
    expect(await ledger(), isEmpty);
    await sendRest();
    // 2.5 x 10.01 and 1.333 x 7.77, each rounded once.
    expect(await ledger(), [2503, 1036]);
    await give('sugar', 700);
    await give('sugar', 800);
    expect(await ledger(), [2503, 1036]);

    final rows = await workers.entries();
    expect(
      {for (final r in rows) r.item: (r.quantityMilliunits, r.customerName)},
      {'sugar': (2500, 'Almaz'), 'flour': (1333, 'Almaz')},
    );
  });

  test('refunds of ቀሪ እቃ in parts take off exactly what was recorded',
      () async {
    await save({'sugar': 2500, 'flour': 1333});
    await bulk.release('f', userId: owner);
    await give('sugar', 2500);
    await sendRest();
    await refund({'flour': 333});
    await refund({'flour': 500});
    await refund({'flour': 500});
    expect(await ledger(), [2503, 1036, -259, -388, -389]);
    expect(await workers.balance(), 2503);
  });

  test('goods brought back deduct nothing, and giving again adds nothing',
      () async {
    await save({'sugar': 2500});
    await bulk.release('f', userId: owner);
    await give('sugar', 2500);
    expect(await ledger(), [2503]);
    await undo('sugar', 500);
    expect(await ledger(), [2503]);
    await give('sugar', 500);
    expect(await ledger(), [2503]);
  });

  test('an undone Give before the finish leaves nothing', () async {
    await save({'sugar': 2500, 'flour': 1333});
    await bulk.release('f', userId: owner);
    await give('sugar', 2500);
    await undo('sugar', 2500);
    expect(await ledger(), isEmpty);
    // Nothing was given: cancelling the whole faktur pays no worker.
    await refund(null);
    expect(await ledger(), isEmpty);
  });

  test('editing a finished faktur changes only the difference', () async {
    await save({'sugar': 2500, 'flour': 1000});
    await bulk.release('f', userId: owner);
    await give('sugar', 1000);
    await sendRest();
    expect(await ledger(), [2503, 777]);
    await save({'sugar': 1500});
    expect(await ledger(), [2503, 777, -1001, -777]);
    expect(await workers.balance(), 1502);
  });

  test('half given under the old rule: only the rest is added', () async {
    await save({'sugar': 3000});
    await bulk.release('f', userId: owner);
    await give('sugar', 1000);
    final take = (await db.query('bulk_order_takes')).single['id'];
    await db.insert('workers_pay_entries', {
      'id': 'wp:load:$take',
      'kind': 'BULK_LOAD',
      'source_id': take,
      'amount_minor_units': 1001,
      'created_by': owner,
      'created_at': DateTime.now().toIso8601String(),
    });
    await give('sugar', 2000);
    expect(await ledger(), [1001, 2002]);
    // Cancelling after everything was taken and brought back in part.
    await undo('sugar', 1000);
    await refund(null);
    expect(await workers.balance(), 2002);
  });

  test('a row the cloud did not count comes back as zero and is not shown',
      () async {
    await save({'sugar': 2500});
    await bulk.release('f', userId: owner);
    await give('sugar', 2500);
    final row = (await db.query('workers_pay_entries')).single;
    await SqfliteSyncOutboxRepository(db).markSynced([
      for (final e in await SqfliteSyncOutboxRepository(db).pending()) e.id,
    ]);
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'workers_pay_entries': [
            {...row, 'customer_id': shop, 'amount_minor_units': 0},
          ],
        },
      ),
    );
    expect(await workers.balance(), 0);
    expect(await workers.entries(), isEmpty);
    // The next change of the faktur records what is still due.
    await undo('sugar', 500);
    await give('sugar', 500);
    expect(await workers.balance(), 2503);
  });
}
