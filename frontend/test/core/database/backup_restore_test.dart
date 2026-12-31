import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

import '../../helpers/empty_backup.dart';

/// A restore replaces the data but never the license, activation, session and
/// device identity: those are not in the backup.
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('stage60_backup_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
    dbPath = p.join(tempDir.path, 'till.db');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows can hold a SQLite or read-only handle for a moment.
    }
  });

  Future<void> seedOwner(Database db) async {
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'LIVE_HASH',
      'salt': 'LIVE_SALT',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  Map<String, dynamic> buildBackup({
    List<Map<String, dynamic>> devices = const [
      {'id': 'restored-device', 'name': 'Restored PC', 'platform': 'Windows'},
    ],
    List<Map<String, dynamic>> products = const [],
  }) {
    final now = DateTime.now().toIso8601String();
    return backupWith({
      'users': [
        {
          'id': 'owner-1',
          'username': 'owner',
          'role': 'OWNER',
          'is_active': 1,
          'created_at': now,
        },
      ],
      'products': products,
      'devices': devices,
    });
  }

  Future<String> writeBackup(Map<String, dynamic> data) async {
    final path = p.join(tempDir.path, 'restore.json');
    await File(path).writeAsString(jsonEncode(data));
    return path;
  }

  test('export strips secrets, and restore loses them by design', () async {
    final db = await LocalDatabase.openAt(dbPath);
    try {
      await seedOwner(db);
      for (final entry in const {
        'auth_session': 'SESSION-SENTINEL',
        'license_code': 'LICENSE-SENTINEL',
        'activation_code': 'ACTIVATION-SENTINEL',
        'device_hw_uuid': 'HW-SENTINEL',
        'device_install_uuid': 'INSTALL-SENTINEL',
        'theme_mode': 'dark',
        'remember_login': '0',
        'demo_password_version': '2',
        'sync_cursor.sales':
            '{"received_at":"2026-01-01T00:00:00Z","id":"sale-1"}',
        'sync_cursor.sales_by_day':
            '{"received_at":"2026-01-01T00:00:00Z","id":"row-1"}',
      }.entries) {
        await db.insert('settings', {'key': entry.key, 'value': entry.value});
      }

      final exportedPath = await DataExporter.exportToJson(
        db,
        requestingUserId: 'owner-1',
      );
      final exported =
          jsonDecode(await File(exportedPath).readAsString()) as Map;
      final exportedKeys = (exported['settings'] as List)
          .map((row) => (row as Map)['key'])
          .toSet();
      for (final secret in const [
        'auth_session',
        'license_code',
        'activation_code',
        'device_hw_uuid',
        'device_install_uuid',
      ]) {
        expect(exportedKeys, isNot(contains(secret)));
      }
      expect(
        exportedKeys,
        containsAll(<String>[
          'theme_mode',
          'remember_login',
          'demo_password_version',
          'sync_cursor.sales',
        ]),
      );

      // Change live state after the backup was taken. The restore must keep
      // the owner's live credential but replace preferences with the backup's
      // values and never resurrect a stripped secret.
      await db.update(
        'settings',
        {'value': 'light'},
        where: 'key = ?',
        whereArgs: ['theme_mode'],
      );
      await db.insert('settings', {
        'key': 'license_code',
        'value': 'LIVE-LICENSE-AFTER-BACKUP',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await db.insert('settings', {
        'key': 'activation_code',
        'value': 'LIVE-ACTIVATION-AFTER-BACKUP',
      }, conflictAlgorithm: ConflictAlgorithm.replace);

      await DataImporter.importFromJson(
        db,
        exportedPath,
        requestingUserId: 'owner-1',
      );

      final settings = {
        for (final row in await db.query('settings'))
          row['key'] as String: row['value'],
      };
      expect(settings['theme_mode'], 'dark');
      expect(settings['remember_login'], '0');
      expect(settings['demo_password_version'], '2');
      for (final secret in const [
        'auth_session',
        'license_code',
        'activation_code',
        'device_hw_uuid',
        'device_install_uuid',
      ]) {
        expect(settings.containsKey(secret), isFalse, reason: secret);
      }
      // Sync cursors are deliberately dropped so the restored till re-reads
      // the cloud from the beginning.
      expect(
        settings.keys.where((key) => key.startsWith('sync_cursor.')),
        isEmpty,
      );

      // The restoring owner is not locked out of their own machine.
      final owner = (await db.query('users')).single;
      expect(owner['password_hash'], 'LIVE_HASH');
      expect(owner['salt'], 'LIVE_SALT');
    } finally {
      await db.close();
    }
  });

  test(
    'restore writes a recovery snapshot and re-registers this device',
    () async {
      final deviceFile = File(
        p.join(tempDir.path, LocalDatabase.deviceIdFileName),
      );
      await deviceFile.writeAsString('this-machine-device');

      final db = await LocalDatabase.openAt(dbPath);
      try {
        await seedOwner(db);
        await db.insert('products', {
          'id': 'local-product',
          'name': 'Local Before Restore',
          'code': 'LOCAL-1',
          'unit': 'kg',
          'selling_price_minor_units': 1000,
          'is_active': 1,
          'created_at': DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        });

        final backupPath = await writeBackup(
          buildBackup(
            products: [
              {
                'id': 'restored-product',
                'name': 'Restored Sugar',
                'code': 'RESTORED-1',
                'unit': 'kg',
                'selling_price_minor_units': 2000,
                'is_active': 1,
                'created_at': DateTime.now().toIso8601String(),
                'updated_at': DateTime.now().toIso8601String(),
              },
            ],
          ),
        );

        await SqliteLocalDataOps(db)
            .restoreBackup(backupPath, userId: 'owner-1');

        // Backup contents landed.
        expect((await db.query('products')).single['id'], 'restored-product');

        // This machine still has a device row, taken from device_id.txt rather
        // than from another till's backup. The backup's own device row remains
        // because it is real history from another register.
        final devices = await db.query('devices', orderBy: 'id');
        expect(
          devices.map((row) => row['id']),
          containsAll(<String>['restored-device', 'this-machine-device']),
        );

        // A pre-restore export was written, and the audit row points at it.
        final recoveryFiles = tempDir
            .listSync()
            .whereType<File>()
            .where(
              (file) => file.uri.pathSegments.last.startsWith(
                'wholesale_pos_backup_',
              ),
            )
            .toList();
        expect(recoveryFiles, hasLength(1));
        final recovery =
            jsonDecode(recoveryFiles.single.readAsStringSync()) as Map;
        expect(
          ((recovery['products'] as List).single as Map)['id'],
          'local-product',
        );

        final audit = await db.query(
          'audit_logs',
          where: 'action = ?',
          whereArgs: ['BACKUP_RESTORED'],
        );
        expect(audit, hasLength(1));
        expect(audit.single['details'], contains('recovery copy saved at'));
        expect(audit.single['details'], contains(recoveryFiles.single.path));
      } finally {
        await db.close();
      }
    },
  );

  test('JSON round-trip carries the four bulk-order tables', () async {
    final db = await LocalDatabase.openAt(dbPath);
    try {
      await seedOwner(db);
      final now = DateTime.now().toIso8601String();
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
      await db.insert('products', {
        'id': 'p-1',
        'name': 'Flour',
        'code': 'FL',
        'unit': 'piece',
        'selling_price_minor_units': 10000,
        'bought_price_minor_units': 5000,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('bulk_orders', {
        'id': 'bo-1',
        'order_no': 7,
        'customer_id': 'c-1',
        'store_id': 'store-1',
        'status': 'OPEN',
        'created_by': 'owner-1',
        'created_at': now,
        'updated_at': now,
        'checked_at': now,
        'checked_by': 'owner-1',
      });
      await db.insert('bulk_order_lines', {
        'id': 'line-1',
        'order_id': 'bo-1',
        'line_no': 1,
        'product_id': 'p-1',
        'product_name_snapshot': 'Flour',
        'unit_factor_milliunits': 1000,
        'quantity_milliunits': 2000,
        'list_price_minor_units': 10000,
        'unit_price_minor_units': 9000,
        'workers_price_minor_units': 500,
        'unit_cost_mm': 4000,
        'cancelled_milliunits': 0,
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('bulk_order_takes', {
        'id': 'take-1',
        'order_id': 'bo-1',
        'line_id': 'line-1',
        'kind': 'TAKE',
        'quantity_milliunits': 500,
        'stock_operation_id': 'op-1',
        'created_by': 'owner-1',
        'created_at': now,
      });
      await db.insert('bulk_order_payments', {
        'id': 'pay-1',
        'order_id': 'bo-1',
        'kind': 'PAYMENT',
        'method': 'CASH',
        'amount_minor_units': 9500,
        'items_part_minor_units': 9000,
        'workers_part_minor_units': 500,
        'created_by': 'owner-1',
        'created_at': now,
      });

      final exportedPath = await DataExporter.exportToJson(
        db,
        requestingUserId: 'owner-1',
      );
      final exported =
          jsonDecode(await File(exportedPath).readAsString()) as Map;
      for (final key in const [
        'bulk_orders',
        'bulk_order_lines',
        'bulk_order_takes',
        'bulk_order_payments',
      ]) {
        expect((exported[key] as List), hasLength(1), reason: key);
      }

      // Import into a fresh database: the takes/payments tables are
      // append-only, so the wipe-and-restore path cannot be exercised by
      // deleting rows on the source.
      final restorePath = p.join(tempDir.path, 'restored.db');
      final restored = await LocalDatabase.openAt(restorePath);
      try {
        await seedOwner(restored);
        await DataImporter.importFromJson(
          restored,
          exportedPath,
          requestingUserId: 'owner-1',
        );

        final order = (await restored.query('bulk_orders')).single;
        expect(order['order_no'], 7);
        expect(order['checked_by'], 'owner-1');
        expect(
          (await restored.query('bulk_order_lines')).single['unit_cost_mm'],
          4000,
        );
        expect(
          (await restored.query('bulk_order_takes')).single['kind'],
          'TAKE',
        );
        final payment = (await restored.query('bulk_order_payments')).single;
        expect(payment['items_part_minor_units'], 9000);
        expect(payment['workers_part_minor_units'], 500);
      } finally {
        await restored.close();
      }
    } finally {
      await db.close();
    }
  });

  test('a 1.5 kg Warehouse list survives export and restore', () async {
    final db = await LocalDatabase.openAt(dbPath);
    final now = DateTime.now().toIso8601String();
    await seedOwner(db);
    await db.insert('picklists', {
      'id': 'p1', 'customer_name': 'Aymen', 'status': 'PARTIAL',
      'created_by': 'owner-1', 'created_at': now, 'updated_at': now,
    });
    await db.insert('picklist_items', {
      'id': 'i1', 'picklist_id': 'p1', 'product_name': 'Rice',
      'requested_qty': 1500, 'taken_qty': 500, 'qty_scale': 1000,
      'unit': 'kg', 'updated_at': now,
    });
    final exported = await DataExporter.exportToJson(
      db, requestingUserId: 'owner-1',
    );
    await db.close();
    final restored = await LocalDatabase.openAt(p.join(tempDir.path, 'r.db'));
    try {
      await seedOwner(restored);
      await DataImporter.importFromJson(
        restored, exported, requestingUserId: 'owner-1',
      );
      final item = (await restored.query('picklist_items')).single;
      expect(
        (item['requested_qty'], item['taken_qty'], item['qty_scale']),
        (1500, 500, 1000),
      );
    } finally {
      await restored.close();
    }
  });

  test('an old backup without qty_scale restores the list at scale 1', () async {
    final now = DateTime.now().toIso8601String();
    final data = backupWith({
      'users': [
        {
          'id': 'owner-1', 'username': 'owner', 'role': 'OWNER',
          'is_active': 1, 'created_at': now,
        },
      ],
      'picklists': [
        {
          'id': 'p1', 'customer_name': 'Aymen', 'status': 'PARTIAL',
          'created_by': 'owner-1', 'created_at': now, 'updated_at': now,
        },
      ],
      'picklist_items': [
        {
          'id': 'i1', 'picklist_id': 'p1', 'product_name': 'Rice',
          'requested_qty': 12, 'taken_qty': 3, 'unit': 'kg',
          'updated_at': now,
        },
      ],
    });
    data['version'] = 2;
    final path = await writeBackup(data);
    final db = await LocalDatabase.openAt(dbPath);
    try {
      await seedOwner(db);
      await DataImporter.importFromJson(
        db, path, requestingUserId: 'owner-1',
      );
      final item = (await db.query('picklist_items')).single;
      expect(
        (item['requested_qty'], item['taken_qty'], item['qty_scale']),
        (12, 3, 1),
      );
    } finally {
      await db.close();
    }
  });

  test('a version 3 backup without the requests table still restores', () async {
    final data = buildBackup()..remove('action_requests');
    data['version'] = 3;
    final path = await writeBackup(data);
    final db = await LocalDatabase.openAt(dbPath);
    try {
      await seedOwner(db);
      await DataImporter.importFromJson(db, path, requestingUserId: 'owner-1');
      expect(await db.query('action_requests'), isEmpty);
      // A version 4 backup without it is still refused.
      data['version'] = 4;
      await expectLater(
        DataImporter.importFromJson(
          db,
          await writeBackup(data),
          requestingUserId: 'owner-1',
        ),
        throwsA(isA<Exception>()),
      );
    } finally {
      await db.close();
    }
  });
}
