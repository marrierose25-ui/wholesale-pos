import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

const _storeId = 'store-direct';
const _productId = 'product-1';
const _stockId = 'stock-1';
const _saleId = 'sale-1';
const _itemId = 'item-1';
const _actorId = 'owner-1';

Map<String, Object?> _store({bool direct = true}) => {
  'id': _storeId,
  'name': 'Direct store',
  'pos_direct_deduction': direct,
  'created_at': '2026-12-01T00:00:00Z',
  'updated_at': '2026-12-01T00:00:00Z',
  'deleted_at': null,
};

Map<String, Object?> _product() => {
  'id': _productId,
  'name': 'Sugar',
  'code': 'SUGAR',
  'category': null,
  'unit': 'Kg',
  'selling_price_minor_units': 5000,
  'bought_price_minor_units': 3000,
  'is_active': 1,
  'created_at': '2026-12-01T00:00:00Z',
  'updated_at': '2026-12-01T00:00:00Z',
};

Map<String, Object?> _stock({
  int onHand = 5000,
  int sequence = 0,
  String updatedAt = '2026-12-01T00:00:00Z',
}) => {
  'id': _stockId,
  'store_id': _storeId,
  'product_id': _productId,
  'on_hand_milliunits': onHand,
  'reorder_milliunits': 100,
  'movement_sync_seq': sequence,
  'created_at': '2026-12-01T00:00:00Z',
  'updated_at': updatedAt,
  'deleted_at': null,
};

Map<String, Object?> _saleItem({String? storeId = _storeId}) => {
  'id': _itemId,
  'sale_id': _saleId,
  'product_id': _productId,
  'stock_store_id': storeId,
  'product_name_snapshot': 'Sugar',
  'unit_price_snapshot_minor_units': 5000,
  'quantity_text': '1',
  'billing_quantity_milliunits': 1000,
  'line_discount_minor_units': 0,
  'line_total_minor_units': 5000,
  'notes': null,
};

Map<String, Object?> _movement({
  String id = 'stock:item-1:deduct',
  String kind = 'SALE_DEDUCTION',
  String storeId = _storeId,
  int quantity = 1000,
  int sequence = 1,
}) => {
  'id': id,
  'sale_id': _saleId,
  'sale_item_id': _itemId,
  'kind': kind,
  'store_id': storeId,
  'product_id': _productId,
  'quantity_milliunits': quantity,
  'occurred_at': '2026-12-02T00:00:00Z',
  'created_at': '2026-12-02T00:00:00Z',
  'created_by': _actorId,
  'cloud_seq': sequence,
  'status': 'APPLIED',
};

SyncPullResult _page(Map<String, List<Map<String, Object?>>> changes) =>
    SyncPullResult(changes: changes);

class _SequenceBackend implements SyncBackend {
  final List<Map<String, Object?>> movements;
  Map<String, String>? seenCursor;

  _SequenceBackend(this.movements);

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome(acked: entries.map((entry) => entry.id).toSet());

