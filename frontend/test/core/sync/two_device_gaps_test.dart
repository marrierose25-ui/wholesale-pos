import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// What two real devices over a real server got wrong until Dec 2026 (see
/// integration/two_devices_local_test.dart). Rows look as the server sends
/// them: customer_id is the shop.
void main() {
  const shop = '00000000-0000-0000-0000-000000000001';
  const at = '2026-12-20T09:00:00.000000+00:00';
  late Database db;

  Future<SyncApplyReport> pull(Map<String, List<Map<String, dynamic>>> rows) =>
      SyncPullApplier(db).apply(SyncPullResult(changes: rows));

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': at,
    });
    await db.insert('stores', {
      'id': 'main',
      'name': 'Main',
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('products', {
      'id': 'rice',
      'name': 'Rice',
      'code': 'RC',
      'unit': 'kuntal',
      'selling_price_minor_units': 50000,
      'is_active': 1,
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('store_inventory', {
      'id': 'si',
      'store_id': 'main',
      'product_id': 'rice',
      'on_hand_milliunits': 80000,
      'cloud_on_hand_milliunits': 100000,
      'created_at': at,
      'updated_at': at,
    });
    await pull({
      'pos_customers': [
        {
          'id': 'aymen',
          'customer_id': shop,
          'name': 'Aymen',
          'created_at': at,
          'updated_at': at,
        },
      ],
    });
  });

  Map<String, dynamic> edited(String id) => {
    'id': id,
    'customer_id': shop,
    'operation_id': 'rev',
    'kind': 'ADJUSTMENT_OUT',
    'store_id': 'main',
    'product_id': 'rice',
    'quantity_milliunits': 20000,
    'occurred_at': at,
    'created_at': at,
    'created_by': 'owner-1',
    'cloud_seq': 7,
    'status': 'APPLIED',
  };

  test('a purchase edit made here is not taken off the stock twice', () async {
    await db.insert('stock_operations', {
      'id': 'rev',
      'kind': 'ADJUSTMENT',
      'store_id': 'main',
      'status': 'POSTED',
      'created_by': 'owner-1',
      'created_at': at,
      'posted_at': at,
    });
    await db.insert('stock_movements', {
      'id': 'rev:mv:0',
      'operation_id': 'rev',
      'kind': 'ADJUSTMENT_OUT',
      'store_id': 'main',
      'product_id': 'rice',
      'quantity_milliunits': 20000,
      'occurred_at': at,
      'created_at': at,
      'created_by': 'owner-1',
      'status': 'PENDING',
    });
    // The server numbers the movement `rev:1`.
    await pull({
      'stock_movements': [edited('rev:1')],
    });
    final row = (await db.query('stock_movements')).single;
    expect(row['id'], 'rev:1');
    expect(row['status'], 'APPLIED');
    final stock = (await db.query('store_inventory')).single;
    expect(stock['on_hand_milliunits'], 80000);
  });

  test('a new phone number for signing in arrives', () async {
    Future<void> phone(String name) => pull({
      'users': [
        {
          'id': 'abel',
          'customer_id': shop,
          'username': name,
          'role': 'CASHIER',
          'active': true,
          'created_at': at,
        },
      ],
    });
    Future<Object?> now() async => (await db.query(
      'users',
      where: "id = 'abel'",
    )).single['username'];
    await phone('0911111111');
    await phone('0922222222');
    expect(await now(), '0922222222');
    // One that belongs to another account here does not break the page.
    await phone('owner');
    expect(await now(), '0922222222');
  });

  test('a repayment, a faktur customer and the workers pay arrive', () async {
    await pull({
      'credit_repayments': [
        {
          'id': 'r1',
          'customer_id': shop,
          'pos_customer_id': 'aymen',
          'cash_minor_units': 5000,
          'bank_minor_units': 0,
          'created_by': 'owner-1',
          'created_at': at,
        },
      ],
      'bulk_customers': [
        {
          'id': 'bc',
          'customer_id': shop,
          'pos_customer_id': 'aymen',
          'added_by': 'owner-1',
          'created_at': at,
          'updated_at': at,
        },
      ],
      'cash_movements': [
        {
          'id': 'm1',
          'customer_id': shop,
          'shift_id': 'cloud',
          'type': 'WITHDRAWAL',
          'amount_minor_units': 300,
          'purpose': 'WORKERS_PAY',
          'created_at': at,
          'user_id': 'owner-1',
        },
      ],
    });
    for (final table in ['credit_repayments', 'bulk_customers']) {
      expect((await db.query(table)).single['customer_id'], 'aymen');
    }
    expect((await db.query('cash_movements')).single['purpose'], 'WORKERS_PAY');
  });

  test('one void on two devices keeps the time of the server', () async {
    Future<Object?> pulled(String time) async {
      await pull({
        'credit_repayments': [
          {
            'id': 'refund:s1',
            'customer_id': shop,
            'pos_customer_id': 'aymen',
            'cash_minor_units': -5000,
            'bank_minor_units': 0,
            'created_by': 'owner-1',
            'created_at': time,
          },
        ],
      });
      return (await db.query('credit_repayments')).single['created_at'];
    }

    final first = await pulled('2027-01-01T08:00:00Z');
    expect(await pulled('2027-01-01T08:00:05Z'), isNot(first));
  });

  test('the shop has one drawer: its cash moves to it', () async {
    await db.insert('shifts', {
      'id': 'mine',
      'cashier_id': 'owner-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': at,
    });
    await db.insert('cash_movements', {
      'id': 'm1',
      'shift_id': 'mine',
      'type': 'DEPOSIT',
      'amount_minor_units': 700,
      'user_id': 'owner-1',
      'created_at': at,
    });
    await db.insert('bulk_orders', {
      'id': 'f1',
      'customer_id': 'aymen',
      'store_id': 'main',
      'created_by': 'owner-1',
      'created_at': at,
      'updated_at': at,
    });
    await db.insert('bulk_order_payments', {
      'id': 'p1',
      'order_id': 'f1',
      'kind': 'PAYMENT',
      'method': 'CASH',
      'amount_minor_units': 700,
      'items_part_minor_units': 700,
      'workers_part_minor_units': 0,
      'created_by': 'owner-1',
      'created_at': at,
    });
    await pull({
      'shifts': [
        {
          'id': 'cloud',
          'customer_id': shop,
          'cashier_id': 'owner-1',
          'opening_cash_minor_units': 0,
          'status': 'OPEN',
          'opened_at': at,
        },
      ],
    });
    expect((await db.query('shifts')).single['id'], 'cloud');
    expect((await db.query('cash_movements')).single['shift_id'], 'cloud');
    // Faktur payments are never rewritten.
    await expectLater(
      db.update('bulk_order_payments', {'amount_minor_units': 1}),
      throwsA(isA<DatabaseException>()),
    );
  });
}
