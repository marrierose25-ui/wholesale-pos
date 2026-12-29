import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show databaseFactoryFfi, sqfliteFfiInit;

/// A device in the shop that still has the first schema opens this app.
void main() {
  test('an update keeps every row and asks for the changed ones again', () async {
    sqfliteFfiInit();
    final temp = await Directory.systemTemp.createTemp('pos_upgrade_test');
    addTearDown(() => temp.delete(recursive: true));
    final path = '${temp.path}/till.db';
    final schema =
        jsonDecode(
              File('test/core/database/schema_v1.json').readAsStringSync(),
            )
            as Map<String, dynamic>;
    final old = await databaseFactoryFfi.openDatabase(path);
    for (final kind in ['table ', 'index ', 'trigger ']) {
      for (final e in schema.entries) {
        if (e.key.startsWith(kind)) await old.execute(e.value as String);
      }
    }
    const day = '2026-12-20T08:00:00.000';
    await old.insert('salesman_items', {
      'id': 'item',
      'name': 'Sosi',
      'base_name': 'Sosi',
      'batch_no': 1,
      'came_at': day,
      'unit': 'carton',
      'selling_price_minor_units': 100000,
      'quantity_milliunits': 400000,
      'created_by': 'owner',
      'created_at': day,
      'updated_at': day,
    });
    await old.insert('salesman_customers', {
      'id': 'omer',
      'name': 'Omer',
      'created_by': 'owner',
      'created_at': day,
      'updated_at': day,
    });
    await old.insert('salesman_sales', {
      'id': 'sale',
      'sale_no': 1,
      'item_id': 'item',
      'customer_id': 'omer',
      'quantity_milliunits': 50000,
      'unit_price_minor_units': 100000,
      'total_minor_units': 5000000,
      'created_by': 'owner',
      'created_at': day,
      'updated_at': day,
    });
    await old.insert('salesman_payments', {
      'id': 'paid',
      'sale_id': 'sale',
      'method': 'CASH',
      'amount_minor_units': 2000000,
      'created_by': 'owner',
      'created_at': day,
    });
    await old.insert('bulk_customers', {
      'id': 'bc',
      'customer_id': 'c',
      'added_by': 'owner',
      'created_at': day,
      'updated_at': day,
    });
    for (final key in ['salesman_payments', 'bulk_customers', 'sales']) {
      await old.insert('settings', {
        'key': CloudSyncPuller.cursorKeyFor(key),
        'value': 'x',
        'updated_at': day,
      });
    }
    await old.execute('PRAGMA user_version = 1');
    await old.close();

    for (var open = 0; open < 2; open++) {
      final db = await LocalDatabase.openAt(path);
      expect(await db.getVersion(), LocalDatabase.schemaVersion);
      final paid = (await db.query('salesman_payments')).single;
      expect(paid['amount_minor_units'], 2000000);
      expect(paid['status'], isNull);
      expect(paid['shift_id'], isNull);
      expect((await db.query('bulk_customers')).single['discount_on'], 0);
      expect((await db.query('salesman_sales')).single['id'], 'sale');
      expect(
        [
          for (final r in await db.query(
            'settings',
            where: "key LIKE 'sync_cursor.%'",
          ))
            r['key'],
        ],
        [CloudSyncPuller.cursorKeyFor('sales')],
      );
      // The same columns as a new database has.
      final fresh = await LocalDatabase.openInMemory();
      for (final t in ['salesman_payments', 'bulk_customers']) {
        Future<List<Object?>> columns(Database d) async => [
          for (final c in await d.rawQuery('PRAGMA table_info($t)'))
            (c['name'], c['type'], c['notnull'], c['dflt_value']),
        ];
        expect(await columns(db), await columns(fresh), reason: t);
      }
      await fresh.close();
      await db.close();
    }
    expect(
      File('$path${LocalDatabase.backupSuffix}').existsSync(),
      isTrue,
      reason: 'the copy from before the update',
    );
  });
}
