import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SqfliteBulkOrderRepository repo;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repo = SqfliteBulkOrderRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c1',
      'name': 'Aymen',
      'created_at': now,
    });
    await db.insert('stores', {
      'id': 'st1',
      'name': 'Main',
      'code': 'MAIN',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('bulk_orders', {
      'id': 'o1',
      'order_no': 1,
      'customer_id': 'c1',
      'store_id': 'st1',
      'status': 'OPEN',
      'created_by': 'owner',
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  test('Round 5 C6: release needs no payment and no Paid step', () async {
    await repo.release('o1', userId: 'owner');

    final row = await db.query(
      'bulk_orders',
      where: 'id = ?',
      whereArgs: ['o1'],
    );
    expect(row.first['paid_step_at'], isNull);
    expect(row.first['released_at'], isNotNull);
    expect(row.first['released_by'], 'owner');
  });

  test('the paid step is one-way and the step order is derived', () async {
    final repoApi = repo;
    // Round 4: I2 - markPaidStep stamps checked_at itself; it no longer
    // requires a prior Check step.
    await repoApi.markPaidStep('o1', userId: 'owner');

    await db.update(
      'bulk_orders',
      {'checked_at': DateTime.now().toIso8601String(), 'checked_by': 'owner'},
      where: 'id = ?',
      whereArgs: ['o1'],
    );
    await repo.markPaidStep('o1', userId: 'owner');
    final stamp = (await db.query(
      'bulk_orders',
      where: 'id = ?',
      whereArgs: ['o1'],
    )).first['paid_step_at'];

    await repo.markPaidStep('o1', userId: 'owner');
    final again = (await db.query(
      'bulk_orders',
      where: 'id = ?',
      whereArgs: ['o1'],
    )).first['paid_step_at'];
    expect(again, stamp);
  });
}
