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
  test('version three keeps every row and gains the requests', () async {
    sqfliteFfiInit();
    final temp = await Directory.systemTemp.createTemp('pos_v3_upgrade');
    addTearDown(() => temp.delete(recursive: true));
    final path = '${temp.path}/till.db';
    final schema = jsonDecode(
      File('test/core/database/schema_v3.json').readAsStringSync(),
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
    await old.execute('PRAGMA user_version = 3');
    await old.close();
    final db = await LocalDatabase.openAt(path);
    expect(await db.query('picklists'), hasLength(1));
    expect(await db.query('action_requests'), isEmpty);
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    await db.close();
  });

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
  test('a late update keeps queued gives and repairs stale thousandths', () async {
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
    Future<void> saleLine(String id, int billing, int? factor) =>
        old.insert('sale_items', {
          'id': id, 'sale_id': 'sale-1', 'product_id': 'p-$id',
          'product_name_snapshot': 'Item', 'unit_price_snapshot_minor_units': 100,
          'quantity_text': '1', 'billing_quantity_milliunits': billing,
          'unit_factor_milliunits': factor, 'line_total_minor_units': 100,
        });
    Future<void> queueItem(String id, String itemId, String payload) =>
        old.insert('sync_outbox', {
          'id': id, 'entity_type': 'picklist_item', 'entity_id': itemId,
          'operation': 'UPSERT', 'payload': payload, 'created_at': day,
        });
    // 4 of 10 whole bags given offline, the list's own row already sent.
    await old.insert('picklists', {
      'id': 'sent-list', 'customer_name': 'Shop', 'created_by': 'owner',
      'created_at': day, 'updated_at': day,
    });
    await old.insert('picklist_items', {
      'id': 'auto:li-bags-sent', 'picklist_id': 'sent-list',
      'product_name': 'Bags', 'requested_qty': 10, 'taken_qty': 4,
      'unit': 'bag', 'updated_at': day,
    });
    await saleLine('li-bags-sent', 10000, 1000);
    await queueItem('out-bags-sent', 'auto:li-bags-sent',
        '{"picklist_item":{"id":"auto:li-bags-sent","requested_qty":10,"taken_qty":4}}');
    // The same, with the list's own row still waiting to be sent.
    await old.insert('picklists', {
      'id': 'unsent-list', 'customer_name': 'Shop', 'created_by': 'owner',
      'created_at': day, 'updated_at': day,
    });
    await old.insert('picklist_items', {
      'id': 'auto:li-bags-unsent', 'picklist_id': 'unsent-list',
      'product_name': 'Bags', 'requested_qty': 10, 'taken_qty': 4,
      'unit': 'bag', 'updated_at': day,
    });
    await saleLine('li-bags-unsent', 10000, 1000);
    await old.insert('sync_outbox', {
      'id': 'out-unsent-list', 'entity_type': 'picklist',
      'entity_id': 'unsent-list', 'operation': 'UPSERT',
      'payload': '{"picklist":{"id":"unsent-list"}}', 'created_at': day,
    });
    await queueItem('out-bags-unsent', 'auto:li-bags-unsent',
        '{"picklist_item":{"id":"auto:li-bags-unsent","requested_qty":10,"taken_qty":4}}');
    // 1.5 kg pulled as 1500 at scale 1: the old app stored only the number.
    await old.insert('picklists', {
      'id': 'kg-list', 'customer_name': 'Customer', 'created_by': 'owner',
      'created_at': day, 'updated_at': day,
    });
    await old.insert('picklist_items', {
      'id': 'kg-line', 'picklist_id': 'kg-list', 'product_name': 'Rice',
      'requested_qty': 1500, 'taken_qty': 0, 'unit': 'kg', 'updated_at': day,
      'sale_item_id': 'li-kg',
    });
    await saleLine('li-kg', 1500, 1000);
    await old.insert('settings', {
      'key': CloudSyncPuller.cursorKeyFor('picklist_items'), 'value': '2026-12-20',
    });
    // 12 whole kg stays at scale 1.
    await old.insert('picklist_items', {
      'id': 'auto:li-12', 'picklist_id': 'kg-list', 'product_name': 'Rice',
      'requested_qty': 12, 'taken_qty': 0, 'unit': 'kg', 'updated_at': day,
    });
    await saleLine('li-12', 12000, 1000);
    // A collect-later line with pickup_milliunits 1500 is repaired by it.
    await old.insert('picklist_items', {
      'id': 'pick-line', 'picklist_id': 'kg-list', 'product_name': 'Rice',
      'requested_qty': 1500, 'taken_qty': 0, 'unit': 'kg', 'updated_at': day,
      'pickup_milliunits': 1500,
    });
    await old.execute('PRAGMA user_version = 2');
    await old.close();

    final db = await LocalDatabase.openAt(path);
    expect(
      await db.query('settings', where: 'key = ?',
          whereArgs: [CloudSyncPuller.cursorKeyFor('picklist_items')]),
      isEmpty,
    );
    // Every queued Give is kept, sent or not.
    expect(
      [for (final r in await db.query('sync_outbox')) r['id']],
      ['out-bags-sent', 'out-unsent-list', 'out-bags-unsent'],
    );
    Future<Map<String, Object?>> item(String id) async =>
        (await db.query('picklist_items', where: 'id = ?', whereArgs: [id])).single;
    for (final id in ['auto:li-bags-sent', 'auto:li-bags-unsent']) {
      expect((await item(id))['qty_scale'], 1, reason: id);
    }
    expect((await item('kg-line'))['qty_scale'], 1000);
    expect((await item('auto:li-12'))['qty_scale'], 1);
    expect((await item('pick-line'))['qty_scale'], 1000);

    // A Give of 0.5 kg before the first sync is queued as 500 of 1500 @ 1000.
    // A Give checks the person's right, so the giver has to be on the device.
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'permissions': '[]',
      'created_at': DateTime(2026).toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.ignore);
    final lists = SqflitePicklistRepository(db);
    await lists.updateItemQuantities('kg-list', [
      (await lists.getItems('kg-list')).firstWhere((i) => i.id == 'kg-line')
          .copyWith(takenQty: 500),
    ], userId: 'owner');
    final queued = jsonDecode((await db.query('sync_outbox',
        where: "entity_id = 'kg-line'")).single['payload'] as String)
        as Map<String, dynamic>;
    final payload = queued['picklist_item'] as Map<String, dynamic>;
    expect((payload['requested_qty'], payload['taken_qty'], payload['qty_scale']),
        (1500, 500, 1000));

    // The pull must not reset a queued Give back to 0.
    await SyncPullApplier(db).apply(SyncPullResult(changes: {
      'picklist_items': [
        for (final id in ['auto:li-bags-sent', 'auto:li-bags-unsent'])
          {
            'id': id, 'picklist_id': id.contains('unsent') ? 'unsent-list' : 'sent-list',
            'product_name': 'Bags', 'requested_qty': 10, 'taken_qty': 0,
            'qty_scale': 1, 'unit': 'bag',
            'updated_at': '2026-12-20T08:00:01+00:00',
          },
      ],
    }));
    expect((await item('auto:li-bags-sent'))['taken_qty'], 4);
    expect((await item('auto:li-bags-unsent'))['taken_qty'], 4);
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
      for (final t in [
        'salesman_payments',
        'salesman_sales',
        'bulk_customers',
        'sale_pickups',
        'picklist_items',
      ]) {
        Future<Set<Object?>> columns(Database d) async => {
          for (final c in await d.rawQuery('PRAGMA table_info($t)'))
            (c['name'], c['type'], c['notnull'], c['dflt_value']),
        };
        expect(await columns(db), await columns(fresh), reason: t);
        // The indexes and triggers of a rebuilt table are easy to lose.
        Future<Set<Object?>> parts(Database d) async => {
          for (final r in await d.rawQuery(
            "SELECT name FROM sqlite_master WHERE tbl_name = ? "
            "AND type IN ('index', 'trigger') AND sql IS NOT NULL",
            [t],
          ))
            r['name'],
        };
        expect(await parts(db), await parts(fresh), reason: t);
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
