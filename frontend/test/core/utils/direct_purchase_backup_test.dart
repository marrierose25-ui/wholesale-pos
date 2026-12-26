import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

/// Direct Purchase backup coverage: a posted purchase — header, line
/// snapshots, payment method, store link and its PURCHASE_RECEIPT stock
/// operation — must survive a JSON export and a restore onto a fresh
/// database without losing any business field or breaking foreign keys.
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  late Directory tempDir;

  const ownerId = 'owner-1';
  const purchaseId = 'dp-backup-1';

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('dp_backup_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows occasionally holds a handle a moment longer.
    }
  });

  Future<void> seedOwner(Database db) async {
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  /// Seeds the catalogue side of a purchase: two stores, two products and
  /// an existing stock row so the receipt is additive, not a creation.
  Future<void> seedCatalogue(Database db) async {
    final now = DateTime.now().toIso8601String();
    for (final s in [('store-a', 'Main'), ('store-b', 'Branch')]) {
      await db.insert('stores', {
        'id': s.$1,
        'name': s.$2,
        'pos_direct_deduction': 1,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
      });
    }
    for (final p in [('prod-1', 'Flour', 'F-1'), ('prod-2', 'Sugar', 'S-1')]) {
      await db.insert('products', {
        'id': p.$1,
        'name': p.$2,
        'code': p.$3,
        'category': null,
        'unit': 'Kg',
        'selling_price_minor_units': 100,
        'bought_price_minor_units': 60,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
    }
    await db.insert('store_inventory', {
      'id': 'si-1',
      'store_id': 'store-a',
      'product_id': 'prod-1',
      'on_hand_milliunits': 5000,
      'cloud_on_hand_milliunits': 5000,
      'reorder_milliunits': 0,
      'movement_sync_seq': 0,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
  }

  Future<String> exportWithPurchase() async {
    final source = await LocalDatabase.openInMemory();
    try {
      await seedOwner(source);
      await seedCatalogue(source);
      final repo = SqfliteDirectPurchaseRepository(source);
      await repo.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'bank',
        notes: 'Paid to wholesaler',
        purchaseId: purchaseId,
        userId: ownerId,
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 10000,
            unitCostMinorUnits: 500,
          ),
          DirectPurchaseLineInput(
            productId: 'prod-2',
            quantityMilliunits: 2000,
            unitCostMinorUnits: 300,
          ),
        ],
      );
      return await DataExporter.exportToJson(
        source,
        requestingUserId: ownerId,
      );
    } finally {
      await source.close();
    }
  }

  test(
    'export carries the purchase aggregate and restore preserves every field',
    () async {
      final exportPath = await exportWithPurchase();

      // The backup itself must contain the purchase, its lines and the
      // stock-operation header its movements reference.
      final exported =
          jsonDecode(await File(exportPath).readAsString()) as Map;
      expect(exported['version'], LocalDatabase.schemaVersion);
      expect(exported['direct_purchases'], hasLength(1));
      expect(exported['direct_purchase_lines'], hasLength(2));
      expect(
        (exported['stock_operations'] as List)
            .map((row) => (row as Map)['id']),
        contains('dp-$purchaseId'),
      );

      // Restore onto a fresh database — the real device-migration case.
      final target = await LocalDatabase.openInMemory();
      try {
        await seedOwner(target);
        await DataImporter.importFromJson(
          target,
          exportPath,
          requestingUserId: ownerId,
        );

        final purchases = await target.query('direct_purchases');
        expect(purchases, hasLength(1));
        final purchase = purchases.single;
        expect(purchase['id'], purchaseId);
        expect(purchase['store_id'], 'store-a');
        expect(purchase['payment_method'], 'BANK');
        expect(purchase['status'], 'POSTED');
        expect(purchase['purchased_by'], ownerId);
        expect(purchase['notes'], 'Paid to wholesaler');
        expect(purchase['purchased_at'], isNotNull);

        final lines = await target.query(
          'direct_purchase_lines',
          orderBy: 'line_no',
        );
        expect(lines, hasLength(2));
        expect(lines[0]['purchase_id'], purchaseId);
        expect(lines[0]['product_id'], 'prod-1');
        expect(lines[0]['product_name'], 'Flour');
        expect(lines[0]['unit'], 'Kg');
        expect(lines[0]['quantity_milliunits'], 10000);
        expect(lines[0]['unit_cost_minor_units'], 500);
        expect(lines[1]['product_id'], 'prod-2');
        expect(lines[1]['product_name'], 'Sugar');
        expect(lines[1]['unit'], 'Kg');
        expect(lines[1]['quantity_milliunits'], 2000);
        expect(lines[1]['unit_cost_minor_units'], 300);

        // The stock effect restored too: header, movements and the raised
        // balance (5000 seeded + 10000 purchased).
        final ops = await target.query(
          'stock_operations',
          where: 'id = ?',
          whereArgs: ['dp-$purchaseId'],
        );
        expect(ops.single['kind'], 'PURCHASE_RECEIPT');
        expect(ops.single['status'], 'POSTED');
        final movements = await target.query(
          'stock_movements',
          where: 'operation_id = ?',
          whereArgs: ['dp-$purchaseId'],
        );
        expect(movements, hasLength(2));
        final stock = (await target.query(
          'store_inventory',
          where: 'store_id = ? AND product_id = ?',
          whereArgs: ['store-a', 'prod-1'],
        ))
            .single;
        expect(stock['on_hand_milliunits'], 15000);

        // Snapshots survive a later catalogue rename on the restored copy.
        await target.update(
          'products',
          {'name': 'Bread Flour', 'unit': 'Bag'},
          where: 'id = ?',
          whereArgs: ['prod-1'],
        );
        final renamed = await target.query(
          'direct_purchase_lines',
          where: 'product_id = ?',
          whereArgs: ['prod-1'],
        );
        expect(renamed.single['product_name'], 'Flour');
        expect(renamed.single['unit'], 'Kg');
      } finally {
        await target.close();
      }
    },
  );

  test('a backup missing the purchase tables is rejected', () async {
    final exportPath = await exportWithPurchase();
    final data =
        jsonDecode(await File(exportPath).readAsString()) as Map<String, dynamic>;
    data.remove('direct_purchases');
    final tampered = p.join(tempDir.path, 'tampered.json');
    await File(tampered).writeAsString(jsonEncode(data));

    final target = await LocalDatabase.openInMemory();
    try {
      await seedOwner(target);
      await expectLater(
        DataImporter.importFromJson(
          target,
          tampered,
          requestingUserId: ownerId,
        ),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('direct_purchases'),
          ),
        ),
      );
    } finally {
      await target.close();
    }
  });

  test('a backup from another version is rejected', () async {
    final exportPath = await exportWithPurchase();
    final data =
        jsonDecode(await File(exportPath).readAsString()) as Map<String, dynamic>;
    data['version'] = LocalDatabase.schemaVersion + 1;
    final tampered = p.join(tempDir.path, 'other-version.json');
    await File(tampered).writeAsString(jsonEncode(data));

    final target = await LocalDatabase.openInMemory();
    try {
      await seedOwner(target);
      await expectLater(
        DataImporter.importFromJson(
          target,
          tampered,
          requestingUserId: ownerId,
        ),
        throwsA(isA<Exception>()),
      );
    } finally {
      await target.close();
    }
  });
}
