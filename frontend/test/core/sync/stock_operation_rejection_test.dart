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

  /// INV-04: a till adjusts stock out while offline; meanwhile another till's
  /// deduction reaches the cloud first, so the cloud refuses this till's
  /// operation ("Insufficient stock") and the outbox quarantines it. The
  /// refused movement must stop counting against this till's projection, or
  /// the till shows less stock than the cloud forever.
  test('a cloud-refused offline stock operation stops skewing local stock',
      () async {
    final op = await SqfliteStockOperationsRepository(db).postAdjustment(
      storeId: _storeA,
      productId: _productId,
      deltaMilliunits: -10000,
      reason: 'damaged',
      userId: _actorId,
    );
    expect((await stock('si-a'))['on_hand_milliunits'], 0);

    // The other till's adjustment lands in the cloud first: cloud 10 -> 2.
    await SyncPullApplier(db).apply(_page({
      'stock_operations': [_op(id: 'op-other')],
      'stock_movements': [
        _opMovement(
          id: 'op-other:mv:1',
          opId: 'op-other',
          kind: 'ADJUSTMENT_OUT',
          storeId: _storeA,
          quantity: 8000,
          seq: 1,
        ),
      ],
    }));
    expect((await stock('si-a'))['cloud_on_hand_milliunits'], 2000);

    // This till's push comes back as a permanent refusal.
    final outbox = SqfliteSyncOutboxRepository(db);
    final entry = (await outbox.pending()).firstWhere(
      (e) => e.entityType == SyncEntities.stockOperation && e.entityId == op.id,
    );
    await outbox.markQuarantined({
      entry.id: 'Insufficient stock for Op Product in Store A.',
    });

    // The refused movement no longer counts: the till matches the cloud.
    final row = await stock('si-a');
    expect(row['on_hand_milliunits'], 2000);
    final movements = await db.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [op.id],
    );
    expect(movements.map((m) => m['status']).toSet(), {'REJECTED'});

    // An operator retry puts the movement back in play until the cloud
    // answers again.
    await outbox.retryQuarantined([entry.id]);
    expect((await stock('si-a'))['on_hand_milliunits'], 0);
    final again = await db.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [op.id],
    );
    expect(again.map((m) => m['status']).toSet(), {'PENDING'});
  });
}
