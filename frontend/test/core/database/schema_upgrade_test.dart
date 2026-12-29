import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show databaseFactoryFfi, sqfliteFfiInit;

/// A device in the shop that still has the first schema opens this app.
void main() {
  test('version two keeps existing Warehouse quantities at scale one', () async {
    sqfliteFfiInit();
    final temp = await Directory.systemTemp.createTemp('pos_v2_upgrade');
    addTearDown(() => temp.delete(recursive: true));
    final path = '${temp.path}/till.db';
    final schema = jsonDecode(
      File('test/core/database/schema_v2.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final old = await databaseFactoryFfi.openDatabase(path);
    for (final kind in ['table ', 'index ', 'trigger ']) {
      for (final entry in schema.entries) {
        if (entry.key.startsWith(kind)) await old.execute(entry.value as String);
      }
    }
    await old.insert('picklists', {
      'id': 'list', 'customer_name': 'Customer', 'created_by': 'owner',
      'created_at': '2026-12-20T08:00:00', 'updated_at': '2026-12-20T08:00:00',
    });
    await old.insert('picklist_items', {
      'id': 'line', 'picklist_id': 'list', 'product_name': 'Rice',
      'requested_qty': 12, 'taken_qty': 3, 'unit': 'kg',
      'updated_at': '2026-12-20T08:00:00',
    });
    await old.execute('PRAGMA user_version = 2');
    await old.close();
    final db = await LocalDatabase.openAt(path);
    final line = (await db.query('picklist_items')).single;
    expect((line['requested_qty'], line['taken_qty'], line['qty_scale']), (12, 3, 1));
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    await db.close();
  });
  test('a late update fetches list lines again and repairs a stale 1500', () async {
    sqfliteFfiInit();
    final temp = await Directory.systemTemp.createTemp('pos_v2_scale');
    addTearDown(() => temp.delete(recursive: true));
    final path = '${temp.path}/till.db';
    final schema = jsonDecode(
      File('test/core/database/schema_v2.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final old = await databaseFactoryFfi.openDatabase(path);
    for (final kind in ['table ', 'index ', 'trigger ']) {
      for (final entry in schema.entries) {
        if (entry.key.startsWith(kind)) await old.execute(entry.value as String);
      }
    }
    const day = '2026-12-20T08:00:00.000';
    // A list pulled from the server: 1.5 kg stored by the old app as 1500.
    await old.insert('picklists', {
      'id': 'server-list', 'customer_name': 'Customer', 'created_by': 'owner',
      'created_at': day, 'updated_at': day,
    });
    await old.insert('picklist_items', {
      'id': 'server-line', 'picklist_id': 'server-list', 'product_name': 'Rice',
      'requested_qty': 1500, 'taken_qty': 0, 'unit': 'kg', 'updated_at': day,
    });
    await old.insert('settings', {
      'key': CloudSyncPuller.cursorKeyFor('picklist_items'), 'value': '2026-12-20',
    });
    await old.insert('sync_outbox', {
      'id': 'out-server', 'entity_type': 'picklist_item',
      'entity_id': 'server-line', 'operation': 'UPSERT',
      'payload': '{"picklist_item":{"id":"server-line","requested_qty":1500}}',
      'created_at': day,
    });
    // A list made on this device: its queued change is kept.
    await old.insert('picklists', {
      'id': 'local-list', 'customer_name': 'Shop', 'created_by': 'owner',
      'created_at': day, 'updated_at': day,
    });
    await old.insert('picklist_items', {
      'id': 'local-line', 'picklist_id': 'local-list', 'product_name': 'Sugar',
      'requested_qty': 12, 'taken_qty': 0, 'unit': 'kg', 'updated_at': day,
    });
    await old.insert('sync_outbox', {
      'id': 'out-local-list', 'entity_type': 'picklist',
      'entity_id': 'local-list', 'operation': 'UPSERT',
      'payload': '{"picklist":{"id":"local-list"}}', 'created_at': day,
    });
    await old.insert('sync_outbox', {
      'id': 'out-local-line', 'entity_type': 'picklist_item',
      'entity_id': 'local-line', 'operation': 'UPSERT',
      'payload': '{"picklist_item":{"id":"local-line","requested_qty":12}}',
      'created_at': day,
    });
    await old.execute('PRAGMA user_version = 2');
    await old.close();

    final db = await LocalDatabase.openAt(path);
    expect(
      await db.query('settings', where: 'key = ?',
          whereArgs: [CloudSyncPuller.cursorKeyFor('picklist_items')]),
      isEmpty,
    );
    expect(
      [for (final r in await db.query('sync_outbox')) r['id']],
      ['out-local-list', 'out-local-line'],
    );
    // The fetch puts the pulled line right again.
    await SyncPullApplier(db).apply(SyncPullResult(changes: {
      'picklist_items': [
        {
          'id': 'server-line',
          'picklist_id': 'server-list',
          'product_name': 'Rice',
          'requested_qty': 1500,
          'taken_qty': 0,
          'qty_scale': 1000,
          'unit': 'kg',
          'updated_at': '2026-12-20T08:00:01+00:00',
        },
      ],
    }));
    final line = (await db.query('picklist_items',
        where: "id = 'server-line'")).single;
    expect((line['requested_qty'], line['taken_qty'], line['qty_scale']),
        (1500, 0, 1000));
    await db.close();
  });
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
    for (final key in [
      'salesman_payments',
      'bulk_customers',
      'sale_payments',
      'sales',
    ]) {
      await old.insert('settings', {
        'key': CloudSyncPuller.cursorKeyFor(key),
        'value': 'x',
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
