import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

const _storeA = 'op-store-a';
const _storeB = 'op-store-b';
const _productId = 'op-prod';
const _actorId = 'owner-1';

Map<String, Object?> _stockRow(String id, String storeId,
        {int onHand = 10000, int cloudOnHand = 10000, int seq = 0}) =>
    {
      'id': id,
      'store_id': storeId,
      'product_id': _productId,
      'on_hand_milliunits': onHand,
      'cloud_on_hand_milliunits': cloudOnHand,
      'reorder_milliunits': 500,
      'movement_sync_seq': seq,
      'created_at': '2026-12-01T00:00:00Z',
      'updated_at': '2026-12-01T00:00:00Z',
      'deleted_at': null,
    };

Map<String, Object?> _op({
  String id = 'op-1',
  String kind = 'ADJUSTMENT',
  String status = 'POSTED',
  String storeId = _storeA,
  String? toStoreId,
}) =>
    {
      'id': id,
      'kind': kind,
      'status': status,
      'store_id': storeId,
      'to_store_id': toStoreId,
      'notes': null,
      'created_by': _actorId,
      'created_at': '2026-12-02T00:00:00Z',
      'posted_at': status == 'POSTED' ? '2026-12-02T00:00:01Z' : null,
      'received_at': '2026-12-02T00:00:02Z',
    };

Map<String, Object?> _opMovement({
  required String id,
  required String opId,
  required String kind,
  required String storeId,
  int quantity = 2000,
  int seq = 1,
}) =>
    {
      'id': id,
      'sale_id': null,
      'sale_item_id': null,
      'operation_id': opId,
      'kind': kind,
      'store_id': storeId,
      'product_id': _productId,
      'quantity_milliunits': quantity,
      'occurred_at': '2026-12-02T00:00:00Z',
      'created_at': '2026-12-02T00:00:00Z',
      'created_by': _actorId,
      'cloud_seq': seq,
      'status': 'APPLIED',
      'received_at': '2026-12-02T00:00:02Z',
    };

SyncPullResult _page(Map<String, List<Map<String, Object?>>> changes) =>
    SyncPullResult(changes: changes);

