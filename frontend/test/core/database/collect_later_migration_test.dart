import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('collect_later_test_');
    dbPath = p.join(tempDir.path, 'test.db');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows occasionally holds the SQLite handle briefly.
    }
  });

  test('v45 fixture upgrades to v46 with append-only pickup ledger', () async {
    var db = await LocalDatabase.openAt(dbPath);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {'id': 'd-1', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 's-1',
      'cashier_id': 'u-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('sales', {
      'id': 'sale-1',
      'receipt_number': 'R-1',
      'cashier_id': 'u-1',
      'device_id': 'd-1',
      'shift_id': 's-1',
      'payment_method': 'CASH',
      'subtotal_minor_units': 100,
      'discount_minor_units': 0,
      'total_minor_units': 100,
      'amount_paid_minor_units': 100,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });
    await db.insert('products', {
      'id': 'p-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 100,
      'bought_price_minor_units': 0,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('sale_items', {
      'id': 'item-1',
      'sale_id': 'sale-1',
      'product_id': 'p-1',
      'product_name_snapshot': 'Flour',
      'unit_price_snapshot_minor_units': 100,
      'quantity_text': '1',
      'billing_quantity_milliunits': 1000,
      'line_total_minor_units': 100,
    });

    // Simulate the v45 on-disk shape: no pickup ledger, version marker 45.
    await db.execute('DROP TABLE IF EXISTS sale_pickups');
    await db.execute('PRAGMA user_version = 45');
    await db.close();

    db = await LocalDatabase.openAt(dbPath);
    expect(
      (await db.rawQuery('PRAGMA user_version')).first.values.first,
      LocalDatabase.schemaVersion,
    );
    expect((await db.query('sales')).single['id'], 'sale-1');
    final pickupCols = await db.rawQuery('PRAGMA table_info(sale_pickups)');
    expect(
      pickupCols.map((c) => c['name']).toSet(),
      containsAll(<String>[
        'id',
        'sale_id',
        'sale_item_id',
        'kind',
        'quantity_milliunits',
        'refund_minor_units',
        'refund_method',
        'shift_id',
        'created_by',
        'created_at',
        'note',
      ]),
    );
    final saleCols = await db.rawQuery('PRAGMA table_info(sales)');
    expect(saleCols.map((c) => c['name']), contains('collect_later'));
    final picklistCols = await db.rawQuery('PRAGMA table_info(picklist_items)');
    expect(picklistCols.map((c) => c['name']), contains('sale_item_id'));

    await db.insert('sale_pickups', {
      'id': 'pk-1',
      'sale_id': 'sale-1',
      'sale_item_id': 'item-1',
      'kind': 'PICKUP',
      'quantity_milliunits': 1000,
      'created_by': 'u-1',
      'created_at': now,
    });
    await expectLater(
      db.update(
        'sale_pickups',
        {'quantity_milliunits': 500},
        where: 'id = ?',
        whereArgs: ['pk-1'],
      ),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      db.delete(
        'sale_pickups',
        where: 'id = ?',
        whereArgs: ['pk-1'],
      ),
      throwsA(isA<DatabaseException>()),
    );
    await db.close();
  });
}
