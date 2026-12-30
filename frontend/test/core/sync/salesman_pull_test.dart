import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Serves [tables] once per table; the bought prices only while [grant] says
/// an owner is signed in, as the gateway does.
class _Cloud implements SyncBackend {
  Map<String, List<Map<String, dynamic>>> tables = {};
  bool grant = true;

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome.empty;

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    final table = tables!.single;
    final rows = [
      if (table != 'salesman_item_costs' || grant)
        for (final r in this.tables[table] ?? const <Map<String, dynamic>>[])
          if (cursor == null ||
              '${r['received_at']}'.compareTo('${cursor['received_at']}') > 0)
            r,
    ];
    return SyncPullResult(
      changes: {table: rows},
      nextCursor: rows.isEmpty
          ? null
          : {'received_at': rows.last['received_at'], 'id': rows.last['id']},
      hasMore: false,
    );
  }
}

/// The same cloud answering for all tables at once. It stops after
/// [stopAfter], as the gateway does when an answer grows large.
class _BatchCloud extends _Cloud implements SyncBatchPullBackend {
  String? stopAfter;
  final asked = <List<String>>[];

  @override
  Future<SyncBatchPullResult> pullMany(
    Map<String, Map<String, dynamic>?> cursors, {
    int limit = 1000,
  }) async {
    asked.add([...cursors.keys]);
    final pages = <(String, SyncPullResult)>[];
    for (final MapEntry(key: table, value: cursor) in cursors.entries) {
      final page = await pull(cursor: cursor, limit: limit, tables: [table]);
      if (!page.isEmpty) pages.add((table, page));
      if (table == stopAfter) {
        stopAfter = null;
        final names = [...cursors.keys];
        return SyncBatchPullResult(
          pages: pages,
          next: names[names.indexOf(table) + 1],
        );
      }
    }
    return SyncBatchPullResult(pages: pages);
  }
}

