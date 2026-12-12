import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Direct Purchase pull coverage: a purchase posted on another device must
/// land with its line snapshots intact, exactly once, and its stock effect
/// must arrive through the stock_movements feed — never re-applied by the
/// purchase rows themselves.
const _storeA = 'dp-store-a';
const _productId = 'dp-prod';
const _actorId = 'owner-1';
const _purchaseId = 'dp-cloud-1';
const _operationId = 'dp-$_purchaseId';

Map<String, Object?> _op() => {
      'id': _operationId,
      'kind': 'PURCHASE_RECEIPT',
      'status': 'POSTED',
      'store_id': _storeA,
      'to_store_id': null,
      'notes': 'direct purchase $_purchaseId',
      'created_by': _actorId,
      'created_at': '2026-12-02T00:00:00Z',
      'posted_at': '2026-12-02T00:00:01Z',
      'received_at': '2026-12-02T00:00:02Z',
    };

Map<String, Object?> _purchase({String method = 'BANK'}) => {
      'id': _purchaseId,
      'store_id': _storeA,
      'payment_method': method,
      'notes': 'restock',
      'status': 'POSTED',
      'purchased_by': _actorId,
      'purchased_at': '2026-12-02T00:00:00Z',
      'created_at': '2026-12-02T00:00:00Z',
      'received_at': '2026-12-02T00:00:02Z',
    };

Map<String, Object?> _line({
  String id = 'line-1',
  int lineNo = 1,
  String productId = _productId,
  String name = 'Flour',
  String unit = 'Kg',
  int qty = 10000,
  int cost = 500,
}) =>
    {
      'id': id,
      'purchase_id': _purchaseId,
      'line_no': lineNo,
      'product_id': productId,
      'product_name': name,
      'unit': unit,
      'quantity_milliunits': qty,
      'unit_cost_minor_units': cost,
      'received_at': '2026-12-02T00:00:02Z',
    };

Map<String, Object?> _movement({int seq = 1, int qty = 10000}) => {
      'id': '$_operationId:mv:0',
      'sale_id': null,
      'sale_item_id': null,
      'operation_id': _operationId,
      'kind': 'PURCHASE_RECEIPT',
      'store_id': _storeA,
      'product_id': _productId,
      'quantity_milliunits': qty,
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
    await db.insert('stores', {
      'id': _storeA,
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
    await db.insert('products', {
      'id': _productId,
      'name': 'Flour',
      'code': 'FLR',
      'category': null,
      'unit': 'Kg',
      'selling_price_minor_units': 100,
      'bought_price_minor_units': 60,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si-a',
      'store_id': _storeA,
      'product_id': _productId,
      'on_hand_milliunits': 5000,
      'cloud_on_hand_milliunits': 5000,
      'reorder_milliunits': 0,
      'movement_sync_seq': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await seed();
  });

  tearDown(() async => db.close());

  test('purchase + lines + operation land; replay is a no-op; movement '
      'feed applies the stock effect once', () async {
    final applier = SyncPullApplier(db);

    // Real pull order: the operation header page lands before the purchase
    // document page, and movements arrive last through their own feed.
    await applier.apply(_page({'stock_operations': [_op()]}));
    final first = await applier.apply(
      _page({
        'direct_purchases': [_purchase()],
        'direct_purchase_lines': [_line()],
      }),
    );
    expect(first.directPurchases, greaterThan(0));

    final purchase = (await db.query('direct_purchases')).single;
    expect(purchase['id'], _purchaseId);
    expect(purchase['store_id'], _storeA);
    expect(purchase['payment_method'], 'BANK');
    expect(purchase['status'], 'POSTED');
    expect(purchase['purchased_by'], _actorId);
    expect(purchase['notes'], 'restock');

    final line = (await db.query('direct_purchase_lines')).single;
    expect(line['purchase_id'], _purchaseId);
    expect(line['product_id'], _productId);
    // Snapshots are cloud-persisted, not re-derived from the catalogue.
    expect(line['product_name'], 'Flour');
    expect(line['unit'], 'Kg');
    expect(line['quantity_milliunits'], 10000);
    expect(line['unit_cost_minor_units'], 500);

    // Replay of the same page changes nothing.
    await applier.apply(
      _page({
        'direct_purchases': [_purchase()],
        'direct_purchase_lines': [_line()],
      }),
    );
    expect(await db.query('direct_purchases'), hasLength(1));
    expect(await db.query('direct_purchase_lines'), hasLength(1));

    // The stock effect arrives once via the movement feed.
    await applier.apply(_page({'stock_movements': [_movement()]}));
    await applier.apply(_page({'stock_movements': [_movement()]}));
    final stock = (await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['si-a'],
    ))
        .single;
    expect(stock['cloud_on_hand_milliunits'], 15000);
    expect(await db.query('stock_movements'), hasLength(1));
  });

  test('pull walk orders purchases before stock_movements', () {
    expect(
      CloudSyncPuller.tableOrder.indexOf('direct_purchases'),
      lessThan(CloudSyncPuller.tableOrder.indexOf('stock_movements')),
    );
    expect(
      CloudSyncPuller.tableOrder.indexOf('direct_purchase_lines'),
      lessThan(CloudSyncPuller.tableOrder.indexOf('stock_movements')),
    );
    expect(
      CloudSyncPuller.tableOrder.indexOf('stores'),
      lessThan(CloudSyncPuller.tableOrder.indexOf('direct_purchases')),
    );
  });

  test('invalid cloud rows are rejected, not partially applied', () async {
    final applier = SyncPullApplier(db);
    await expectLater(
      applier.apply(
        _page({
          'direct_purchases': [_purchase(method: 'VISA')],
          'direct_purchase_lines': [_line()],
        }),
      ),
      throwsA(isA<StateError>()),
    );
    expect(await db.query('direct_purchases'), isEmpty);
    expect(await db.query('direct_purchase_lines'), isEmpty);
  });

  test('a billed-unit factor on a pulled line lands and hydrates', () async {
    final applier = SyncPullApplier(db);
    final line = _line(unit: 'Carton')..['unit_factor_milliunits'] = 6000;
    await applier.apply(_page({'stock_operations': [_op()]}));
    await applier.apply(
      _page({
        'direct_purchases': [_purchase()],
        'direct_purchase_lines': [line],
      }),
    );

    final stored = (await db.query('direct_purchase_lines')).single;
    expect(stored['unit'], 'Carton');
    expect(stored['unit_factor_milliunits'], 6000);

    // The hydrated entity exposes the snapshot for cost/history readers.
    final repo = SqfliteDirectPurchaseRepository(db);
    final purchase = await repo.getPurchase(_purchaseId);
    expect(purchase!.lines.single.unitFactorMilliunits, 6000);
    expect(purchase.lines.single.unit, 'Carton');
  });
}
