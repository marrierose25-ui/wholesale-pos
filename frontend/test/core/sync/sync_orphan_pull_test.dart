import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// SYNC-03: a child row whose parent has not landed must stop the page at
/// that row — the cursor saves the last APPLIED row, never the page cursor —
/// so the row is retried instead of skipped past forever. An orphan that
/// blocks its table for 20 consecutive pulls is skipped once, logged, so a
/// genuinely broken row cannot stall sync.

const _storeId = 'store-1';
const _productId = 'product-1';
const _stockId = 'stock-1';

Map<String, Object?> _store() => {
  'id': _storeId,
  'name': 'Main store',
  'pos_direct_deduction': 1,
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

Map<String, Object?> _stock({int onHand = 5000}) => {
  'id': _stockId,
  'store_id': _storeId,
  'product_id': _productId,
  'on_hand_milliunits': onHand,
  'cloud_on_hand_milliunits': onHand,
  'reorder_milliunits': 100,
  'movement_sync_seq': 0,
  'created_at': '2026-12-01T00:00:00Z',
  'updated_at': '2026-12-01T00:00:00Z',
  'deleted_at': null,
};

Map<String, Object?> _sale({
  String id = 'sale-x',
  String receipt = 'REC-X',
}) => {
  'id': id,
  'receipt_number': receipt,
  'cashier_id': 'cashier-1',
  'device_id': 'device-1',
  'shift_id': 'shift-1',
  'customer_name': null,
  'payment_method': 'CASH',
  'subtotal_minor_units': 5000,
  'discount_minor_units': 0,
  'total_minor_units': 5000,
  'amount_paid_minor_units': 5000,
  'change_minor_units': 0,
  'status': 'COMPLETED',
  'void_reason': null,
  'voided_at': null,
  'voided_by': null,
  'voided_shift_id': null,
  'created_at': '2026-12-01T00:00:00Z',
  'received_at': '2026-12-01T00:00:01Z',
};

Map<String, Object?> _saleItem({
  required String id,
  required String saleId,
  required String receivedAt,
}) => {
  'id': id,
  'sale_id': saleId,
  'product_id': _productId,
  'stock_store_id': _storeId,
  'product_name_snapshot': 'Sugar',
  'unit_price_snapshot_minor_units': 5000,
  'quantity_text': '1',
  'billing_quantity_milliunits': 1000,
  'unit_factor_milliunits': null,
  'line_discount_minor_units': 0,
  'line_total_minor_units': 5000,
  'notes': null,
  'created_at': '2026-12-01T00:00:00Z',
  'received_at': receivedAt,
};

Map<String, Object?> _movement({
  required String saleItemId,
  required int seq,
}) => {
  'id': 'stock:$saleItemId:deduct',
  'sale_id': 'sale-x',
  'sale_item_id': saleItemId,
  'kind': 'SALE_DEDUCTION',
  'store_id': _storeId,
  'product_id': _productId,
  'quantity_milliunits': 1000,
  'occurred_at': '2026-12-02T00:00:00Z',
  'created_at': '2026-12-02T00:00:00Z',
  'created_by': 'cashier-1',
  'cloud_seq': seq,
  'status': 'APPLIED',
};

/// Serves fixed rows per table with real keyset semantics: `{received_at, id}`
/// for ordinary tables, `{seq}` for stock_movements. Rows at or before the
/// cursor are not re-sent, exactly like the edge function.
class _KeysetBackend implements SyncBackend {
  final Map<String, List<Map<String, Object?>>> rows = {};
  int pullCalls = 0;

  void serve(String table, List<Map<String, Object?>> tableRows) {
    rows[table] = tableRows;
  }

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome(acked: entries.map((e) => e.id).toSet());

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    pullCalls++;
    final table = tables!.single;
    final all = rows[table] ?? const <Map<String, Object?>>[];
    bool afterCursor(Map<String, Object?> row) {
      if (cursor == null) return true;
      if (table == 'stock_movements') {
        final seq = cursor['seq'];
        return seq == null || (row['cloud_seq'] as int) > int.parse('$seq');
      }
      final cAt = '${cursor['received_at']}';
      final cId = '${cursor['id']}';
      final rAt = '${row['received_at']}';
      final rId = '${row['id']}';
      return rAt.compareTo(cAt) > 0 ||
          (rAt == cAt && rId.compareTo(cId) > 0);
    }

    final pending = all.where(afterCursor).take(limit).toList();
    if (pending.isEmpty) return const SyncPullResult.empty();
    final last = pending.last;
    final Map<String, dynamic> nextCursor = table == 'stock_movements'
        ? {'seq': '${last['cloud_seq']}'}
        : {
            'received_at': '${last['received_at']}',
            'id': '${last['id']}',
          };
    return SyncPullResult(
      changes: {table: pending},
      nextCursor: nextCursor,
      hasMore: all.where(afterCursor).length > pending.length,
    );
  }
}

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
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
      'cashier_id': 'cashier-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      ..._store(),
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      ..._product(),
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      ..._stock(),
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'sale_items arriving before their sale stop at the cursor and land '
    'with their stock movements once the sale arrives',
    () async {
      final backend = _KeysetBackend()
        ..serve('sale_items', [
          _saleItem(
            id: 'item-a',
            saleId: 'sale-x',
            receivedAt: '2026-12-01T00:00:02Z',
          ),
          _saleItem(
            id: 'item-b',
            saleId: 'sale-x',
            receivedAt: '2026-12-01T00:00:03Z',
          ),
        ])
        ..serve('stock_movements', [_movement(saleItemId: 'item-a', seq: 1)]);
      final puller = CloudSyncPuller(backend: backend, db: db);

      // Run 1: the sale is not published yet, so both lines are orphans and
      // the movement's sale line is missing too. Nothing may pass the cursor.
      await puller.pullNow();
      expect(await db.query('sale_items'), isEmpty);
      expect(await db.query('stock_movements'), isEmpty);
      expect((await db.query('store_inventory')).single['on_hand_milliunits'],
          5000);

      // Run 2: the sale arrives; the retried pages apply lines then the
      // movement that depends on them.
      backend.serve('sales', [_sale()]);
      await puller.pullNow();

      expect(await db.query('sale_items'), hasLength(2));
      expect(await db.query('stock_movements'), hasLength(1));
      expect((await db.query('store_inventory')).single['on_hand_milliunits'],
          4000);
    },
  );

  test(
    'an orphan that never resolves is skipped after 20 pulls and a later '
    'normal row still lands',
    () async {
      // A local sale the good line can attach to; the orphan's sale never
      // exists anywhere.
      final now = DateTime.now().toIso8601String();
      await db.insert('sales', {
        'id': 'sale-local',
        'receipt_number': 'REC-L',
        'cashier_id': 'cashier-1',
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
      final backend = _KeysetBackend()
        ..serve('sale_items', [
          _saleItem(
            id: 'item-orphan',
            saleId: 'sale-ghost',
            receivedAt: '2026-12-01T00:00:01Z',
          ),
          _saleItem(
            id: 'item-good',
            saleId: 'sale-local',
            receivedAt: '2026-12-01T00:00:02Z',
          ),
        ]);
      final puller = CloudSyncPuller(backend: backend, db: db);

      // 19 blocked pulls: the orphan holds the cursor, the good line waits.
      for (var run = 0; run < 19; run++) {
        await puller.pullNow();
      }
      expect(await db.query('sale_items'), isEmpty);

      // The 20th consecutive block skips the orphan once; the good line is
      // still behind it until the next pull re-reads past the blocker.
      await puller.pullNow();
      expect(await db.query('sale_items'), isEmpty);

      await puller.pullNow();
      final items = await db.query('sale_items');
      expect(items, hasLength(1));
      expect(items.single['id'], 'item-good');

      // The strike counter reset once the table advanced normally.
      final strikes = await db.query(
        'settings',
        where: 'key = ?',
        whereArgs: ['${CloudSyncPuller.orphanStrikesKeyPrefix}sale_items'],
      );
      expect(strikes, isEmpty);
    },
  );

  test('an app that does not know a table ignores it and sync goes on',
    () async {
      final backend = _KeysetBackend()
        ..serve('unknown_future_table', [
          {'id': 'u-1', 'received_at': '2026-12-01T00:00:01Z'},
        ])
        ..serve('stores', [_store()..['received_at'] = '2026-12-01T00:00:02Z']);
      final puller = CloudSyncPuller(backend: backend, db: db);
      await puller.pullNow();
      expect((await db.query('stores')).single['id'], _storeId);
    },
  );
}