void main() {
  late Database db;
  late _Cloud cloud;
  late SqfliteSalesmanRepository repo;
  var signedIn = 'owner';
  var tick = 0;

  /// A server row: the shop as customer_id, UTC times.
  Map<String, dynamic> row(String id, Map<String, dynamic> more) {
    final at = DateTime.utc(2026, 12, 25, 6, tick++).toIso8601String();
    return {
      'customer_id': 'the-shop',
      'id': id,
      'created_by': 'owner',
      'created_at': at,
      'updated_at': at,
      'received_at': at,
      ...more,
    };
  }

  Map<String, dynamic> item(String id, {String name = 'Sosi', int batch = 1}) =>
      row(id, {
        'base_name': 'Sosi',
        'batch_no': batch,
        'name': name,
        'unit': 'carton',
        'selling_price_minor_units': 100000,
        'quantity_milliunits': 400000,
        'came_at': '2026-12-25T06:00:00Z',
      });
  Map<String, dynamic> sale(String id, {int no = 1, String? given}) => row(id, {
    'sale_no': no,
    'item_id': 'i1',
    'salesman_customer_id': 'c1',
    'quantity_milliunits': 50000,
    'unit_price_minor_units': 100000,
    'released_at': '2026-12-25T06:00:00Z',
    'given_at': given,
  });

  Future<void> sync() =>
      CloudSyncPuller(backend: cloud, db: db, currentUserId: () => signedIn)
          .pullNow();
  Future<SalesmanBookView> book() async {
    final b = await repo.book(userId: 'owner');
    return (
      names: [for (final i in b.items) i.name],
      sales: [for (final s in b.sales) '${s.numberLabel} ${s.customerName}'],
      costs: b.costs,
    );
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    cloud = _Cloud();
    repo = SqfliteSalesmanRepository(db);
    signedIn = 'owner';
    for (final (id, role) in [('owner', 'OWNER'), ('seller', 'CASHIER')]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'x',
        'role': role,
        'permissions': '["salesman"]',
        'is_active': 1,
        'created_at': '2026-12-01T00:00:00.000',
      });
    }
    cloud.tables = {
      'salesman_items': [item('i1')],
      'salesman_customers': [
        row('c1', {'name': 'Omer', 'phone': null}),
      ],
      'salesman_sales': [sale('s1')],
      'salesman_payments': [
        row('p1', {
          'sale_id': 's1',
          'method': 'CASH',
          'amount_minor_units': 500,
        }),
      ],
      'salesman_adjustments': [
        row('a1', {
          'item_id': 'i1',
          'delta_milliunits': -20000,
          'reason': 'megazen',
        }),
      ],
      'salesman_item_costs': [
        row('i1', {'bought_price_minor_units': 90000, 'updated_by': 'owner'}),
      ],
    };
  });

  test('another device\'s Salesman rows arrive, and once', () async {
    await sync();
    await sync();
    final b = await repo.book(userId: 'owner');
    expect(b.sales.single.customerName, 'Omer');
    expect(b.sales.single.paid, 500);
    expect(b.leftOf(b.items.single), 330000);
    expect(b.costs, {'i1': 90000});
    expect(b.items.single.cameAt, DateTime.utc(2026, 12, 25, 6).toLocal());
  });

  test('the bought price leaves the device with the owner', () async {
    await sync();
    signedIn = 'seller';
    await sync();
    expect(await db.query('salesman_item_costs'), isEmpty);
    signedIn = 'owner';
    await sync();
    expect((await book()).costs, {'i1': 90000});
  });

  test('the server gives the number and the name, and undoes a refused step', () async {
    await sync();
    // Made here offline: the server had an S-00002 and a Sosi 2 already.
    final mine = await repo.saveItem(
      name: 'Sosi',
      unit: 'carton',
      boughtPriceMinorUnits: 1,
      sellingPriceMinorUnits: 1,
      quantityMilliunits: 1000,
      userId: 'owner',
    );
    expect((await book()).names, containsAll(['Sosi', 'Sosi 2']));
    final local = (await db.query(
      'salesman_items',
      where: 'id = ?',
      whereArgs: [mine],
    )).single;
    final renamed = {
      ...item(mine, name: 'Sosi 3', batch: 3),
      'updated_at': DateTime.parse(
        local['updated_at'] as String,
      ).toUtc().toIso8601String(),
    };
    cloud.tables['salesman_items']!.add(renamed);
    await sync();
    expect((await book()).names, contains('Sosi 2'), reason: 'not sent yet');
    await db.update('sync_outbox', {'synced_at': 'x'});
    cloud.tables['salesman_items']!.last['received_at'] =
        '2026-12-25T09:00:00Z';
    await sync();
    expect((await book()).names, containsAll(['Sosi', 'Sosi 3']));

    // Cancelled here while the storekeeper gave it on another device.
    await repo.cancel('s1', userId: 'owner');
    await db.update(
      'sync_outbox',
      {'status': 'quarantined'},
      where: 'entity_id = ?',
      whereArgs: ['s1'],
    );
    cloud.tables['salesman_sales'] = [
      {
        ...sale('s1', no: 7, given: '2026-12-25T07:00:00Z'),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        'received_at': '2026-12-25T09:30:00Z',
      },
    ];
    await sync();
    final after = (await repo.book(userId: 'owner')).sale('s1');
    expect(after.isCancelled, isFalse);
    expect(after.givenAt, isNotNull);
    expect(after.numberLabel, 'S-00007');
  });

  test('an undone give arrives from another device', () async {
    cloud.tables['salesman_sales'] = [
      sale('s1', given: '2026-12-25T07:00:00Z'),
    ];
    await sync();
    expect((await repo.book(userId: 'owner')).sale('s1').givenAt, isNotNull);
    cloud.tables['salesman_sales'] = [
      {
        ...sale('s1'),
        'give_undone_at': '2026-12-25T08:00:00Z',
        'give_undone_by': 'owner',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        'received_at': '2026-12-25T09:30:00Z',
      },
    ];
    await sync();
    expect((await repo.book(userId: 'owner')).sale('s1').givenAt, isNull);
    expect(
      (await db.query('salesman_sales')).single['give_undone_by'],
      'owner',
    );
  });

  test('an undo the cloud refused counts the payment again', () async {
    cloud.tables['salesman_payments']!.single['method'] = 'BANK';
    await sync();
    final paid = (await repo.book(userId: 'owner')).sale('s1').payments.single;
    await repo.undoPayment(paid, userId: 'owner');
    expect((await repo.book(userId: 'owner')).sale('s1').paid, 0);
    final entry = (await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [SyncEntities.salesmanPayment],
    )).single;
    await SqfliteSyncOutboxRepository(
      db,
    ).markQuarantined({entry['id'] as String: 'This sale is cancelled.'});
    await sync();
    expect((await repo.book(userId: 'owner')).sale('s1').paid, 500);
  });

  test('returns, undos and cancel refunds arrive', () async {
    cloud.tables['salesman_returns'] = [
      row('r1', {
        'sale_id': 's1',
        'quantity_milliunits': 5000,
        'cash_minor_units': 100,
        'bank_minor_units': 0,
        'bank_name': null,
        'reason': 'broken',
        'created_by': 'owner',
      }),
    ];
    cloud.tables['salesman_payments'] = [
      row('p1', {
        'sale_id': 's1',
        'method': 'CASH',
        'amount_minor_units': 500,
        'status': 'REJECTED',
        'undone_at': '2026-12-25T07:00:00Z',
        'undone_by': 'owner',
      }),
    ];
    cloud.tables['salesman_sales'] = [
      {
        ...sale('s1', given: '2026-12-25T06:00:00Z'),
        'refund_cash_minor_units': 100,
        'refund_bank_minor_units': 0,
      },
    ];
    await sync();
    await sync();
    final s = (await repo.book(userId: 'owner')).sale('s1');
    expect(s.returns.single.reason, 'broken');
    expect(s.returns.single.quantityMilliunits, 5000);
    expect(s.payments.single.undoneAt, isNotNull);
    expect(s.payments.single.counts, isFalse);
    expect(s.refundCashMinorUnits, 100);
  });

  test('purchase edits and workers\' pay are asked for too', () {
    expect(
      CloudSyncPuller.tableOrder,
      containsAll(['purchase_revisions', 'workers_pay_entries']),
    );
    expect(
      CloudSyncPuller.tableOrder,
      isNot(contains('salesman_item_costs')),
      reason: 'only pullNow asks for it, and only for an owner',
    );
  });

  test('one request brings every table, and a quiet round asks once', () async {
    final batch = _BatchCloud()..tables = cloud.tables;
    cloud = batch;
    await sync();
    final b = await book();
    expect(b.sales, ['S-00001 Omer']);
    expect(b.costs, isNotEmpty);
    expect(batch.asked.single, [
      ...CloudSyncPuller.tableOrder,
      'salesman_item_costs',
    ]);
    await sync();
    expect(batch.asked, hasLength(2));
  });

  test('an answer that stopped half way goes on from there', () async {
    final batch = _BatchCloud()
      ..tables = cloud.tables
      ..stopAfter = 'salesman_items';
    cloud = batch;
    await sync();
    expect((await book()).sales, ['S-00001 Omer']);
    expect(batch.asked, hasLength(2));
    expect(batch.asked.last.first, 'salesman_customers');
  });

  test('a seller never asks for the bought prices', () async {
    final batch = _BatchCloud()..tables = cloud.tables;
    cloud = batch;
    signedIn = 'seller';
    await sync();
    expect(batch.asked.single, CloudSyncPuller.tableOrder);
  });
}

typedef SalesmanBookView = ({
  List<String> names,
  List<String> sales,
  Map<String, int> costs,
});
