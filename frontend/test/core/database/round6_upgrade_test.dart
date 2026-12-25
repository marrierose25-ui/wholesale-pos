import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'schema_snapshot.dart';

void main() {
  test('v52 upgrades without losing products, fakturs or purchases', () async {
    sqfliteFfiInit();
    final dir = await Directory.systemTemp.createTemp('round6_upgrade_');
    final path = p.join(dir.path, 'old.db');
    final golden = jsonDecode(
      File('${SchemaSnapshot.snapshotDir}/fresh_v52.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final old = await databaseFactoryFfi.openDatabase(path);
    await old.execute('BEGIN');
    for (final table in (golden['tables'] as Map).values) {
      await old.execute(table['sql'] as String);
      for (final index in table['indexes'] as List) {
        await old.execute(index['sql'] as String);
      }
    }
    const now = '2026-12-20T09:00:00.000';
    await old.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await old.insert('stores', {
      'id': 'store',
      'name': 'Main',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('products', {
      'id': 'p',
      'name': 'Sugar',
      'code': 'SG',
      'unit': 'kuntal',
      'selling_price_minor_units': 100,
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('pos_customers', {
      'id': 'c',
      'name': 'Customer',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('bulk_customers', {
      'id': 'bc',
      'customer_id': 'c',
      'added_by': 'owner',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('bulk_orders', {
      'id': 'f',
      'order_no': 1,
      'customer_id': 'c',
      'store_id': 'store',
      'status': 'OPEN',
      'created_by': 'owner',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('direct_purchases', {
      'id': 'dp',
      'store_id': 'store',
      'payment_method': 'CASH',
      'status': 'POSTED',
      'purchased_by': 'owner',
      'purchased_at': now,
      'created_at': now,
    });
    for (final sql in (golden['triggers'] as Map).values) {
      await old.execute(sql as String);
    }
    await old.execute('PRAGMA user_version = 52');
    await old.execute('COMMIT');
    await old.close();
    final db = await LocalDatabase.openAt(path);
    expect(await db.getVersion(), LocalDatabase.schemaVersion);
    expect(
      (await db.query('products')).single['selling_price_minor_units'],
      100,
    );
    expect(
      (await db.query('bulk_orders')).single['front_balance_minor_units'],
      0,
    );
    expect((await db.query('direct_purchases')).single['status'], 'POSTED');
    expect(
      await db.query('pos_customers', where: 'id = ?', whereArgs: ['giveaway']),
      hasLength(1),
    );
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    await db.close();
    await dir.delete(recursive: true);
  });
}
