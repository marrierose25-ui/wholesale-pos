import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('bulk_orders_test_');
    dbPath = p.join(tempDir.path, 'test.db');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows occasionally holds the SQLite handle briefly.
    }
  });

  test('v47 fixture upgrades to v48 with the bulk-order ledger', () async {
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

    // Simulate the v47 on-disk shape: no bulk-order tables, version 47.
    for (final table in const [
      'bulk_order_payments',
      'bulk_order_takes',
      'bulk_order_lines',
      'bulk_orders',
    ]) {
      await db.execute('DROP TABLE IF EXISTS $table');
    }
    await db.execute('PRAGMA user_version = 47');
    await db.close();

    db = await LocalDatabase.openAt(dbPath);
    expect(
      (await db.rawQuery('PRAGMA user_version')).first.values.first,
      LocalDatabase.schemaVersion,
    );
    // Pre-existing rows survive the upgrade.
    // Round 5 B1: the upgrade adds the Berari row next to them.
    expect(
      (await db.query('pos_customers', where: "id NOT IN ('walk-in', 'giveaway')")).single['id'],
      'c-1',
    );

    Future<Set<String>> cols(String table) async =>
        (await db.rawQuery('PRAGMA table_info($table)'))
            .map((c) => c['name'] as String)
            .toSet();

    expect(
      await cols('bulk_orders'),
      containsAll(<String>[
        'id',
        'order_no',
        'customer_id',
        'store_id',
        'status',
        'note',
        'created_by',
        'created_at',
        'updated_at',
        'checked_at',
        'checked_by',
        'released_at',
        'released_by',
        'cancelled_at',
        'cancelled_by',
      ]),
    );
    expect(
      await cols('bulk_order_lines'),
      containsAll(<String>[
        'id',
        'order_id',
        'line_no',
        'product_id',
        'product_name_snapshot',
        'unit_label',
        'unit_factor_milliunits',
        'quantity_milliunits',
        'list_price_minor_units',
        'unit_price_minor_units',
        'workers_price_minor_units',
        'unit_cost_mm',
        'cancelled_milliunits',
        'created_at',
        'updated_at',
        'deleted_at',
      ]),
    );
    expect(
      await cols('bulk_order_takes'),
      containsAll(<String>[
        'id',
        'order_id',
        'line_id',
        'kind',
        'quantity_milliunits',
        'stock_operation_id',
        'created_by',
        'created_at',
      ]),
    );
    expect(
      await cols('bulk_order_payments'),
      containsAll(<String>[
        'id',
        'order_id',
        'kind',
        'method',
        'amount_minor_units',
        'items_part_minor_units',
        'workers_part_minor_units',
        'shift_id',
        'created_by',
        'created_at',
      ]),
    );

    // Takes and payments are append-only.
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
    await db.insert('bulk_orders', {
      'id': 'bo-1',
      'customer_id': 'c-1',
      'store_id': 'store-1',
      'status': 'OPEN',
      'created_by': 'u-1',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('bulk_order_lines', {
      'id': 'line-1',
      'order_id': 'bo-1',
      'line_no': 1,
      'product_id': 'p-1',
      'product_name_snapshot': 'Flour',
      'unit_factor_milliunits': 1000,
      'quantity_milliunits': 1000,
      'list_price_minor_units': 100,
      'unit_price_minor_units': 100,
      'workers_price_minor_units': 0,
      'cancelled_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('bulk_order_takes', {
      'id': 'take-1',
      'order_id': 'bo-1',
      'line_id': 'line-1',
      'kind': 'TAKE',
      'quantity_milliunits': 100,
      'stock_operation_id': 'op-1',
      'created_by': 'u-1',
      'created_at': now,
    });
    await expectLater(
      db.update(
        'bulk_order_takes',
        {'quantity_milliunits': 50},
        where: 'id = ?',
        whereArgs: ['take-1'],
      ),
      throwsA(isA<DatabaseException>()),
    );
    await db.close();
  });

  test('fresh install creates the same v48 ledger', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    expect(
      (await db.rawQuery('PRAGMA user_version')).first.values.first,
      LocalDatabase.schemaVersion,
    );
    for (final table in const [
      'bulk_orders',
      'bulk_order_lines',
      'bulk_order_takes',
      'bulk_order_payments',
    ]) {
      final rows = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table],
      );
      expect(rows, hasLength(1), reason: table);
    }
  });
}
