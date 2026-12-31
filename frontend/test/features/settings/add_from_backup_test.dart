import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/features/settings/add_from_backup.dart';
import 'package:wholesale_pos_app/features/settings/settings_screen.dart';

void main() {
  late Database db;
  late NativeBackend backend;
  const at = '2026-12-01T08:00:00.000';

  Map<String, Object?> item(String id, String name, String code) => {
    'id': id,
    'name': name,
    'code': code,
    'category': 'Others',
    'unit': 'pcs',
    'selling_price_minor_units': 5000,
    'bought_price_minor_units': 4000,
    'is_active': 1,
    'created_at': at,
    'updated_at': at,
  };
  Map<String, Object?> stock(String product, int onHand) => {
    'store_id': 's-file',
    'product_id': product,
    'on_hand_milliunits': onHand,
    'reorder_milliunits': 1000,
  };
  final file = <String, Object?>{
    'version': LocalDatabase.schemaVersion,
    'stores': [
      {
        'id': 's-file',
        'name': 'Main Store',
        'pos_direct_deduction': 1,
        'auto_picklist': 0,
      },
    ],
    'products': [
      item('p-soap', 'Soap', 'SKU-00001'),
      item('p-rice', 'RICE ', 'SKU-00002'),
      item('p-oil', 'Oil', 'SKU-00003'),
      {...item('p-old', 'Old thing', 'SKU-00004'), 'is_active': 0},
    ],
    'store_inventory': [stock('p-soap', 7000), stock('p-rice', 9000)],
    'pos_customers': [
      {'id': 'walk-in', 'name': 'Berari'},
      {'id': 'giveaway', 'name': 'Home/Giveaway'},
      {'id': 'c-1', 'name': 'Almaz', 'phone': '0911000001'},
      {'id': 'c-2', 'name': 'Almaz', 'phone': '0911000002'},
      {'id': 'c-3', 'name': 'Bekele', 'phone': null},
      {'id': 'c-4', 'name': 'Gone', 'phone': null, 'deleted_at': at},
    ],
    'faktur_cities': [
      {'id': 'city-1', 'name': 'Adama'},
    ],
    'bulk_customers': [
      {'customer_id': 'c-1', 'city_id': 'city-1'},
      {'customer_id': 'c-3', 'city_id': 'city-1'},
    ],
  };

  Future<({int items, int customers})> add([Object? data]) => addFromBackup(
    backend,
    gzip.encode(utf8.encode(jsonEncode(data ?? file))),
    schemaVersion: LocalDatabase.schemaVersion,
    userId: 'u-owner',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': at,
    });
    backend = NativeBackend(
      db: db,
      deviceId: 'test-device',
      users: SqfliteUserRepository(db),
    );
    // What the shop has already.
    await backend.inventory!.createProductWithStockMulti(
      product: Product.fromMap(item('mine', 'Rice', 'SKU-00001')),
      storeStocks: const [],
    );
    await backend.credit.saveCustomer(
      PosCustomer(id: 'own', name: 'bekele', createdAt: DateTime.now()),
    );
    await db.delete('sync_outbox');
  });

  tearDown(() => db.close());

  test('adds what is missing, keeps the rest and queues it for the others', () async {
    expect(await add(), (items: 2, customers: 2));
    // One row for the whole import, not one for each thing.
    final log = await db.query(
      'audit_logs',
      where: "action LIKE 'IMPORT%' OR action LIKE 'PRODUCT%' OR action LIKE 'CUSTOMER%'",
    );
    printOnFailure('$log');
    expect(log.single['action'], 'IMPORT_DONE');
    expect(log.single['user_id'], 'u-owner');
    expect(log.single['details'], 'Added 2 items and 2 customers from a file.');

    final products = {
      for (final p in await backend.products.getAllActive()) p.id: p,
    };
    expect(products.keys, unorderedEquals(['mine', 'p-soap', 'p-oil']));
    // SKU-00001 belongs to the shop's own rice.
    expect(products['p-soap']!.code, 'SKU-00002');
    expect(products['p-soap']!.sellingPriceMinorUnits, 5000);
    final store = (await db.query('stores', where: "name = 'Main Store'"))
        .single;
    expect(store['pos_direct_deduction'], 1);
    final stocks = await db.query(
      'store_inventory',
      where: 'store_id = ? AND on_hand_milliunits <> 0',
      whereArgs: [store['id']],
    );
    expect(stocks.single['product_id'], 'p-soap');
    expect(stocks.single['on_hand_milliunits'], 7000);

    final names = [
      for (final c in await backend.credit.listCustomers())
        if (c.id != 'walk-in' && c.id != 'giveaway') c.id,
    ];
    expect(names, unorderedEquals(['own', 'c-1', 'c-2']));
    // The shop's own Bekele goes on the faktur list, not a second one.
    expect(
      [for (final b in await backend.bulkOrders.listBulkCustomers()) b.customer.id],
      unorderedEquals(['own', 'c-1']),
    );

    final queued = {
      for (final r in await db.query('sync_outbox')) r['entity_id'],
    };
    expect(queued, containsAll(['p-soap', 'p-oil', 'c-1', 'c-2', store['id']]));
    expect(queued, isNot(contains('mine')));
  });

  test('a backup saved in a browser gives the same', () async {
    List<Map<String, Object?>> rows(String table) =>
        (file[table] as List).cast();
    final added = await add({
      'kind': 'cloud',
      'format': 1,
      'tables': {
        ...file,
        'stores': [
          for (final r in rows('stores'))
            {...r, 'pos_direct_deduction': true, 'auto_picklist': false},
        ],
        'bulk_customers': [
          for (final r in rows('bulk_customers'))
            {'pos_customer_id': r['customer_id'], 'city_id': r['city_id']},
        ],
      },
    });
    expect(added, (items: 2, customers: 2));
    final store = (await db.query('stores', where: "name = 'Main Store'"))
        .single;
    expect(store['pos_direct_deduction'], 1);
    expect(store['auto_picklist'], 0);
    expect(
      [for (final b in await backend.bulkOrders.listBulkCustomers()) b.customer.id],
      unorderedEquals(['own', 'c-1']),
    );
  });

  test('the same file again adds nothing', () async {
    await add();
    await db.delete('sync_outbox');
    expect(await add(), (items: 0, customers: 0));
    expect(await db.query('sync_outbox'), isEmpty);
  });

  test('another file or another version changes nothing', () async {
    for (final bad in [
      'hello',
      {'version': LocalDatabase.schemaVersion},
      {'kind': 'cloud', 'format': 1, 'tables': <String, Object?>{}},
      {'kind': 'cloud', 'format': 2, 'tables': file},
      {...file, 'version': LocalDatabase.schemaVersion + 1},
    ]) {
      await expectLater(add(bad), throwsException);
    }
    expect(await db.query('sync_outbox'), isEmpty);
  });

  test('onProgress ends at the last item and the last customer', () async {
    final calls = <(String, int, int)>[];
    await addFromBackup(
      backend,
      gzip.encode(utf8.encode(jsonEncode(file))),
      schemaVersion: LocalDatabase.schemaVersion,
      userId: 'u-owner',
      onProgress: (what, done, all) => calls.add((what, done, all)),
    );
    final items = [for (final c in calls) if (c.$1 == 'Items') c];
    final customers = [for (final c in calls) if (c.$1 == 'Customers') c];
    expect(items.last, ('Items', 4, 4));
    final all = customers.first.$3;
    expect(customers.last, ('Customers', all, all));
    expect(calls.indexOf(items.last), lessThan(calls.indexOf(customers.first)));
  });

  test('a store that fails half way says how far it got and can be resumed', () async {
    final failBackend = NativeBackend(
      db: db,
      deviceId: 'test-device',
      users: SqfliteUserRepository(db),
      inventory: _FailAt121(db),
    );
    final big = <String, Object?>{
      'version': LocalDatabase.schemaVersion,
      'stores': (file['stores'] as List),
      'products': [
        for (var i = 0; i < 165; i++)
          item('bp-$i', 'Bulk $i', 'BSKU-$i'),
      ],
      'store_inventory': const <Object?>[],
      'pos_customers': [
        for (var i = 0; i < 40; i++)
          {'id': 'bc-$i', 'name': 'Buyer $i', 'phone': '0911$i'},
      ],
      'faktur_cities': const <Object?>[],
      'bulk_customers': const <Object?>[],
    };
    final bytes = gzip.encode(utf8.encode(jsonEncode(big)));
    final seen = <(String, int, int)>[];
    Object? error;
    try {
      await addFromBackup(
        failBackend,
        bytes,
        schemaVersion: LocalDatabase.schemaVersion,
        userId: 'u-owner',
        onProgress: (what, done, all) => seen.add((what, done, all)),
      );
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(seen.last, ('Items', 120, 165));

    final again = await addFromBackup(
      failBackend,
      bytes,
      schemaVersion: LocalDatabase.schemaVersion,
      userId: 'u-owner',
    );
    expect(again, (items: 45, customers: 40));
    final active = await failBackend.products.getAllActive();
    expect(active.length, 1 + 165);
    expect({for (final p in active) p.id}.length, active.length);
    final people = [
      for (final c in await failBackend.credit.listCustomers())
        if (c.id != 'walk-in' && c.id != 'giveaway') c.id,
    ];
    expect(people.length, 1 + 40);
    expect(people.toSet().length, people.length);
  });

  testWidgets('the owner presses it in Settings and is asked first', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final dir = Directory.systemTemp.createTempSync('add_from_backup');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/list.json';
    File(path).writeAsStringSync(jsonEncode(file));
    const channel = MethodChannel('plugins.flutter.io/file_selector');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => [path],
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    Future<void> until(Finder finder) async {
      for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(finder, findsWidgets);
    }

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: SettingsScreen(
            currentUser: User(
              id: 'u-owner',
              username: 'owner',
              passwordHash: 'x',
              salt: 'y',
              role: 'OWNER',
            ),
            backend: backend,
            isDarkMode: false,
            onToggleTheme: () {},
            onLogout: () {},
          ),
        ),
      );
      final tile = find.byKey(const Key('settings_add_from_file'));
      await until(tile);
      await tester.tap(tile);
      await until(find.text('Add items and customers?'));
      expect((await backend.products.getAllActive()).length, 1);
      await tester.tap(find.text('Add'));
      await until(find.text('2 items · 2 customers'));
    });
    expect(tester.takeException(), isNull);
  });
}

class _FailAt121 extends SqfliteInventoryRepository {
  _FailAt121(super.db);

  int calls = 0;

  @override
  Future<void> createProductWithStockMulti({
    required Product product,
    required List<MultiStoreStock> storeStocks,
  }) async {
    calls++;
    if (calls == 121) throw Exception('The store is full.');
    return super.createProductWithStockMulti(
      product: product,
      storeStocks: storeStocks,
    );
  }
}
