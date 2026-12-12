import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show databaseFactoryFfi, sqfliteFfiInit;
import 'package:pos_local_engine/pos_local_engine.dart';

/// DB-02 / DB-03: a backup carries suppliers and the whole purchase chain, and
/// a restore onto a device that already has a supplier does not fail on the
/// supplier foreign key.
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  late Directory tempDir;
  late String dbPath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('backup_purchasing_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
    dbPath = p.join(tempDir.path, 'till.db');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows may hold the handle for a moment.
    }
  });

  const now = '2026-01-01T08:00:00.000Z';

  Future<void> seedOwner(Database db) async {
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'LIVE_HASH',
      'salt': 'LIVE_SALT',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
  }

  Future<void> seedPurchasing(Database db) async {
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'product-1',
      'name': 'Sugar',
      'code': 'SUGAR',
      'unit': 'Kg',
      'selling_price_minor_units': 5000,
      'bought_price_minor_units': 3000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('suppliers', {
      'id': 'supplier-1',
      'name': 'Bole Wholesale',
      'phone': '+251900000001',
      'created_by': 'owner-1',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('purchase_orders', {
      'id': 'po-1',
      'supplier_id': 'supplier-1',
      'store_id': 'store-1',
      'status': 'PARTIALLY_RECEIVED',
      'created_by': 'owner-1',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('purchase_order_lines', {
      'id': 'pol-1',
      'order_id': 'po-1',
      'product_id': 'product-1',
      'line_no': 1,
      'ordered_milliunits': 10000,
      'received_milliunits': 4000,
      'unit_cost_minor_units': 3000,
    });
    await db.insert('purchase_receipts', {
      'id': 'receipt-1',
      'order_id': 'po-1',
      'store_id': 'store-1',
      'received_by': 'owner-1',
      'received_at': now,
      'created_at': now,
    });
    await db.insert('purchase_receipt_lines', {
      'id': 'prl-1',
      'receipt_id': 'receipt-1',
      'order_line_id': 'pol-1',
      'product_id': 'product-1',
      'quantity_milliunits': 4000,
      'unit_cost_minor_units': 3000,
    });
    await db.insert('direct_purchases', {
      'id': 'dp-1',
      'store_id': 'store-1',
      'payment_method': 'CASH',
      'purchased_by': 'owner-1',
      'purchased_at': now,
      'created_at': now,
    });
    await db.insert('direct_purchase_lines', {
      'id': 'dpl-1',
      'purchase_id': 'dp-1',
      'line_no': 1,
      'product_id': 'product-1',
      'product_name': 'Sugar',
      'unit': 'Kg',
      'quantity_milliunits': 2000,
      'unit_cost_minor_units': 2500,
    });
  }

  Future<int> count(Database db, String table) async {
    final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM $table');
    return rows.first['c'] as int;
  }

  test('suppliers and the purchase chain survive an export and restore', () async {
    final source = await LocalDatabase.openAt(dbPath);
    await seedOwner(source);
    await seedPurchasing(source);

    final exportPath = await DataExporter.exportToJson(
      source,
      requestingUserId: 'owner-1',
    );
    final exported =
        jsonDecode(await File(exportPath).readAsString()) as Map<String, dynamic>;
    expect(exported['suppliers'], hasLength(1));
    expect(exported['purchase_orders'], hasLength(1));
    expect(exported['purchase_order_lines'], hasLength(1));
    expect(exported['purchase_receipts'], hasLength(1));
    expect(exported['purchase_receipt_lines'], hasLength(1));
    await source.close();

    final target = await LocalDatabase.openAt(p.join(tempDir.path, 'target.db'));
    await seedOwner(target);
    await DataImporter.importFromJson(
      target,
      exportPath,
      requestingUserId: 'owner-1',
    );

    expect(await count(target, 'suppliers'), 1);
    expect(await count(target, 'purchase_orders'), 1);
    expect(await count(target, 'purchase_order_lines'), 1);
    expect(await count(target, 'purchase_receipts'), 1);
    expect(await count(target, 'purchase_receipt_lines'), 1);
    expect(await count(target, 'direct_purchases'), 1);
    expect(await count(target, 'direct_purchase_lines'), 1);

    final line = (await target.query('purchase_order_lines')).single;
    expect(line['received_milliunits'], 4000);
    expect(line['ordered_milliunits'], 10000);
    final receiptLine = (await target.query('purchase_receipt_lines')).single;
    expect(receiptLine['quantity_milliunits'], 4000);

    expect(await target.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    await target.close();
  });

  test('restoring onto a device that already has a supplier succeeds', () async {
    final source = await LocalDatabase.openAt(dbPath);
    await seedOwner(source);
    await seedPurchasing(source);
    final exportPath = await DataExporter.exportToJson(
      source,
      requestingUserId: 'owner-1',
    );
    await source.close();

    // The target already has its own supplier, order and receipt: the replace
    // must clear the children before the parents or the foreign keys fail.
    final target = await LocalDatabase.openAt(p.join(tempDir.path, 'existing.db'));
    await seedOwner(target);
    await seedPurchasing(target);
    await DataImporter.importFromJson(
      target,
      exportPath,
      requestingUserId: 'owner-1',
    );
    expect(await count(target, 'suppliers'), 1);
    expect(await count(target, 'purchase_receipt_lines'), 1);
    expect(await target.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    await target.close();
  });

  test('a pre-v32 backup restores the purchase tables empty', () async {
    final source = await LocalDatabase.openAt(dbPath);
    await seedOwner(source);
    await seedPurchasing(source);
    final exportPath = await DataExporter.exportToJson(
      source,
      requestingUserId: 'owner-1',
    );
    await source.close();

    final data =
        jsonDecode(await File(exportPath).readAsString()) as Map<String, dynamic>;
    for (final key in const [
      'suppliers',
      'purchase_orders',
      'purchase_order_lines',
      'purchase_receipts',
      'purchase_receipt_lines',
      // v31 predates these too, and the importer refuses a backup that claims
      // an older version while carrying their keys.
      'stock_operations',
      'stocktake_lines',
      'direct_purchases',
      'direct_purchase_lines',
    ]) {
      data.remove(key);
    }
    data['version'] = 31;
    final oldPath = p.join(tempDir.path, 'old.json');
    await File(oldPath).writeAsString(jsonEncode(data));

    final target = await LocalDatabase.openAt(p.join(tempDir.path, 'old.db'));
    await seedOwner(target);
    await DataImporter.importFromJson(
      target,
      oldPath,
      requestingUserId: 'owner-1',
    );
    expect(await count(target, 'suppliers'), 0);
    expect(await count(target, 'purchase_orders'), 0);
    await target.close();
  });

  test('a current-version backup missing the purchase tables is rejected', () async {
    final source = await LocalDatabase.openAt(dbPath);
    await seedOwner(source);
    final exportPath = await DataExporter.exportToJson(
      source,
      requestingUserId: 'owner-1',
    );
    await source.close();

    final data =
        jsonDecode(await File(exportPath).readAsString()) as Map<String, dynamic>;
    data.remove('suppliers');
    final brokenPath = p.join(tempDir.path, 'broken.json');
    await File(brokenPath).writeAsString(jsonEncode(data));

    final target = await LocalDatabase.openAt(p.join(tempDir.path, 'broken.db'));
    await seedOwner(target);
    await expectLater(
      DataImporter.importFromJson(
        target,
        brokenPath,
        requestingUserId: 'owner-1',
      ),
      throwsA(
        predicate(
          (error) => error.toString().contains('suppliers'),
          'mentions the missing suppliers table',
        ),
      ),
    );
    await target.close();
  });

  test('a pre-v38 backup restores with pack_units_json cleared', () async {
    final source = await LocalDatabase.openAt(dbPath);
    await seedOwner(source);
    final exportPath = await DataExporter.exportToJson(
      source,
      requestingUserId: 'owner-1',
    );
    await source.close();

    final data =
        jsonDecode(await File(exportPath).readAsString()) as Map<String, dynamic>;
    data['version'] = 37;
    data['products'] = [
      {
        'id': 'product-1',
        'name': 'Sugar',
        'code': 'SUGAR',
        'unit': 'Kg',
        'selling_price_minor_units': 5000,
        'bought_price_minor_units': 3000,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
        'pack_units_json':
            '[{"unit":"Box","factor_milliunits":12000,"price_minor_units":60000}]',
      },
    ];
    final oldPath = p.join(tempDir.path, 'v37.json');
    await File(oldPath).writeAsString(jsonEncode(data));

    final target = await LocalDatabase.openAt(p.join(tempDir.path, 'v37.db'));
    await seedOwner(target);
    await DataImporter.importFromJson(
      target,
      oldPath,
      requestingUserId: 'owner-1',
    );
    final product = (await target.query('products')).single;
    expect(product['pack_units_json'], isNull);
    await target.close();
  });
}