void main() {
  late Database db;

  Future<void> seed() async {
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': _actorId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    for (final s in [
      [_storeA, 'Store A'],
      [_storeB, 'Store B'],
    ]) {
      await db.insert('stores', {
        'id': s[0],
        'name': s[1],
        'pos_direct_deduction': 0,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
      });
    }
    await db.insert('products', {
      'id': _productId,
      'name': 'Op Product',
      'code': 'OP',
      'category': null,
      'unit': 'Pc',
      'selling_price_minor_units': 100,
      'bought_price_minor_units': 60,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert(
        'store_inventory', _stockRow('si-a', _storeA)..addAll({
          'created_at': now,
          'updated_at': now,
        }));
  }

  Future<Map<String, Object?>> stock(String id) async =>
      (await db.query('store_inventory',
              where: 'id = ?', whereArgs: [id]))
          .single;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await seed();
  });

  tearDown(() async => db.close());

  test('posted adjustment op + movement apply balances and ledger once',
      () async {
    final applier = SyncPullApplier(db);
    final page = _page({
      'stock_operations': [_op()],
      'stock_movements': [
        _opMovement(
            id: 'op-1:mv:0',
            opId: 'op-1',
            kind: 'ADJUSTMENT_IN',
            storeId: _storeA),
      ],
    });

    final first = await applier.apply(page);
    final second = await applier.apply(page);

    expect(first.stockOperations, 1);
    expect(first.stockMovements, 1);
    expect(second.stockMovements, 0);
    expect((await stock('si-a'))['cloud_on_hand_milliunits'], 12000);
    expect((await stock('si-a'))['on_hand_milliunits'], 12000);
    expect((await stock('si-a'))['movement_sync_seq'], 1);
    expect(await db.query('stock_operations'), hasLength(1));
    expect(await db.query('stock_movements'), hasLength(1));
  });

  test('transfer applies both legs; destination row is created locally '
      'when missing', () async {
    // Device B never stocked the product at store B.
    await SyncPullApplier(db).apply(
      _page({
        'stock_operations': [
          _op(
            id: 'op-tr',
            kind: 'TRANSFER',
            toStoreId: _storeB,
          ),
        ],
        'stock_movements': [
          _opMovement(
            id: 'op-tr:mv:0',
            opId: 'op-tr',
            kind: 'TRANSFER_OUT',
            storeId: _storeA,
            seq: 1,
          ),
          _opMovement(
            id: 'op-tr:mv:1',
            opId: 'op-tr',
            kind: 'TRANSFER_IN',
            storeId: _storeB,
            seq: 2,
          ),
        ],
      }),
    );

    expect((await stock('si-a'))['cloud_on_hand_milliunits'], 8000);
    final dest = await db.query('store_inventory',
        where: 'store_id = ? AND product_id = ?',
        whereArgs: [_storeB, _productId]);
    expect(dest, hasLength(1));
    // The pulled destination row carries the cloud balance; the movement
    // feed adds its delta on top of the watermark.
    expect(dest.single['on_hand_milliunits'], greaterThanOrEqualTo(2000));
    expect(await db.query('stock_movements'), hasLength(2));
  });

  test('draft op applies without movements; an unsent finish stays',
      () async {
    final applier = SyncPullApplier(db);
    await applier.apply(
      _page({
        'stock_operations': [_op(status: 'DRAFT')],
        'stocktake_lines': [
          {
            'customer_id': 'c',
            'operation_id': 'op-1',
            'product_id': _productId,
            'counted_milliunits': 9000,
            'system_milliunits': 10000,
            'received_at': '2026-12-02T00:00:02Z',
          },
        ],
      }),
    );
    var op = (await db.query('stock_operations')).single;
    expect(op['status'], 'DRAFT');
    expect(await db.query('stocktake_lines'), hasLength(1));
    expect(await db.query('stock_movements'), isEmpty);

    await applier.apply(
      _page({
        'stock_operations': [_op(status: 'POSTED')],
        'stock_movements': [
          _opMovement(
              id: 'op-1:mv:0',
              opId: 'op-1',
              kind: 'STOCKTAKE_OUT',
              storeId: _storeA,
              quantity: 1000),
        ],
      }),
    );
    op = (await db.query('stock_operations')).single;
    expect(op['status'], 'POSTED');
    expect((await stock('si-a'))['cloud_on_hand_milliunits'], 9000);

    // Finished here, not sent yet. (The server itself never goes back.)
    await db.insert('sync_outbox', {
      'id': 'unsent',
      'entity_type': 'stock_operation',
      'entity_id': 'op-1',
      'operation': 'UPSERT',
      'payload': '{}',
      'created_at': '2026-12-12T09:00:00.000',
    });
    await applier.apply(_page({'stock_operations': [_op(status: 'DRAFT')]}));
    op = (await db.query('stock_operations')).single;
    expect(op['status'], 'POSTED');
  });

  test('own pending movement reconciles to APPLIED without double-counting',
      () async {
    // This device posted the adjustment itself: local PENDING movement and
    // projected balance already include the delta.
    await db.insert('stock_operations', {
      'id': 'op-own',
      'kind': 'ADJUSTMENT',
      'status': 'POSTED',
      'store_id': _storeA,
      'to_store_id': null,
      'notes': null,
      'created_by': _actorId,
      'created_at': '2026-12-02T00:00:00Z',
      'posted_at': '2026-12-02T00:00:01Z',
    });
    await db.insert('stock_movements', {
      'id': 'op-own:mv:0',
      'sale_id': null,
      'sale_item_id': null,
      'operation_id': 'op-own',
      'kind': 'ADJUSTMENT_IN',
      'store_id': _storeA,
      'product_id': _productId,
      'quantity_milliunits': 2000,
      'occurred_at': '2026-12-02T00:00:00Z',
      'created_at': '2026-12-02T00:00:00Z',
      'created_by': _actorId,
      'cloud_seq': null,
      'status': 'PENDING',
    });
    await db.update(
      'store_inventory',
      {'on_hand_milliunits': 12000},
      where: 'id = ?',
      whereArgs: ['si-a'],
    );

    await SyncPullApplier(db).apply(
      _page({
        'stock_movements': [
          _opMovement(
            id: 'op-own:mv:0',
            opId: 'op-own',
            kind: 'ADJUSTMENT_IN',
            storeId: _storeA,
            seq: 7,
          )..['created_by'] = 'worker-1',
        ],
      }),
    );

    final movement = (await db.query('stock_movements')).single;
    expect(movement['status'], 'APPLIED');
    expect(movement['cloud_seq'], 7);
    // Somebody else finished the same count first: every device names them.
    expect(movement['created_by'], 'worker-1');
    // cloud_on_hand was 10000; the echo adds its delta once -> 12000, and
    // the visible projection stays 12000 (pending row is now applied).
    expect((await stock('si-a'))['cloud_on_hand_milliunits'], 12000);
    expect((await stock('si-a'))['on_hand_milliunits'], 12000);
    expect((await stock('si-a'))['movement_sync_seq'], 7);
  });
}
