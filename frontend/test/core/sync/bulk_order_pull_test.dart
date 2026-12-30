import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// The four bulk-order tables pull like every other ledger —
/// orders/lines newest-wins, takes/payments insert-or-ignore, and a pulled
/// take never moves local stock (the movement arrives via stock_movements).
void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Walk-in Customer',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 5000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  Map<String, Object?> orderRow({int orderNo = 12}) => {
    'id': 'bo-1',
    'order_no': orderNo,
    // As the server sends it: customer_id is the shop.
    'customer_id': '00000000-0000-0000-0000-000000000001',
    'pos_customer_id': 'c-1',
    'store_id': 'store-1',
    'status': 'OPEN',
    'note': null,
    'created_by': 'owner-1',
    'created_at': '2026-12-10T10:00:00+00:00',
    'updated_at': '2026-12-10T10:00:00+00:00',
    'checked_at': '2026-12-11T09:00:00+00:00',
    'checked_by': 'owner-1',
    'released_at': '2026-12-11T09:05:00+00:00',
    'released_by': 'owner-1',
    'cancelled_at': null,
    'cancelled_by': null,
  };

  Map<String, Object?> lineRow() => {
    'id': 'line-1',
    'order_id': 'bo-1',
    'line_no': 1,
    'product_id': 'prod-1',
    'product_name_snapshot': 'Flour',
    'unit_label': null,
    'unit_factor_milliunits': 1000,
    'quantity_milliunits': 2000,
    'list_price_minor_units': 10000,
    'unit_price_minor_units': 9000,
    'workers_price_minor_units': 500,
    'unit_cost_mm': 4000,
    'cancelled_milliunits': 0,
    'created_at': '2026-12-10T10:00:00+00:00',
    'updated_at': '2026-12-10T10:00:00+00:00',
    'deleted_at': null,
  };

  test('a release taken back here returns when another phone gave goods', () async {
    Future<Object?> released() async =>
        (await db.query('bulk_orders')).single['released_at'];
    Future<void> server(String? releasedAt, String updatedAt) =>
        SyncPullApplier(db).apply(SyncPullResult(changes: {
          'bulk_orders': [
            {...orderRow(), 'released_at': releasedAt, 'updated_at': updatedAt},
          ],
          'bulk_order_lines': [lineRow()],
        }));
    await server(null, '2026-12-11T09:00:00+00:00');
    expect(await released(), isNull);
    // The other phone gave goods, so the server keeps the release.
    await server('2026-12-11T09:05:00+00:00', '2026-12-12T09:00:00+00:00');
    expect(await released(), isNotNull);
  });

  test('a line of a refused faktur change goes away again', () async {
    final added = {...lineRow(), 'id': 'line-2', 'line_no': 2};
    await SyncPullApplier(db).apply(
      SyncPullResult(changes: {
        'bulk_orders': [orderRow()],
        'bulk_order_lines': [lineRow(), added],
      }),
    );
    await SyncOutbox.upsert(
      db,
      entityType: SyncEntities.bulkOrder,
      entityId: 'bo-1',
      payload: {
        'lines': [lineRow(), added],
        'base_lines': [lineRow()],
      },
    );
    final outbox = SqfliteSyncOutboxRepository(db);
    final entry = (await outbox.pending()).singleWhere(
      (e) => e.entityType == SyncEntities.bulkOrder,
    );
    // The owner released it on another device first.
    await outbox.markQuarantined({entry.id: 'Only the owner can change it.'});
    expect(
      [for (final l in await db.query('bulk_order_lines')) l['id']],
      ['line-1'],
    );
  });

  test('a refund that another device gave already goes away again', () async {
    Map<String, Object?> pay(String id, String kind) => {
      'id': id,
      'order_id': 'bo-1',
      'kind': kind,
      'method': 'CASH',
      'amount_minor_units': 9000,
      'items_part_minor_units': 9000,
      'workers_part_minor_units': 0,
      'created_by': 'owner-1',
      'created_at': '2026-12-12T09:00:00+00:00',
    };
    await SyncPullApplier(db).apply(
      SyncPullResult(changes: {
        'bulk_orders': [orderRow()],
        'bulk_order_payments': [pay('pay-1', 'PAYMENT'), pay('back-1', 'REFUND')],
      }),
    );
    await SyncOutbox.upsert(
      db,
      entityType: SyncEntities.bulkOrderPayment,
      entityId: 'back-1',
      payload: {'bulk_order_payment': pay('back-1', 'REFUND')},
    );
    final outbox = SqfliteSyncOutboxRepository(db);
    final entry = (await outbox.pending()).singleWhere(
      (e) => e.entityType == SyncEntities.bulkOrderPayment,
    );
    await outbox.markQuarantined({entry.id: 'Refund exceeds the amount paid.'});
    expect(
      [for (final p in await db.query('bulk_order_payments')) p['id']],
      ['pay-1'],
    );
  });

  test('a payment undone on two devices keeps the date the cloud kept', () async {
    Map<String, dynamic> pay(String id, String kind, String at) => {
      'id': id,
      'order_id': 'bo-1',
      'kind': kind,
      'method': 'CASH',
      'amount_minor_units': 9000,
      'items_part_minor_units': 9000,
      'workers_part_minor_units': 0,
      'created_by': 'owner-1',
      'created_at': at,
    };
    Future<void> pull(List<Map<String, dynamic>> payments) =>
        SyncPullApplier(db).apply(
          SyncPullResult(changes: {
            'bulk_orders': [orderRow()],
            'bulk_order_payments': payments,
          }),
        );
    await pull([pay('pay-1', 'PAYMENT', '2026-12-12T09:00:00Z')]);
    await SqfliteBulkOrderRepository(db).undoPayment('pay-1', userId: 'owner-1');
    await pull([
      pay('pay-1', 'PAYMENT', '2026-12-12T10:00:00Z'),
      pay('undo:pay-1', 'UNDO', '2026-12-12T11:00:00Z'),
    ]);
    final rows = await db.query('bulk_order_payments', orderBy: 'id');
    expect(
      [for (final r in rows) DateTime.parse('${r['created_at']}').toUtc().hour],
      [9, 11],
    );
    // The ledger still refuses every other change.
    await expectLater(db.delete('bulk_order_payments'), throwsA(anything));
  });

  test('pull applies all four bulk tables in one page', () async {
    final applier = SyncPullApplier(db);
    final report = await applier.apply(
      SyncPullResult(changes: {
        'bulk_orders': [orderRow()],
        'bulk_order_lines': [lineRow()],
        'bulk_order_takes': [
          {
            'id': 'take-1',
            'order_id': 'bo-1',
            'line_id': 'line-1',
            'kind': 'TAKE',
            'quantity_milliunits': 500,
            'stock_operation_id': 'op-1',
            'created_by': 'owner-1',
            'created_at': '2026-12-12T08:00:00+00:00',
          },
        ],
        'bulk_order_payments': [
          {
            'id': 'pay-1',
            'order_id': 'bo-1',
            'kind': 'PAYMENT',
            'method': 'CASH',
            'amount_minor_units': 9500,
            'items_part_minor_units': 9000,
            'workers_part_minor_units': 500,
            'shift_id': 'shift-1',
            'created_by': 'owner-1',
            'created_at': '2026-12-12T09:00:00+00:00',
          },
        ],
      }),
    );

    expect(report.bulkOrders, greaterThan(0));
    final order = (await db.query('bulk_orders')).single;
    expect(order['order_no'], 12);
    expect(order['checked_at'], isNotNull);
    final line = (await db.query('bulk_order_lines')).single;
    expect(line['unit_cost_mm'], 4000);
    expect((await db.query('bulk_order_takes')).single['kind'], 'TAKE');
    final payment = (await db.query('bulk_order_payments')).single;
    expect(payment['method'], 'CASH');
    expect(payment['items_part_minor_units'], 9000);
  });

  test('an unsent change stays; takes and payments ignore replays',
      () async {
    final applier = SyncPullApplier(db);
    await applier.apply(
      SyncPullResult(changes: {
        'bulk_orders': [orderRow()],
        'bulk_order_lines': [lineRow()],
      }),
    );
    // Changed here and not sent yet: the pulled update is skipped. (By its
    // date alone the local copy no longer wins, since Dec 25: a device whose
    // clock runs ahead kept its own row forever.)
    await db.insert('sync_outbox', {
      'id': 'unsent',
      'entity_type': 'bulk_order',
      'entity_id': 'bo-1',
      'operation': 'UPSERT',
      'payload': '{}',
      'created_at': '2026-12-12T09:00:00.000',
    });
    await applier.apply(
      SyncPullResult(changes: {
        'bulk_orders': [
          {...orderRow(), 'status': 'CANCELLED', 'order_no': 99},
        ],
      }),
    );
    var order = (await db.query('bulk_orders')).single;
    expect(order['status'], 'OPEN');
    expect(order['order_no'], 12);

    // Re-pulling the same take/payment rows is a no-op.
    await applier.apply(
      SyncPullResult(changes: {
        'bulk_order_takes': [
          {
            'id': 'take-1',
            'order_id': 'bo-1',
            'line_id': 'line-1',
            'kind': 'TAKE',
            'quantity_milliunits': 500,
            'stock_operation_id': 'op-1',
            'created_by': 'owner-1',
            'created_at': '2026-12-12T08:00:00+00:00',
          },
        ],
        'bulk_order_payments': [
          {
            'id': 'pay-1',
            'order_id': 'bo-1',
            'kind': 'PAYMENT',
            'method': 'BANK',
            'amount_minor_units': 100,
            'items_part_minor_units': 100,
            'workers_part_minor_units': 0,
            'shift_id': null,
            'created_by': 'owner-1',
            'created_at': '2026-12-12T09:00:00+00:00',
          },
        ],
      }),
    );
    await applier.apply(
      SyncPullResult(changes: {
        'bulk_order_takes': [
          {
            'id': 'take-1',
            'order_id': 'bo-1',
            'line_id': 'line-1',
            'kind': 'TAKE',
            'quantity_milliunits': 500,
            'stock_operation_id': 'op-1',
            'created_by': 'owner-1',
            'created_at': '2026-12-12T08:00:00+00:00',
          },
        ],
        'bulk_order_payments': [
          {
            'id': 'pay-1',
            'order_id': 'bo-1',
            'kind': 'PAYMENT',
            'method': 'BANK',
            'amount_minor_units': 100,
            'items_part_minor_units': 100,
            'workers_part_minor_units': 0,
            'shift_id': null,
            'created_by': 'owner-1',
            'created_at': '2026-12-12T09:00:00+00:00',
          },
        ],
      }),
    );
    expect(await db.query('bulk_order_takes'), hasLength(1));
    expect(await db.query('bulk_order_payments'), hasLength(1));
    order = (await db.query('bulk_orders')).single;
    expect(order['status'], 'OPEN');
  });

  test('a take whose order has not landed is skipped, not fatal', () async {
    final applier = SyncPullApplier(db);
    final report = await applier.apply(
      SyncPullResult(changes: {
        'bulk_order_takes': [
          {
            'id': 'take-orphan',
            'order_id': 'bo-missing',
            'line_id': 'line-missing',
            'kind': 'TAKE',
            'quantity_milliunits': 100,
            'stock_operation_id': 'op-x',
            'created_by': 'owner-1',
            'created_at': '2026-12-12T08:00:00+00:00',
          },
        ],
      }),
    );
    expect(await db.query('bulk_order_takes'), isEmpty);
    expect(report.bulkOrders, greaterThanOrEqualTo(0));
  });
}
