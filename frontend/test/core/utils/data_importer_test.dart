import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

import '../../helpers/empty_backup.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  late Directory tempDir;
  late Database db;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('wholesale_pos_import_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
    db = await LocalDatabase.openInMemory();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
  });

  tearDown(() async {
    await db.close();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows occasionally holds a handle a moment longer.
    }
  });

  Map<String, dynamic> buildBackup() {
    final now = DateTime.now().toIso8601String();
    final saleItem = <String, dynamic>{
      'id': 'item-1',
      'sale_id': 'sale-1',
      'product_id': 'prod-1',
      'product_name_snapshot': 'Sugar',
      'unit_price_snapshot_minor_units': 2000,
      'line_discount_minor_units': 0,
      'line_total_minor_units': 6000,
      'quantity_text': '3 bags',
      'notes': 'haggled price',
    };
    return backupWith({
      'users': [
        {
          'id': 'owner-1',
          'username': 'owner',
          'password_hash': 'x',
          'salt': 'x',
          'role': 'OWNER',
          'is_active': 1,
          'created_at': now,
        },
      ],
      'sales': [
        {
          'id': 'sale-1',
          'receipt_number': 'REC-001',
          'cashier_id': 'owner-1',
          'device_id': 'device-1',
          'shift_id': 'shift-1',
          'payment_method': 'CASH',
          'subtotal_minor_units': 6000,
          'discount_minor_units': 0,
          'total_minor_units': 6000,
          'amount_paid_minor_units': 6000,
          'change_minor_units': 0,
          'status': 'COMPLETED',
          'created_at': now,
        },
      ],
      'sale_items': [saleItem],
      'shifts': [
        {
          'id': 'shift-1',
          'cashier_id': 'owner-1',
          'opening_cash_minor_units': 0,
          'status': 'CLOSED',
          'opened_at': now,
        },
      ],
      'audit_logs': [
        {
          'id': 'log-1',
          'user_id': 'owner-1',
          'action': 'SALE_COMPLETED',
          'created_at': now,
        },
      ],
      'devices': [
        {'id': 'device-1', 'name': 'PC', 'platform': 'Windows'},
      ],
      'counters': [
        {'name': 'receipt-20261022', 'value': 1},
      ],
      'settings': [
        {'key': 'theme_mode', 'value': 'light'},
      ],
    });
  }

  Future<String> writeBackup(Map<String, dynamic> data) async {
    final path = p.join(tempDir.path, 'backup.json');
    await File(path).writeAsString(jsonEncode(data));
    return path;
  }

  test('typed quantities and notes come back unchanged', () async {
    final path = await writeBackup(buildBackup());

    await DataImporter.importFromJson(db, path, requestingUserId: 'owner-1');

    final item = (await db.query(
      'sale_items',
      where: 'id = ?',
      whereArgs: ['item-1'],
    )).single;
    expect(item['quantity_text'], '3 bags');
    expect(item['billing_quantity_milliunits'], isNull);
    expect(item['notes'], 'haggled price');
  });

  test('a backup of another version is refused', () async {
    for (final version in [0, LocalDatabase.schemaVersion + 1, null]) {
      final path = await writeBackup(buildBackup()..['version'] = version);
      await expectLater(
        DataImporter.importFromJson(db, path, requestingUserId: 'owner-1'),
        throwsA(
          predicate((e) => '$e'.contains('made by another version of the app')),
        ),
      );
    }
    // The original data is untouched.
    expect(await db.query('sales'), isEmpty);
  });

  test(
    'warehouse picklists and tombstones round-trip through export and restore',
    () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('picklist_customers', {
        'id': 'warehouse-customer-1',
        'name': 'Alem Shop',
        'phone': '0912345678',
        'created_at': now,
      });
      await db.insert('picklists', {
        'id': 'picklist-1',
        'customer_name': 'Alem Shop',
        'status': 'COMPLETED',
        'created_by': 'owner-1',
        'created_at': now,
        'updated_at': now,
        'deleted_at': now,
      });
      await db.insert('picklist_items', {
        'id': 'picklist-item-1',
        'picklist_id': 'picklist-1',
        'product_name': 'Sugar',
        'requested_qty': 10,
        'taken_qty': 8,
        'unit': 'kg',
        'unit_price_minor_units': 2500,
        'line_total_minor_units': 20000,
        'updated_at': now,
        'deleted_at': now,
      });

      final exportPath = await DataExporter.exportToJson(
        db,
        requestingUserId: 'owner-1',
      );
      final exported =
          jsonDecode(await File(exportPath).readAsString()) as Map;
      expect(exported['picklists'], hasLength(1));
      expect(exported['picklist_items'], hasLength(1));
      expect(exported['picklist_customers'], hasLength(1));
      expect((exported['picklists'] as List).single['deleted_at'], now);
      expect((exported['picklist_items'] as List).single['deleted_at'], now);

      // A post-export local row must be replaced, not left beside the backup.
      await db.insert('picklists', {
        'id': 'stale-picklist',
        'customer_name': 'Stale',
        'status': 'PENDING',
        'created_by': 'owner-1',
        'created_at': now,
        'updated_at': now,
      });

      await DataImporter.importFromJson(
        db,
        exportPath,
        requestingUserId: 'owner-1',
      );

      final restoredLists = await db.query('picklists', orderBy: 'id');
      final restoredItems = await db.query('picklist_items');
      final restoredCustomers = await db.query('picklist_customers');
      expect(restoredLists.map((row) => row['id']), ['picklist-1']);
      expect(restoredLists.single['deleted_at'], now);
      expect(restoredItems.single['taken_qty'], 8);
      expect(restoredItems.single['deleted_at'], now);
      expect(restoredCustomers.single['name'], 'Alem Shop');
    },
  );

  test(
    'malformed picklist backup is rejected before changing existing warehouse data',
    () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('picklists', {
        'id': 'keep-picklist',
        'customer_name': 'Keep',
        'status': 'PENDING',
        'created_by': 'owner-1',
        'created_at': now,
        'updated_at': now,
      });
      final data = buildBackup()
        ..['picklists'] = <dynamic>[]
        ..['picklist_items'] = [
          {
            'id': 'broken-item',
            // Missing picklist_id and other required values.
            'product_name': 'Bad row',
          },
        ]
        ..['picklist_customers'] = <dynamic>[];
      final path = await writeBackup(data);

      await expectLater(
        DataImporter.importFromJson(
          db,
          path,
          requestingUserId: 'owner-1',
        ),
        throwsException,
      );

      final unchanged = await db.query('picklists');
      expect(unchanged.single['id'], 'keep-picklist');
      expect(await db.query('picklist_items'), isEmpty);
    },
  );

  test('a cashier cannot restore a backup', () async {
    final path = await writeBackup(buildBackup());

    await expectLater(
      DataImporter.importFromJson(db, path, requestingUserId: 'cashier-9'),
      throwsException,
    );
  });

  test('restores void_requests', () async {
    final now = DateTime.now().toIso8601String();
    final data = buildBackup()
      ..['void_requests'] = [
        {
          'id': 'vr-1',
          'sale_id': 'sale-1',
          'requested_by': 'owner-1',
          'reason': 'wrong price',
          'status': 'PENDING',
          'created_at': now,
          'decided_by': null,
          'decided_at': null,
        },
      ];
    final path = await writeBackup(data);

    await DataImporter.importFromJson(db, path, requestingUserId: 'owner-1');

    final request = (await db.query('void_requests')).single;
    expect(request['sale_id'], 'sale-1');
    expect(request['status'], 'PENDING');
    expect(request['reason'], 'wrong price');
  });

  test('rejects a malformed void_requests record', () async {
    final data = buildBackup()
      ..['void_requests'] = [
        {
          // Missing reason and status.
          'id': 'vr-bad',
          'sale_id': 'sale-1',
          'requested_by': 'owner-1',
          'created_at': DateTime.now().toIso8601String(),
        },
      ];
    final path = await writeBackup(data);

    await expectLater(
      DataImporter.importFromJson(db, path, requestingUserId: 'owner-1'),
      throwsException,
    );
    // Original data untouched.
    expect(await db.query('sales'), isEmpty);
  });

  // A plaintext backup must never carry replayable credentials or
  // licensing / session / device-identity secrets.
  test('export strips password_hash/salt and licensing secrets', () async {
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'sak',
      'password_hash': 'SECRET_HASH_SENTINEL',
      'salt': 'SECRET_SALT_SENTINEL',
      'role': 'CASHIER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
    for (final kv in const {
      'auth_session': 'SESSION_SENTINEL',
      'license_code': 'LICENSE_SENTINEL',
      'activation_code': 'ACTIVATION_SENTINEL',
      'device_hw_uuid': 'HWUUID_SENTINEL',
      'device_install_uuid': 'INSTALLUUID_SENTINEL',
      'theme_mode': 'light',
    }.entries) {
      await db.insert('settings', {'key': kv.key, 'value': kv.value});
    }

    final path = await DataExporter.exportToJson(
      db,
      requestingUserId: 'owner-1',
    );
    final raw = await File(path).readAsString();
    final data = jsonDecode(raw) as Map<String, dynamic>;

    // No user row carries a credential column, and no sentinel value leaks.
    for (final row in data['users'] as List) {
      expect((row as Map).containsKey('password_hash'), isFalse);
      expect(row.containsKey('salt'), isFalse);
    }
    // Only the safe setting survives; every secret key is dropped.
    final settingKeys = (data['settings'] as List)
        .map((r) => (r as Map)['key'])
        .toSet();
    expect(settingKeys, contains('theme_mode'));
    for (final secret in const [
      'auth_session',
      'license_code',
      'activation_code',
      'device_hw_uuid',
      'device_install_uuid',
    ]) {
      expect(settingKeys.contains(secret), isFalse);
    }
    for (final sentinel in const [
      'SECRET_HASH_SENTINEL',
      'SECRET_SALT_SENTINEL',
      'SESSION_SENTINEL',
      'LICENSE_SENTINEL',
      'ACTIVATION_SENTINEL',
      'HWUUID_SENTINEL',
      'INSTALLUUID_SENTINEL',
    ]) {
      expect(raw.contains(sentinel), isFalse, reason: 'leaked $sentinel');
    }
  });

  // A hash-free (safe) backup still restores: the owner keeps their live
  // password, every other account is re-seeded to an unusable hash.
  test(
    'restore re-seeds a hash-free backup; owner kept, others locked',
    () async {
      final now = DateTime.now().toIso8601String();
      final data = buildBackup()
        ..['users'] = [
          {
            'id': 'owner-1',
            'username': 'owner',
            'role': 'OWNER',
            'is_active': 1,
            'created_at': now,
          },
          {
            'id': 'cashier-1',
            'username': 'sak',
            'role': 'CASHIER',
            'is_active': 1,
            'created_at': now,
          },
        ];
      final path = await writeBackup(data);

      await DataImporter.importFromJson(db, path, requestingUserId: 'owner-1');

      final users = await db.query('users');
      final owner = users.firstWhere((u) => u['id'] == 'owner-1');
      final cashier = users.firstWhere((u) => u['id'] == 'cashier-1');
      // Owner keeps the live credential seeded in setUp ('x'/'x').
      expect(owner['password_hash'], 'x');
      expect(owner['salt'], 'x');
      // Cashier gets a well-formed but random digest that no password matches.
      expect(cashier['password_hash'], isNotNull);
      expect(cashier['password_hash'], startsWith('pbkdf2-sha256\$'));
      expect(cashier['password_hash'], isNot('x'));
      expect(cashier['salt'], isNotNull);
    },
  );

  // Feature permissions are non-secret and must survive export → import so a
  // restored staff account keeps exactly the tabs the owner ticked.
  test('permissions round-trip through export/import', () async {
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'sak',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'is_active': 1,
      'permissions': jsonEncode(['pos']),
      'created_at': now,
    });

    final path = await DataExporter.exportToJson(
      db,
      requestingUserId: 'owner-1',
    );
    final data =
        jsonDecode(await File(path).readAsString()) as Map<String, dynamic>;
    final exported = (data['users'] as List).firstWhere(
      (u) => (u as Map)['id'] == 'cashier-1',
    ) as Map<String, dynamic>;
    expect(exported['permissions'], jsonEncode(['pos']));

    await DataImporter.importFromJson(db, path, requestingUserId: 'owner-1');

    final cashier = (await db.query(
      'users',
      where: 'id = ?',
      whereArgs: ['cashier-1'],
    )).single;
    expect(cashier['permissions'], jsonEncode(['pos']));
  });

  // Restoring a backup must not leave stale unsynced outbox rows,
  // orphaned proof photos, or stale sync cursors that would cause the next
  // drain to re-push pre-restore state to the cloud.
  test(
    'restore clears the sync outbox, movement photos and sync cursors',
    () async {
      // Stale pre-restore state that must not survive the restore.
      await db.insert('sync_outbox', {
        'id': 'outbox-1',
        'entity_type': 'sale',
        'entity_id': 'sale-1',
        'operation': 'UPSERT',
        'payload': '{}',
        'created_at': DateTime.now().toIso8601String(),
        'synced_at': null,
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': 'owner-1',
        'opening_cash_minor_units': 0,
        'status': 'OPEN',
        'opened_at': DateTime.now().toIso8601String(),
      });
      await db.insert('cash_movements', {
        'id': 'move-1',
        'shift_id': 'shift-1',
        'type': 'DEPOSIT',
        'amount_minor_units': 1000,
        'reason': 'Float top-up',
        'created_at': DateTime.now().toIso8601String(),
      });
      await db.insert('cash_movement_photos', {
        'movement_id': 'move-1',
        'jpeg_bytes': Uint8List.fromList([1, 2, 3]),
        'created_at': DateTime.now().toIso8601String(),
      });
      await db.insert('settings', {
        'key': 'sync_cursor.sales',
        'value': '{"received_at":"2026-01-01T00:00:00Z","id":"sale-1"}',
      });

      final path = await writeBackup(buildBackup());
      await DataImporter.importFromJson(db, path, requestingUserId: 'owner-1');

      expect(await db.query('sync_outbox'), isEmpty);
      expect(await db.query('cash_movement_photos'), isEmpty);
      final cursors = await db.query(
        'settings',
        where: 'key LIKE ?',
        whereArgs: ['sync_cursor.%'],
      );
      expect(cursors, isEmpty);
      // Non-secret theme setting survives.
      expect(
        (await db.query("settings", where: "key = 'theme_mode'")).isNotEmpty,
        isTrue,
      );
    },
  );
}
