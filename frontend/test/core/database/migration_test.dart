import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show DatabaseException;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart';

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('wholesale_pos_test_');
    dbPath = p.join(tempDir.path, 'test.db');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows occasionally holds the file handle a moment longer.
    }
  });

  test('Upgrades a v5 database to v6 without losing cash movements', () async {
    var db = await LocalDatabase.openAt(dbPath);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'user-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 10000,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('cash_movements', {
      'id': 'movement-1',
      'shift_id': 'shift-1',
      'type': 'CASH_IN',
      'amount_minor_units': 5000,
      'reason': 'float top-up',
      'created_at': now,
      'user_id': 'user-1',
    });

    // Rewind the database to the v5 shape: cash_movements had user_id added
    // with ALTER TABLE (so no foreign key), and counters/settings did not
    // exist yet.
    await db.execute('''
      CREATE TABLE cash_movements_v5 (
        id TEXT PRIMARY KEY,
        shift_id TEXT NOT NULL,
        type TEXT NOT NULL,
        amount_minor_units INTEGER NOT NULL,
        reason TEXT,
        created_at TEXT NOT NULL,
        user_id TEXT
      )
    ''');
    await db.execute('''
      INSERT INTO cash_movements_v5
        (id, shift_id, type, amount_minor_units, reason, created_at, user_id)
      SELECT id, shift_id, type, amount_minor_units, reason, created_at, user_id
      FROM cash_movements
    ''');
    await db.execute('DROP TABLE cash_movements');
    await db.execute('ALTER TABLE cash_movements_v5 RENAME TO cash_movements');
    await db.execute('DROP TABLE counters');
    await db.execute('DROP TABLE settings');
    await db.execute('DROP INDEX IF EXISTS sales_created_at');
    await db.execute('DROP INDEX IF EXISTS sale_items_sale_id');
    await db.execute('DROP INDEX IF EXISTS audit_logs_created_at');
    await db.execute('DROP INDEX IF EXISTS cash_movements_shift_id');
    await db.execute('PRAGMA user_version = 5');
    await db.close();

    db = await LocalDatabase.openAt(dbPath);

    final version = await db.rawQuery('PRAGMA user_version');
    expect(version.first.values.first, LocalDatabase.schemaVersion);

    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();
    expect(tables, containsAll(['counters', 'settings', 'cash_movements']));

    final foreignKeys = await db.rawQuery(
      'PRAGMA foreign_key_list(cash_movements)',
    );
    expect(foreignKeys.any((row) => row['table'] == 'users'), isTrue);

    final movement = (await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: ['movement-1'],
    )).single;
    expect(movement['amount_minor_units'], 5000);
    expect(movement['user_id'], 'user-1');

    final indexes = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    )).map((row) => row['name'] as String).toSet();
    expect(
      indexes,
      containsAll([
        'sales_shift_id',
        'sales_created_at',
        'sale_items_sale_id',
        'audit_logs_created_at',
        'cash_movements_shift_id',
      ]),
    );

    final triggers = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'trigger'",
    )).map((row) => row['name'] as String).toSet();
    expect(
      triggers,
      containsAll([
        'prevent_second_open_shift_insert',
        'prevent_second_open_shift_update',
      ]),
    );

    await db.close();
  });

  test('Upgrades a v6 database to v7, preserving sale items and adding finance tables', () async {
    var db = await LocalDatabase.openAt(dbPath);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'user-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'CLOSED',
      'opened_at': now,
    });
    await db.insert('sales', {
      'id': 'sale-1',
      'receipt_number': 'REC-001',
      'cashier_id': 'user-1',
      'device_id': 'device-1',
      'shift_id': 'shift-1',
      'subtotal_minor_units': 7000,
      'discount_minor_units': 0,
      'total_minor_units': 7000,
      'amount_paid_minor_units': 7000,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });

    // Rewind sale_items to the v6 shape: an integer quantity column and no
    // flexible-quantity columns. Remove the future movement ledger first so its
    // sale-line trigger cannot interfere with this legacy table rebuild.
    await db.execute('DROP TABLE stock_movements');
    await db.execute('DROP TABLE sale_items');
    await db.execute('''
      CREATE TABLE sale_items (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        product_name_snapshot TEXT NOT NULL,
        unit_price_snapshot_minor_units INTEGER NOT NULL,
        quantity INTEGER NOT NULL,
        line_discount_minor_units INTEGER NOT NULL DEFAULT 0,
        line_total_minor_units INTEGER NOT NULL,
        FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
      )
    ''');
    await db.insert('sale_items', {
      'id': 'item-1',
      'sale_id': 'sale-1',
      'product_id': 'prod-1',
      'product_name_snapshot': 'Sugar',
      'unit_price_snapshot_minor_units': 3500,
      'quantity': 2,
      'line_discount_minor_units': 0,
      'line_total_minor_units': 7000,
    });
    await db.execute('PRAGMA user_version = 6');
    await db.close();

    db = await LocalDatabase.openAt(dbPath);

    final version = await db.rawQuery('PRAGMA user_version');
    expect(version.first.values.first, LocalDatabase.schemaVersion);

    // Legacy values were copied into both new columns: quantity 2 becomes
    // text "2" and billing milliunits 2000.
    final item = (await db.query(
      'sale_items',
      where: 'id = ?',
      whereArgs: ['item-1'],
    )).single;
    expect(item['quantity_text'], '2');
    expect(item['billing_quantity_milliunits'], 2000);
    expect(item['line_total_minor_units'], 7000);
    final columns = await db.rawQuery('PRAGMA table_info(sale_items)');
    expect(
      columns.map((row) => row['name']),
      containsAll(['quantity_text', 'billing_quantity_milliunits', 'notes']),
    );
    expect(columns.map((row) => row['name']), isNot(contains('quantity')));

    // The finance tables and their indexes exist after the upgrade.
    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();
    expect(tables, containsAll(['finance_categories', 'finance_entries']));
    final indexes = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    )).map((row) => row['name'] as String).toSet();
    expect(
      indexes,
      containsAll([
        'finance_entries_category_id',
        'finance_entries_status',
        'finance_entries_entry_date',
      ]),
    );

    // The sale itself survived untouched.
    final sale = (await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: ['sale-1'],
    )).single;
    expect(sale['total_minor_units'], 7000);

    await db.close();
  });

  test(
    'Upgrades a v7 database to v8, adding void_requests and its indexes',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 'user-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'is_active': 1,
        'created_at': now,
      });
      await db.insert('devices', {
        'id': 'device-1',
        'name': 'PC',
        'platform': 'Windows',
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': 'user-1',
        'opening_cash_minor_units': 0,
        'status': 'CLOSED',
        'opened_at': now,
      });
      await db.insert('sales', {
        'id': 'sale-1',
        'receipt_number': 'REC-001',
        'cashier_id': 'user-1',
        'device_id': 'device-1',
        'shift_id': 'shift-1',
        'subtotal_minor_units': 5000,
        'discount_minor_units': 0,
        'total_minor_units': 5000,
        'amount_paid_minor_units': 5000,
        'change_minor_units': 0,
        'status': 'COMPLETED',
        'created_at': now,
      });

      // Rewind to the v7 shape: no void_requests table or indexes.
      await db.execute('DROP TABLE void_requests');
      await db.execute('DROP INDEX IF EXISTS void_requests_sale_id');
      await db.execute('DROP INDEX IF EXISTS void_requests_status');
      await db.execute('PRAGMA user_version = 7');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);

      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      final tables = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      )).map((row) => row['name'] as String).toSet();
      expect(tables, contains('void_requests'));

      final indexes = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index'",
      )).map((row) => row['name'] as String).toSet();
      expect(
        indexes,
        containsAll(['void_requests_sale_id', 'void_requests_status']),
      );

      // void_requests references both sales and users.
      final foreignKeys = await db.rawQuery(
        'PRAGMA foreign_key_list(void_requests)',
      );
      final fkTables = foreignKeys.map((row) => row['table']).toSet();
      expect(fkTables, containsAll(['sales', 'users']));

      // The pre-existing sale survived the upgrade untouched.
      final sale = (await db.query(
        'sales',
        where: 'id = ?',
        whereArgs: ['sale-1'],
      )).single;
      expect(sale['total_minor_units'], 5000);

      await db.close();
    },
  );

  test('Upgrades a v8 database to v9, adding the sync_outbox queue', () async {
    var db = await LocalDatabase.openAt(dbPath);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'user-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'CLOSED',
      'opened_at': now,
    });
    await db.insert('sales', {
      'id': 'sale-1',
      'receipt_number': 'REC-001',
      'cashier_id': 'user-1',
      'device_id': 'device-1',
      'shift_id': 'shift-1',
      'subtotal_minor_units': 5000,
      'discount_minor_units': 0,
      'total_minor_units': 5000,
      'amount_paid_minor_units': 5000,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });

    // Rewind to the v8 shape: no sync_outbox table or its pending index.
    await db.execute('DROP TABLE sync_outbox');
    await db.execute('DROP INDEX IF EXISTS sync_outbox_pending');
    await db.execute('PRAGMA user_version = 8');
    await db.close();

    db = await LocalDatabase.openAt(dbPath);

    final version = await db.rawQuery('PRAGMA user_version');
    expect(version.first.values.first, LocalDatabase.schemaVersion);

    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();
    expect(tables, contains('sync_outbox'));

    final indexes = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    )).map((row) => row['name'] as String).toSet();
    expect(indexes, contains('sync_outbox_pending'));

    // sync_outbox is a fresh empty queue: nothing is marked pending yet.
    expect(await db.query('sync_outbox'), isEmpty);

    // The pre-existing sale survived the upgrade untouched.
    final sale = (await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: ['sale-1'],
    )).single;
    expect(sale['total_minor_units'], 5000);

    await db.close();
  });

  test(
    'Upgrades a v9 database to v10, adding deleted_at + payment_method',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 'user-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'is_active': 1,
        'created_at': now,
      });

      // Rewind the finance tables to their v9 shape: no deleted_at on people
      // and no payment_method on entries. Existing rows must survive the
      // additive upgrade reading back as active / no-method.
      await db.execute('DROP TABLE IF EXISTS finance_entries');
      await db.execute('DROP TABLE IF EXISTS finance_categories');
      await db.execute('''
        CREATE TABLE finance_categories (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE finance_entries (
          id TEXT PRIMARY KEY,
          category_id TEXT NOT NULL,
          source TEXT NOT NULL,
          amount_minor_units INTEGER NOT NULL,
          description TEXT,
          status TEXT NOT NULL DEFAULT 'PENDING',
          entry_date TEXT NOT NULL,
          created_at TEXT NOT NULL,
          created_by TEXT NOT NULL,
          completed_at TEXT,
          completed_by TEXT,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(category_id) REFERENCES finance_categories(id),
          FOREIGN KEY(created_by) REFERENCES users(id),
          FOREIGN KEY(completed_by) REFERENCES users(id)
        )
      ''');
      await db.insert('finance_categories', {
        'id': 'cat-1',
        'name': 'Transport',
        'created_at': now,
        'updated_at': now,
      });
      await db.insert('finance_entries', {
        'id': 'entry-1',
        'category_id': 'cat-1',
        'source': 'ABC Shipping',
        'amount_minor_units': 120000,
        'status': 'PENDING',
        'entry_date': now,
        'created_at': now,
        'created_by': 'user-1',
        'updated_at': now,
      });
      await db.execute('PRAGMA user_version = 9');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);

      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      final catCols = (await db.rawQuery(
        'PRAGMA table_info(finance_categories)',
      )).map((row) => row['name']);
      expect(catCols, contains('deleted_at'));

      final entryCols = (await db.rawQuery(
        'PRAGMA table_info(finance_entries)',
      )).map((row) => row['name']);
      expect(entryCols, contains('payment_method'));

      final category = (await db.query(
        'finance_categories',
        where: 'id = ?',
        whereArgs: ['cat-1'],
      )).single;
      expect(category['deleted_at'], isNull);

      final entry = (await db.query(
        'finance_entries',
        where: 'id = ?',
        whereArgs: ['entry-1'],
      )).single;
      expect(entry['payment_method'], isNull);

      await db.close();
    },
  );

  test('Re-registers the persisted device ID after a restore', () async {
    var db = await LocalDatabase.openAt(dbPath);
    final deviceId = await LocalDatabase.registerCurrentDevice(db);
    expect(
      await File(p.join(tempDir.path, LocalDatabase.deviceIdFileName)).exists(),
      isTrue,
    );

    // Simulate a restore that replaced the devices table.
    await db.delete('devices');
    expect(await db.query('devices'), isEmpty);
    await db.close();

    db = await LocalDatabase.openAt(dbPath);
    final restoredId = await LocalDatabase.registerCurrentDevice(db);

    expect(restoredId, deviceId);
    final devices = await db.query('devices');
    expect(devices.length, 1);
    expect(devices.single['id'], deviceId);
    await db.close();
  });

  test(
    'Upgrades a v10 database to v11, backfilling staff feature permissions',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      // Rewind to the v10 users shape by dropping the permissions column.
      await db.execute('ALTER TABLE users DROP COLUMN permissions');
      await db.insert('users', {
        'id': 'owner-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'is_active': 1,
        'created_at': now,
      });
      await db.insert('users', {
        'id': 'cashier-1',
        'username': 'cashier',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'CASHIER',
        'is_active': 1,
        'created_at': now,
      });
      await db.execute('PRAGMA user_version = 10');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final cols = await db.rawQuery('PRAGMA table_info(users)');
      expect(
        cols.any((column) => column['name'] == 'permissions'),
        isTrue,
        reason: 'v11 upgrade must re-add the permissions column',
      );

      final ownerRow = (await db.query(
        'users',
        where: 'id = ?',
        whereArgs: ['owner-1'],
      )).single;
      final cashierRow = (await db.query(
        'users',
        where: 'id = ?',
        whereArgs: ['cashier-1'],
      )).single;
      // Owner bypasses the tick list; existing cashiers keep the tabs they
      // already had (today's cashier matrix).
      expect(User.decodePermissions(ownerRow['permissions']), isEmpty);
      expect(User.decodePermissions(cashierRow['permissions']), [
        'pos',
        'register',
        'reports',
      ]);

      await db.close();
    },
  );

  test(
    'Upgrades a v13 database to v14, adding the user recycle flag',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      // Rewind to the v13 users shape: no deleted_at column.
      await db.execute('ALTER TABLE users DROP COLUMN deleted_at');
      await db.insert('users', {
        'id': 'cashier-1',
        'username': '0912345678',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'CASHIER',
        'is_active': 0,
        'created_at': now,
      });
      await db.execute('PRAGMA user_version = 13');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      final cols = await db.rawQuery('PRAGMA table_info(users)');
      expect(
        cols.any((column) => column['name'] == 'deleted_at'),
        isTrue,
        reason: 'v14 upgrade must add the deleted_at column',
      );

      // Every pre-existing account starts out as *not* deleted.
      final row = (await db.query(
        'users',
        where: 'id = ?',
        whereArgs: ['cashier-1'],
      )).single;
      expect(row['deleted_at'], isNull);
      expect(row['is_active'], 0);

      await db.close();
    },
  );

  test(
    'Upgrades a v15 database to v16, moving proof photos into a BLOB table',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      final jpeg = base64Encode(List<int>.generate(64, (i) => i));
      await db.insert('users', {
        'id': 'user-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'created_at': now,
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': 'user-1',
        'opening_cash_minor_units': 0,
        'status': 'OPEN',
        'opened_at': now,
      });
      // v15 shape: the JPEG is base64 TEXT on the movement row.
      await db.insert('cash_movements', {
        'id': 'movement-1',
        'shift_id': 'shift-1',
        'user_id': 'user-1',
        'type': 'WITHDRAWAL',
        'amount_minor_units': 5000,
        'reason': 'supplier',
        'created_at': now,
        'photo': jpeg,
      });
      await db.execute('DROP TABLE cash_movement_photos');
      await db.execute('PRAGMA user_version = 15');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      final photos = await db.query('cash_movement_photos');
      expect(photos, hasLength(1));
      expect(photos.single['movement_id'], 'movement-1');
      expect(photos.single['jpeg_bytes'], isA<List<int>>());
      expect((photos.single['jpeg_bytes'] as List<int>).length, 64);

      final movement = (await db.query(
        'cash_movements',
        where: 'id = ?',
        whereArgs: ['movement-1'],
      )).single;
      expect(
        movement['photo'],
        isNull,
        reason: 'v16 must clear the legacy base64 column',
      );

      // The ledger read still hands the view a base64 string to decode.
      final ledger = await SqfliteShiftRepository(db)
          .getCashMovements(shiftId: 'shift-1');
      expect(ledger.single.photo, jpeg);

      await db.close();
    },
  );

  test(
    'Upgrades a v16 database to v17, recording which collection paid a deposit',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 'user-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'created_at': now,
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': 'user-1',
        'opening_cash_minor_units': 0,
        'status': 'OPEN',
        'opened_at': now,
      });
      // v16 shape: a deposit with nothing to say about which collection it is.
      await db.insert('cash_movements', {
        'id': 'movement-1',
        'shift_id': 'shift-1',
        'user_id': 'user-1',
        'type': 'DEPOSIT',
        'amount_minor_units': 10000,
        'reason': 'Collected from Alem',
        'created_at': now,
      });
      await db.execute(
        'ALTER TABLE cash_movements DROP COLUMN source_finance_entry_id',
      );
      await db.execute('PRAGMA user_version = 16');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      final columns = await db.rawQuery('PRAGMA table_info(cash_movements)');
      expect(
        columns.map((c) => c['name']),
        contains('source_finance_entry_id'),
        reason:
            'the ledger needs a key that survives two devices choosing '
            'different uuids for one collection',
      );
      // History is not rewritten: an old deposit stays unattributed rather than
      // being guessed at, and the money it represents is untouched.
      final movement = (await db.query(
        'cash_movements',
        where: 'id = ?',
        whereArgs: ['movement-1'],
      )).single;
      expect(movement['source_finance_entry_id'], isNull);
      expect(movement['amount_minor_units'], 10000);

      await db.close();
    },
  );

  test(
    'Upgrades a v17 database to v18, binding each drawer to an account',
    () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      // v17 shape: no guard on shifts.cashier_id, no users.updated_at.
      await db.execute(
        'DROP TRIGGER IF EXISTS shifts_cashier_must_exist_insert',
      );
      await db.execute(
        'DROP TRIGGER IF EXISTS shifts_cashier_must_exist_update',
      );
      await db.execute('ALTER TABLE users DROP COLUMN updated_at');
      await db.insert('users', {
        'id': 'user-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'created_at': now,
      });
      await db.insert('shifts', {
        'id': 'shift-1',
        'cashier_id': 'user-1',
        'opening_cash_minor_units': 10000,
        'status': 'CLOSED',
        'opened_at': now,
        'closed_at': now,
      });
      // A drawer whose operator was never created on this till, exactly what a
      // pull writes when the shift lands before its cashier. v17 had no way to
      // refuse it, so it is on disk before the upgrade runs.
      await db.insert('shifts', {
        'id': 'shift-2',
        'cashier_id': 'user-away',
        'opening_cash_minor_units': 0,
        'status': 'CLOSED',
        'opened_at': now,
        'closed_at': now,
      });
      await db.execute('PRAGMA user_version = 17');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      // The history survives, including the drawer with no local operator.
      final shifts = await db.query('shifts', orderBy: 'id');
      expect(shifts, hasLength(2));
      expect(shifts.first['opening_cash_minor_units'], 10000);
      expect(shifts.last['cashier_id'], 'user-away');

      final triggers = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger'",
      )).map((row) => row['name'] as String).toSet();
      expect(
        triggers,
        containsAll([
          'shifts_cashier_must_exist_insert',
          'shifts_cashier_must_exist_update',
        ]),
      );
      // The rebuild-free guard must not have cost the open-shift protection.
      final indexes = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index'",
      )).map((row) => row['name'] as String).toSet();
      expect(indexes, contains('one_open_shift'));

      // The constraint is live: an unknown cashier can no longer be stored...
      await expectLater(
        db.insert('shifts', {
          'id': 'shift-3',
          'cashier_id': 'nobody',
          'opening_cash_minor_units': 0,
          'status': 'CLOSED',
          'opened_at': now,
        }),
        throwsA(isA<DatabaseException>()),
      );
      // ...while the empty placeholder the pull writes still lands, so a sale
      // that arrives before its drawer is not dropped.
      await db.insert('shifts', {
        'id': 'shift-4',
        'cashier_id': '',
        'opening_cash_minor_units': 0,
        'status': 'CLOSED',
        'opened_at': now,
      });

      // v19 backfills the stamp the cloud compares, from the creation time.
      final owner = (await db.query(
        'users',
        where: 'id = ?',
        whereArgs: ['user-1'],
      )).single;
      expect(owner['updated_at'], isNotNull);
      expect(owner['updated_at'], owner['created_at']);

      await db.close();
    },
  );

  group('Schema v42 — v31 stock ledger damage repair', () {
    test(
      'Repairs a database damaged by the v31 rebuild: missing indexes/triggers and FK pointing at stock_movements_v28',
      () async {
        var db = await LocalDatabase.openAt(dbPath);
        final now = DateTime.now().toIso8601String();

        // Seed minimal data for a sale movement and an inventory adjustment.
        await db.insert('users', {
          'id': 'user-1',
          'username': 'owner',
          'password_hash': 'x',
          'salt': 'x',
          'role': 'OWNER',
          'created_at': now,
        });
        await db.insert('devices', {
          'id': 'device-1',
          'name': 'PC',
          'platform': 'Windows',
        });
        await db.insert('shifts', {
          'id': 'shift-1',
          'cashier_id': 'user-1',
          'opening_cash_minor_units': 0,
          'status': 'OPEN',
          'opened_at': now,
        });
        await db.insert('stores', {
          'id': 'store-1',
          'name': 'Main',
          'pos_direct_deduction': 1,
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
        await db.insert('store_inventory', {
          'id': 'stock-1',
          'store_id': 'store-1',
          'product_id': 'product-1',
          'on_hand_milliunits': 5000,
          'cloud_on_hand_milliunits': 5000,
          'movement_sync_seq': 0,
          'created_at': now,
          'updated_at': now,
        });
        await db.insert('sales', {
          'id': 'sale-1',
          'receipt_number': 'REC-1',
          'cashier_id': 'user-1',
          'device_id': 'device-1',
          'shift_id': 'shift-1',
          'payment_method': 'CASH',
          'subtotal_minor_units': 5000,
          'discount_minor_units': 0,
          'total_minor_units': 5000,
          'amount_paid_minor_units': 5000,
          'change_minor_units': 0,
          'status': 'COMPLETED',
          'created_at': now,
        });
        await db.insert('sale_items', {
          'id': 'item-1',
          'sale_id': 'sale-1',
          'product_id': 'product-1',
          'stock_store_id': 'store-1',
          'product_name_snapshot': 'Sugar',
          'unit_price_snapshot_minor_units': 5000,
          'quantity_text': '1',
          'billing_quantity_milliunits': 1000,
          'line_discount_minor_units': 0,
          'line_total_minor_units': 5000,
        });
        await db.insert('stock_movements', {
          'id': 'movement-1',
          'sale_id': 'sale-1',
          'sale_item_id': 'item-1',
          'operation_id': null,
          'kind': 'SALE_DEDUCTION',
          'store_id': 'store-1',
          'product_id': 'product-1',
          'quantity_milliunits': 1000,
          'occurred_at': now,
          'created_at': now,
          'created_by': 'user-1',
          'cloud_seq': null,
          'status': 'APPLIED',
        });
        await db.insert('inventory_sync_conflicts', {
          'id': 'conflict-1',
          'movement_id': 'movement-1',
          'sale_id': 'sale-1',
          'sale_item_id': 'item-1',
          'kind': 'SALE_DEDUCTION',
          'store_id': 'store-1',
          'product_id': 'product-1',
          'requested_milliunits': 1000,
          'available_milliunits': 5000,
          'reason_code': 'ONLINE_SALE',
          'details': 'Online sale exceeded the local count.',
          'status': 'OPEN',
          'created_at': now,
          'received_at': now,
        });
        await db.insert('inventory_stock_adjustments', {
          'id': 'adjust-1',
          'conflict_id': 'conflict-1',
          'movement_id': 'movement-1',
          'sale_id': 'sale-1',
          'sale_item_id': 'item-1',
          'store_id': 'store-1',
          'product_id': 'product-1',
          'previous_on_hand_milliunits': 5000,
          'counted_on_hand_milliunits': 4000,
          'adjustment_seq': 1,
          'resolution_note': 'Counted 4kg',
          'created_by': 'user-1',
          'created_at': now,
          'received_at': now,
        });

        // Simulate the v31 damage: without a repair, the rename/drop
        // causes the FK in inventory_stock_adjustments to point at the renamed
        // table, and indexes/triggers to be lost. Enforcement is switched off
        // for the reconstruction only: the damaged table references a table
        // that does not exist yet, which is precisely the state being built.
        await db.execute('PRAGMA foreign_keys = OFF');
        await db.execute('DROP INDEX IF EXISTS stock_movements_sale_line_kind');
        await db.execute('DROP INDEX IF EXISTS stock_movements_cloud_seq');
        await db.execute('DROP INDEX IF EXISTS stock_movements_sale_id');
        await db.execute('DROP INDEX IF EXISTS stock_movements_store_product');
        await db.execute('DROP INDEX IF EXISTS stock_operations_store');
        await db.execute('DROP TRIGGER IF EXISTS stock_movements_sale_line_match_insert');
        await db.execute('DROP TRIGGER IF EXISTS stock_movements_restore_requires_deduction');

        // Damage the FK by renaming stock_movements to stock_movements_v28
        // and recreating inventory_stock_adjustments with the wrong FK.
        await db.execute('ALTER TABLE inventory_stock_adjustments RENAME TO inventory_stock_adjustments_damaged');
        await db.execute('''
          CREATE TABLE inventory_stock_adjustments (
            id TEXT PRIMARY KEY,
            conflict_id TEXT NOT NULL UNIQUE,
            movement_id TEXT NOT NULL,
            sale_id TEXT NOT NULL,
            sale_item_id TEXT NOT NULL,
            store_id TEXT NOT NULL,
            product_id TEXT NOT NULL,
            previous_on_hand_milliunits INTEGER NOT NULL CHECK (previous_on_hand_milliunits >= 0),
            counted_on_hand_milliunits INTEGER NOT NULL CHECK (counted_on_hand_milliunits >= 0),
            adjustment_seq INTEGER NOT NULL UNIQUE CHECK (adjustment_seq > 0),
            resolution_note TEXT NOT NULL,
            created_by TEXT NOT NULL,
            created_at TEXT NOT NULL,
            received_at TEXT NOT NULL,
            FOREIGN KEY(conflict_id) REFERENCES inventory_sync_conflicts(id),
            FOREIGN KEY(movement_id) REFERENCES stock_movements_v28(id),
            FOREIGN KEY(sale_id) REFERENCES sales(id),
            FOREIGN KEY(sale_item_id) REFERENCES sale_items(id),
            FOREIGN KEY(store_id) REFERENCES stores(id),
            FOREIGN KEY(product_id) REFERENCES products(id),
            FOREIGN KEY(created_by) REFERENCES users(id)
          )
        ''');
        await db.execute('''
          INSERT INTO inventory_stock_adjustments
          SELECT * FROM inventory_stock_adjustments_damaged
        ''');
        await db.execute('DROP TABLE inventory_stock_adjustments_damaged');
        await db.execute('PRAGMA foreign_keys = ON');

        // Set version to 41 (before v42 repair) and reopen.
        await db.execute('PRAGMA user_version = 41');
        await db.close();

        db = await LocalDatabase.openAt(dbPath);
        final version = await db.rawQuery('PRAGMA user_version');
        expect(version.first.values.first, LocalDatabase.schemaVersion);

        // Verify repair: all indexes and triggers are back.
        final indexes = (await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='index'",
        )).map((row) => row['name'] as String).toSet();
        expect(
          indexes,
          containsAll([
            'stock_movements_sale_line_kind',
            'stock_movements_cloud_seq',
            'stock_movements_sale_id',
            'stock_movements_store_product',
            'stock_operations_store',
          ]),
        );
        final triggers = (await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='trigger'",
        )).map((row) => row['name'] as String).toSet();
        expect(
          triggers,
          containsAll([
            'stock_movements_sale_line_match_insert',
            'stock_movements_restore_requires_deduction',
          ]),
        );

        // Verify the FK is repaired (points at stock_movements, not stock_movements_v28).
        final adjustSql = await db.rawQuery(
          "SELECT sql FROM sqlite_master WHERE type='table' AND name='inventory_stock_adjustments'",
        );
        final adjustTable = adjustSql.isEmpty ? '' : adjustSql.first['sql'] as String? ?? '';
        expect(adjustTable.contains('stock_movements_v28'), isFalse);
        expect(adjustTable.contains('stock_movements(id)'), isTrue);

        // Verify data integrity: foreign_key_check passes.
        final fkCheck = await db.rawQuery('PRAGMA foreign_key_check');
        expect(fkCheck, isEmpty);

        // Verify an adjustment insert still works. conflict_id is UNIQUE, so
        // the new adjustment needs its own conflict row.
        await db.insert('inventory_sync_conflicts', {
          'id': 'conflict-2',
          'movement_id': 'movement-1',
          'sale_id': 'sale-1',
          'sale_item_id': 'item-1',
          'kind': 'SALE_DEDUCTION',
          'store_id': 'store-1',
          'product_id': 'product-1',
          'requested_milliunits': 1000,
          'available_milliunits': 4000,
          'reason_code': 'ONLINE_SALE',
          'details': 'Second conflict for the insert check.',
          'status': 'OPEN',
          'created_at': now,
          'received_at': now,
        });
        await db.insert('inventory_stock_adjustments', {
          'id': 'adjust-2',
          'conflict_id': 'conflict-2',
          'movement_id': 'movement-1',
          'sale_id': 'sale-1',
          'sale_item_id': 'item-1',
          'store_id': 'store-1',
          'product_id': 'product-1',
          'previous_on_hand_milliunits': 4000,
          'counted_on_hand_milliunits': 4000,
          'adjustment_seq': 2,
          'resolution_note': 'No change',
          'created_by': 'user-1',
          'created_at': now,
          'received_at': now,
        });

        // Verify a duplicate sale-line movement is rejected by the trigger.
        await expectLater(
          db.insert('stock_movements', {
            'id': 'movement-2',
            'sale_id': 'sale-1',
            'sale_item_id': 'item-1',
            'operation_id': null,
            'kind': 'SALE_DEDUCTION',
            'store_id': 'store-1',
            'product_id': 'product-1',
            'quantity_milliunits': 500,
            'occurred_at': now,
            'created_at': now,
            'created_by': 'user-1',
            'cloud_seq': null,
            'status': 'APPLIED',
          }),
          throwsA(isA<DatabaseException>()),
        );

        await db.close();
      },
    );

    test('v42 is idempotent — running it twice changes nothing', () async {
      var db = await LocalDatabase.openAt(dbPath);
      await db.execute('PRAGMA user_version = 41');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);
      await db.close();
    });

    test('Healthy v41 database stays healthy through v42', () async {
      var db = await LocalDatabase.openAt(dbPath);
      await db.execute('PRAGMA user_version = 41');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      // Verify all expected objects exist.
      final indexes = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index'",
      )).map((row) => row['name'] as String).toSet();
      expect(
        indexes,
        containsAll([
          'stock_movements_sale_line_kind',
          'stock_movements_cloud_seq',
          'stock_movements_sale_id',
          'stock_movements_store_product',
          'stock_operations_store',
        ]),
      );
      final triggers = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='trigger'",
      )).map((row) => row['name'] as String).toSet();
      expect(
        triggers,
        containsAll([
          'stock_movements_sale_line_match_insert',
          'stock_movements_restore_requires_deduction',
        ]),
      );

      final fkCheck = await db.rawQuery('PRAGMA foreign_key_check');
      expect(fkCheck, isEmpty);

      await db.close();
    });
  });

  group('Schema v43 — outbox backoff columns (SYNC-06)', () {
    test('a v42 outbox gains the columns and keeps its rows', () async {
      var db = await LocalDatabase.openAt(dbPath);
      // Rebuild sync_outbox exactly as v42 shipped it.
      await db.execute('DROP TABLE sync_outbox');
      await db.execute('''
        CREATE TABLE sync_outbox (
          id TEXT PRIMARY KEY,
          entity_type TEXT NOT NULL,
          entity_id TEXT NOT NULL,
          operation TEXT NOT NULL,
          payload TEXT NOT NULL,
          created_at TEXT NOT NULL,
          synced_at TEXT,
          status TEXT NOT NULL DEFAULT 'pending',
          last_error TEXT,
          quarantined_at TEXT
        )
      ''');
      await db.execute(
        'CREATE INDEX sync_outbox_pending ON sync_outbox(synced_at)',
      );
      await db.insert('sync_outbox', {
        'id': 'ob-1',
        'entity_type': 'sale',
        'entity_id': 'sale-1',
        'operation': 'upsert',
        'payload': '{"sale":{"id":"sale-1"}}',
        'created_at': '2026-01-01T09:00:00.000',
      });
      await db.execute('PRAGMA user_version = 42');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);
      final cols = (await db.rawQuery('PRAGMA table_info(sync_outbox)'))
          .map((c) => c['name'])
          .toSet();
      expect(cols, containsAll(['next_attempt_at', 'attempt_count']));
      final indexes = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' "
        "AND tbl_name='sync_outbox'",
      )).map((r) => r['name']).toSet();
      expect(indexes, contains('sync_outbox_next_attempt'));
      final row = (await db.query('sync_outbox')).single;
      expect(row['id'], 'ob-1');
      expect(row['attempt_count'], 0);
      expect(row['next_attempt_at'], isNull);
      expect(await SqfliteSyncOutboxRepository(db).pendingCount(), 1);
      await db.close();
    });

    test('running v43 again changes nothing', () async {
      var db = await LocalDatabase.openAt(dbPath);
      await db.execute('PRAGMA user_version = 42');
      await db.close();
      db = await LocalDatabase.openAt(dbPath);
      final cols = await db.rawQuery('PRAGMA table_info(sync_outbox)');
      expect(cols.where((c) => c['name'] == 'attempt_count'), hasLength(1));
      await db.close();
    });
  });

  group('Schema v44 — void refunds in credit_repayments', () {
    test('a v43 table is rebuilt, keeps its rows and accepts refunds', () async {
      var db = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      await db.insert('users', {
        'id': 'u-1',
        'username': 'owner',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'OWNER',
        'created_at': now,
      });
      await db.insert('pos_customers', {
        'id': 'c-1',
        'name': 'Abebe',
        'created_at': now,
      });
      // Rebuild credit_repayments exactly as v36-v43 shipped it.
      await db.execute('DROP TABLE credit_repayments');
      await db.execute('''
        CREATE TABLE credit_repayments (
          id TEXT PRIMARY KEY,
          customer_id TEXT NOT NULL,
          cash_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (cash_minor_units >= 0),
          bank_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (bank_minor_units >= 0),
          note TEXT,
          shift_id TEXT,
          created_by TEXT NOT NULL,
          created_at TEXT NOT NULL,
          FOREIGN KEY(customer_id) REFERENCES pos_customers(id),
          FOREIGN KEY(shift_id) REFERENCES shifts(id),
          FOREIGN KEY(created_by) REFERENCES users(id),
          CHECK (cash_minor_units + bank_minor_units > 0)
        )
      ''');
      await db.execute(
        'CREATE INDEX credit_repayments_customer_id '
        'ON credit_repayments(customer_id)',
      );
      await db.insert('credit_repayments', {
        'id': 'rep-1',
        'customer_id': 'c-1',
        'cash_minor_units': 700,
        'bank_minor_units': 300,
        'created_by': 'u-1',
        'created_at': now,
      });
      await db.execute('PRAGMA user_version = 43');
      await db.close();

      db = await LocalDatabase.openAt(dbPath);
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);
      final row = (await db.query('credit_repayments')).single;
      expect(row['id'], 'rep-1');
      expect(row['cash_minor_units'], 700);
      expect(row['bank_minor_units'], 300);
      final sql = (await db.rawQuery(
        "SELECT sql FROM sqlite_master WHERE name = 'credit_repayments'",
      )).single['sql'] as String;
      expect(sql.trim(), LocalDatabase.creditRepaymentsDdl.trim());
      final indexes = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='index' "
        "AND tbl_name='credit_repayments'",
      )).map((r) => r['name']).toSet();
      expect(indexes, contains('credit_repayments_customer_id'));
      final leftovers = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE name = 'credit_repayments_v43'",
      );
      expect(leftovers, isEmpty);

      // A refund row is accepted; a negative ordinary collection is not.
      await db.insert('credit_repayments', {
        'id': 'refund:sale-1',
        'customer_id': 'c-1',
        'cash_minor_units': -500,
        'bank_minor_units': 0,
        'created_by': 'u-1',
        'created_at': now,
      });
      await expectLater(
        db.insert('credit_repayments', {
          'id': 'rep-negative',
          'customer_id': 'c-1',
          'cash_minor_units': -500,
          'bank_minor_units': 0,
          'created_by': 'u-1',
          'created_at': now,
        }),
        throwsA(isA<DatabaseException>()),
      );
      final fk = await db.rawQuery('PRAGMA foreign_key_check');
      expect(fk, isEmpty);
      await db.close();
    });

    test('running v44 again changes nothing', () async {
      var db = await LocalDatabase.openAt(dbPath);
      await db.execute('PRAGMA user_version = 43');
      await db.close();
      db = await LocalDatabase.openAt(dbPath);
      final sql = (await db.rawQuery(
        "SELECT sql FROM sqlite_master WHERE name = 'credit_repayments'",
      )).single['sql'] as String;
      expect(sql.trim(), LocalDatabase.creditRepaymentsDdl.trim());
      await db.close();
    });
  });
}