  @override
  Future<SyncPullResult> pull({
    Map<String, String>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    if (tables?.single != 'stock_movements') return SyncPullResult.empty();
    seenCursor = cursor;
    final after = int.tryParse(cursor?['seq'] ?? '0') ?? 0;
    final rows = movements
        .where((row) => (row['cloud_seq'] as int) > after)
        .take(limit)
        .toList();
    if (rows.isEmpty) return SyncPullResult.empty();
    return SyncPullResult(
      changes: {'stock_movements': rows},
      nextCursor: {'seq': '${rows.last['cloud_seq']}'},
      hasMore: false,
    );
  }
}

void main() {
  late Database db;

  Future<void> seedParents() async {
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
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': _actorId,
      'opening_cash_minor_units': 0,
      'status': 'CLOSED',
      'opened_at': now,
    });
    await db.insert('sales', {
      'id': _saleId,
      'receipt_number': 'REC-1',
      'cashier_id': _actorId,
      'device_id': 'device-1',
      'shift_id': 'shift-1',
      'payment_method': 'CASH',
      'subtotal_minor_units': 5000,
      'discount_minor_units': 0,
      'total_minor_units': 5000,
      'amount_paid_minor_units': 5000,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });
    await db.insert('stores', {
      ..._store(),
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      ..._product(),
      'created_at': now,
      'updated_at': now,
    });
  }

  Future<void> seedLineAndStock({int onHand = 5000, int sequence = 0}) async {
    await seedParents();
    await db.insert('sale_items', _saleItem());
    await db.insert('store_inventory', {
      ..._stock(onHand: onHand, sequence: sequence),
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
  }

  Future<Map<String, Object?>> stock() async => (await db.query(
    'store_inventory',
    where: 'id = ?',
    whereArgs: [_stockId],
  )).single;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'pull preserves explicit store eligibility and original sale store',
    () async {
      await seedParents();
      await db.delete('stores', where: 'id = ?', whereArgs: [_storeId]);
      final report = await SyncPullApplier(db).apply(
        _page({
          'stores': [_store()],
          'sale_items': [_saleItem()],
        }),
      );

      expect(report.stores, 1);
      expect(report.saleItems, 1);
      expect((await db.query('stores')).single['pos_direct_deduction'], 1);
      expect((await db.query('sale_items')).single['stock_store_id'], _storeId);
    },
  );

  test(
    'cloud deduction applies once and duplicate delivery is a no-op',
    () async {
      await seedLineAndStock();
      final applier = SyncPullApplier(db);
      final page = _page({
        'stock_movements': [_movement()],
      });

      final first = await applier.apply(page);
      final second = await applier.apply(page);

      expect(first.stockMovements, 1);
      expect(second.stockMovements, 0);
      expect((await stock())['on_hand_milliunits'], 4000);
      expect((await stock())['movement_sync_seq'], 1);
      expect(await db.query('stock_movements'), hasLength(1));
    },
  );

  test(
    'a movement covered by a newer snapshot records identity without delta',
    () async {
      await seedLineAndStock(onHand: 4000, sequence: 5);

      final report = await SyncPullApplier(db).apply(
        _page({
          'stock_movements': [_movement(sequence: 5)],
        }),
      );

      expect(report.stockMovements, 1);
      expect((await stock())['on_hand_milliunits'], 4000);
      expect((await stock())['movement_sync_seq'], 5);
    },
  );

  test(
    'older and equal stock snapshots cannot overwrite movement balances',
    () async {
      await seedLineAndStock(onHand: 4000, sequence: 2);

      await SyncPullApplier(db).apply(
        _page({
          'store_inventory': [
            _stock(
              onHand: 5000,
              sequence: 1,
              updatedAt: '2027-01-01T00:00:00Z',
            ),
            _stock(
              onHand: 9000,
              sequence: 2,
              updatedAt: '2027-01-02T00:00:00Z',
            ),
          ],
        }),
      );

      expect((await stock())['on_hand_milliunits'], 4000);
      expect((await stock())['movement_sync_seq'], 2);
    },
  );

  test('unsynchronized local movement is not overwritten by a cloud snapshot', () async {
    await seedLineAndStock(onHand: 4000);
    await db.insert('stock_movements', {
      ..._movement(sequence: 1)..remove('status'),
      'cloud_seq': null,
      'occurred_at': DateTime.now().toIso8601String(),
      'created_at': DateTime.now().toIso8601String(),
    });
    final applier = SyncPullApplier(db);

    await applier.apply(
      _page({
        'store_inventory': [
          _stock(onHand: 4500, sequence: 2, updatedAt: '2027-01-01T00:00:00Z'),
        ],
      }),
    );
    expect((await stock())['on_hand_milliunits'], 4000);
    expect((await stock())['movement_sync_seq'], 0);

    // The cloud feed confirms the same deterministic local identity. Its delta
    // is already in the local balance, so only the sequence is attached.
    await applier.apply(
      _page({
        'stock_movements': [_movement(sequence: 2)],
      }),
    );
    expect((await stock())['on_hand_milliunits'], 4000);
    expect((await stock())['movement_sync_seq'], 2);

    await applier.apply(
      _page({
        'store_inventory': [
          _stock(onHand: 3500, sequence: 3, updatedAt: '2027-01-02T00:00:00Z'),
        ],
      }),
    );
    expect((await stock())['on_hand_milliunits'], 3500);
    expect((await stock())['movement_sync_seq'], 3);
  });

  test('void restoration uses the original deduction store', () async {
    await seedLineAndStock(onHand: 4000, sequence: 1);
    await db.insert(
      'stock_movements',
      _movement(sequence: 1)..remove('status'),
    );
    await db.insert('stores', {
      ..._store(),
      'id': 'store-other',
      'name': 'Other store',
      'pos_direct_deduction': 1,
      'created_at': DateTime.now().toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    });
    await db.update(
      'sale_items',
      {'stock_store_id': 'store-other'},
      where: 'id = ?',
      whereArgs: [_itemId],
    );

    await SyncPullApplier(db).apply(
      _page({
        'stock_movements': [
          _movement(
            id: 'stock:item-1:restore',
            kind: 'VOID_RESTORATION',
            sequence: 2,
          ),
        ],
      }),
    );

    expect((await stock())['on_hand_milliunits'], 5000);
    expect((await stock())['movement_sync_seq'], 2);
  });

  test(
    'a projected negative balance aborts the page without advancing stock',
    () async {
      await seedLineAndStock(onHand: 500);

      await expectLater(
        SyncPullApplier(db).apply(
          _page({
            'stock_movements': [_movement(quantity: 1000)],
          }),
        ),
        throwsStateError,
      );

      expect((await stock())['on_hand_milliunits'], 500);
      expect((await stock())['movement_sync_seq'], 0);
      expect(await db.query('stock_movements'), isEmpty);
    },
  );

  test('movement pull resumes from a persisted sequence cursor', () async {
    await seedLineAndStock();
    final backend = _SequenceBackend([_movement(sequence: 2)]);
    await db.insert('settings', {
      'key': CloudSyncPuller.cursorKeyFor('stock_movements'),
      'value': jsonEncode({'seq': '1'}),
    }, conflictAlgorithm: ConflictAlgorithm.replace);

    final report = await CloudSyncPuller(backend: backend, db: db).pullNow();

    expect(backend.seenCursor, {'seq': '1'});
    expect(report.stockMovements, 1);
    final cursor = await db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [CloudSyncPuller.cursorKeyFor('stock_movements')],
    );
    expect(jsonDecode(cursor.single['value'] as String), {'seq': '2'});
  });
}
