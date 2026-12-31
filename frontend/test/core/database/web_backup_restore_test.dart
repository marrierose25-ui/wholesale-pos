import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart' show kSyncTableOrder;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

// A backup saved in a browser holds the rows of the server. Bringing it back
// must lose nothing, also when a table is longer than one page of the sync.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const at = '2026-12-01T08:00:00+00:00';
  const count = 2500;
  late Directory dir;
  late Database db;

  Map<String, Object?> row(String id, Map<String, Object?> more) => {
    'id': id,
    'created_at': at,
    'updated_at': at,
    'received_at': at,
    'deleted_at': null,
    ...more,
  };

  Map<String, Object?> user(String id, String name, String role) => row(id, {
    'username': name,
    'role': role,
    'active': true,
    'permissions': <String>[],
    'is_demo': false,
  });

  String n(int i) => '$i'.padLeft(5, '0');

  Map<String, Object?> file() => {
    'kind': 'cloud',
    'format': 1,
    'exported_at': at,
    'tables': {
      for (final table in kSyncTableOrder) table: <Object?>[],
      'users': [
        user('u-cashier', '0911000002', 'CASHIER'),
        user('u-owner', '0911000001', 'OWNER'),
      ],
      'products': [
        for (var i = 0; i < count; i++)
          row('p-${n(i)}', {
            'name': 'Item ${n(i)}',
            'code': 'SKU-${n(i)}',
            'category': 'Others',
            'unit': 'pcs',
            'selling_price_minor_units': 5000,
            'is_active': 1,
          }),
      ],
      'salesman_items': [
        row('i1', {
          'base_name': 'Soap',
          'batch_no': 1,
          'name': 'Soap',
          'unit': 'pcs',
          'selling_price_minor_units': 100000,
          'quantity_milliunits': 1000,
          'came_at': at,
          'created_by': 'u-owner',
        }),
      ],
      'salesman_item_costs': [
        row('i1', {'bought_price_minor_units': 90000, 'updated_by': 'u-owner'}),
      ],
    },
    'audit_logs': [
      {
        'id': 'log-1',
        'user_id': 'u-owner',
        'action': 'PRODUCT_CREATED',
        'details': 'Item',
        'created_at': at,
      },
    ],
  };

  Future<void> restore(Map<String, Object?> data) async {
    final path = '${dir.path}/web.json';
    File(path).writeAsStringSync(jsonEncode(data));
    await DataImporter.importFromJson(db, path, requestingUserId: 'someone');
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('web_restore');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    db = await LocalDatabase.openAt('${dir.path}/shop.db');
    // The one who restores has another id than the owner in the file.
    await db.insert('users', {
      'id': 'someone',
      'username': '0911999999',
      'password_hash': 'their-hash',
      'salt': 'their-salt',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': at,
    });
  });
  tearDown(() async {
    await db.close();
    dir.deleteSync(recursive: true);
  });

  test('every row comes back, the bought prices and the audit log too', () async {
    await restore(file());
    Future<int> rows(String table) async =>
        (await db.rawQuery('SELECT COUNT(*) AS n FROM $table')).single['n']
            as int;
    expect(await rows('products'), count);
    expect(await rows('users'), 2);
    final cost = await db.query('salesman_item_costs');
    expect(cost.single['bought_price_minor_units'], 90000);
    expect(
      [for (final r in await db.query('audit_logs')) r['action']],
      containsAll(['PRODUCT_CREATED', 'BACKUP_RESTORED']),
    );
    final owner = await db.query('users', where: "role = 'OWNER'");
    expect(owner.single['id'], 'u-owner');
    expect(owner.single['password_hash'], 'their-hash');
    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });

  test('a file that can not be read completely changes nothing', () async {
    final data = file();
    // A payment of a sale that is not in the file.
    (data['tables'] as Map)['sale_payments'] = [
      row('pay-1', {
        'sale_id': 'gone',
        'method': 'CASH',
        'amount_minor_units': 100,
      }),
    ];
    await expectLater(
      restore(data),
      throwsA(
        predicate((e) => '$e'.contains('can not be read completely')),
      ),
    );
    expect((await db.query('users')).single['id'], 'someone');
    await expectLater(restore({...file(), 'format': 2}), throwsException);
  });
}
