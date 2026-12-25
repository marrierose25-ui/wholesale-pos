import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'schema_snapshot.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String documentsPath;
  _FakePathProvider(this.documentsPath);

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

/// Round 5: a real v51 database (built from the frozen `fresh_v51` golden)
/// upgrades to exactly the shape of a new install and keeps its rows.
void main() {
  late Directory dir;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('r5_upgrade_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {
      // Windows can hold the SQLite handle for a moment.
    }
  });

  test('v51 upgrades to the fresh v52 shape and keeps bulk orders', () async {
    final golden = jsonDecode(
      File('${SchemaSnapshot.snapshotDir}/fresh_v51.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final path = p.join(dir.path, 'old.db');
    final old = await databaseFactoryFfi.openDatabase(path);
    // One transaction: a disk sync per statement took over 30 s on a slow
    // Windows runner.
    await old.execute('BEGIN');
    const now = '2026-12-20T09:00:00.000';
    for (final table in (golden['tables'] as Map).values) {
      await old.execute(table['sql'] as String);
      for (final index in table['indexes'] as List) {
        await old.execute(index['sql'] as String);
      }
    }
    await old.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await old.insert('stores', {
      'id': 'store-1',
      'name': 'Main',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('products', {
      'id': 'p-1',
      'name': 'Sugar',
      'code': 'SG',
      'unit': 'kuntal',
      'selling_price_minor_units': 100,
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'c-1',
      'added_by': 'owner-1',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('bulk_orders', {
      'id': 'bo-1',
      'order_no': 1,
      'customer_id': 'c-1',
      'store_id': 'store-1',
      'status': 'OPEN',
      'created_by': 'owner-1',
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('bulk_order_lines', {
      'id': 'l-1',
      'order_id': 'bo-1',
      'line_no': 1,
      'product_id': 'p-1',
      'product_name_snapshot': 'Sugar',
      'unit_factor_milliunits': 1000,
      'quantity_milliunits': 10000,
      'list_price_minor_units': 100,
      'unit_price_minor_units': 100,
      'workers_price_minor_units': 5,
      'cancelled_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await old.insert('bulk_order_takes', {
      'id': 't-1',
      'order_id': 'bo-1',
      'line_id': 'l-1',
      'kind': 'TAKE',
      'quantity_milliunits': 4000,
      'stock_operation_id': 'op-1',
      'created_by': 'owner-1',
      'created_at': now,
    });
    await old.insert('bulk_order_payments', {
      'id': 'pay-1',
      'order_id': 'bo-1',
      'kind': 'PAYMENT',
      'method': 'CASH',
      'amount_minor_units': 600,
      'items_part_minor_units': 600,
      'workers_part_minor_units': 0,
      'created_by': 'owner-1',
      'created_at': now,
    });
    for (final sql in (golden['triggers'] as Map).values) {
      await old.execute(sql as String);
    }
    await old.execute('PRAGMA user_version = 51');
    await old.execute('COMMIT');
    await old.close();

    final db = await LocalDatabase.openAt(path);
    final fresh = await LocalDatabase.openAt(p.join(dir.path, 'new.db'));
    addTearDown(fresh.close);
    addTearDown(db.close);

    // ALTER TABLE adds a column at the end, so a column added inside the
    // fresh DDL may sit elsewhere; the set of columns must be the same.
    Map<String, Object?> shape(Map<String, dynamic> snapshot) => {
      for (final e in (snapshot['tables'] as Map).entries)
        e.key as String: {
          for (final c in e.value['columns'] as List) '$c',
          for (final i in e.value['indexes'] as List) '$i',
          for (final f in e.value['foreign_keys'] as List) '$f',
        },
      'triggers': snapshot['triggers'],
    };
    final upgraded = await SchemaSnapshot.capture(db);
    expect(upgraded['user_version'], LocalDatabase.schemaVersion);
    expect(shape(upgraded), shape(await SchemaSnapshot.capture(fresh)));
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);

    final take = (await db.query('bulk_order_takes')).single;
    expect(take['kind'], 'TAKE');
    expect(take['quantity_milliunits'], 4000);
    expect(take['stock_operation_id'], 'op-1');
    final payment = (await db.query('bulk_order_payments')).single;
    expect(payment['amount_minor_units'], 600);
    expect(payment['group_id'], isNull);
    expect((await db.query('bulk_customers')).single['customer_id'], 'c-1');
    final customers = await db.query('pos_customers', orderBy: 'customer_no');
    expect(customers.map((c) => (c['name'], c['customer_no'])), [
      ('Berari', 1),
      ('Almaz', 2),
      ('Home/Giveaway', 3),
    ]);
  });
}
