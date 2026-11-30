import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Regression: upgrading a v28-v30 database (sale-only `stock_movements`
/// shape, no `operation_id`) to the stock-operations schema must succeed.
/// The generalized movement table references `stock_operations`, so the
/// parent table has to exist before the rebuild copies rows — with
/// foreign_keys=ON the copy used to fail with "no such table".
void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    sqfliteFfiInit();
    tempDir = await Directory.systemTemp.createTemp('stockops_mig_');
    dbPath = p.join(tempDir.path, 'legacy.db');

    // Build a minimal v30-shaped database: only the tables the v31/v32
    // upgrade blocks touch, with stock_movements in its pre-v31 shape.
    final legacy = await databaseFactoryFfi.openDatabase(dbPath);
    await legacy.execute('PRAGMA foreign_keys = ON');
    await legacy.execute('''
      CREATE TABLE users (
        id TEXT PRIMARY KEY,
        username TEXT UNIQUE NOT NULL,
        password_hash TEXT NOT NULL,
        salt TEXT NOT NULL,
        role TEXT NOT NULL,
        is_active INTEGER NOT NULL DEFAULT 1,
        permissions TEXT NOT NULL DEFAULT '[]',
        is_demo INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL
      )
    ''');
    await legacy.execute('''
      CREATE TABLE products (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        code TEXT UNIQUE NOT NULL,
        unit TEXT NOT NULL,
        selling_price_minor_units INTEGER NOT NULL,
        bought_price_minor_units INTEGER NOT NULL DEFAULT 0,
        is_active INTEGER NOT NULL DEFAULT 1,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await legacy.execute('''
      CREATE TABLE stores (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');
    await legacy.execute('''
      CREATE TABLE sales (
        id TEXT PRIMARY KEY,
        receipt_number TEXT UNIQUE NOT NULL,
        cashier_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        shift_id TEXT NOT NULL,
        payment_method TEXT NOT NULL DEFAULT 'CASH',
        subtotal_minor_units INTEGER NOT NULL,
        discount_minor_units INTEGER NOT NULL,
        total_minor_units INTEGER NOT NULL,
        amount_paid_minor_units INTEGER NOT NULL,
        change_minor_units INTEGER NOT NULL,
        status TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await legacy.execute('''
      CREATE TABLE sale_items (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        stock_store_id TEXT,
        product_name_snapshot TEXT NOT NULL,
        unit_price_snapshot_minor_units INTEGER NOT NULL,
        quantity_text TEXT NOT NULL,
        billing_quantity_milliunits INTEGER,
        line_discount_minor_units INTEGER NOT NULL DEFAULT 0,
        line_total_minor_units INTEGER NOT NULL,
        notes TEXT
      )
    ''');
    await legacy.execute('''
      CREATE TABLE store_inventory (
        id TEXT PRIMARY KEY,
        store_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        on_hand_milliunits INTEGER NOT NULL DEFAULT 0,
        reorder_milliunits INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');
    // The v28-v30 movement shape: sale references NOT NULL-able, two kinds,
    // no operation_id column.
    await legacy.execute('''
      CREATE TABLE stock_movements (
        id TEXT PRIMARY KEY,
        sale_id TEXT,
        sale_item_id TEXT,
        kind TEXT NOT NULL CHECK (kind IN
          ('SALE_DEDUCTION', 'VOID_RESTORATION')),
        store_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
        occurred_at TEXT NOT NULL,
        created_at TEXT NOT NULL,
        created_by TEXT,
        cloud_seq INTEGER,
        status TEXT NOT NULL DEFAULT 'PENDING'
          CHECK (status IN ('PENDING', 'APPLIED', 'REJECTED'))
      )
    ''');
    final now = DateTime.now().toUtc().toIso8601String();
    await legacy.insert('users', {
      'id': 'u1',
      'username': '0900000001',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await legacy.insert('products', {
      'id': 'p1',
      'name': 'Rice',
      'code': 'RICE',
      'unit': 'bag',
      'selling_price_minor_units': 1000,
      'created_at': now,
      'updated_at': now,
    });
    await legacy.insert('stores', {
      'id': 's1',
      'name': 'Main',
      'created_at': now,
      'updated_at': now,
    });
    await legacy.insert('sales', {
      'id': 'sale1',
      'receipt_number': 'REC-1',
      'cashier_id': 'u1',
      'device_id': 'd1',
      'shift_id': 'sh1',
      'payment_method': 'CASH',
      'subtotal_minor_units': 1000,
      'discount_minor_units': 0,
      'total_minor_units': 1000,
      'amount_paid_minor_units': 1000,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });
    await legacy.insert('sale_items', {
      'id': 'item1',
      'sale_id': 'sale1',
      'product_id': 'p1',
      'stock_store_id': 's1',
      'product_name_snapshot': 'Rice',
      'unit_price_snapshot_minor_units': 1000,
      'quantity_text': '1',
      'billing_quantity_milliunits': 1000,
      'line_total_minor_units': 1000,
    });
    await legacy.insert('stock_movements', {
      'id': 'mv1',
      'sale_id': 'sale1',
      'sale_item_id': 'item1',
      'kind': 'SALE_DEDUCTION',
      'store_id': 's1',
      'product_id': 'p1',
      'quantity_milliunits': 1000,
      'occurred_at': now,
      'created_at': now,
      'created_by': 'u1',
    });
    await legacy.execute('PRAGMA user_version = 30');
    await legacy.close();
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('v30 -> v32 upgrade rebuilds movements with stock_operations present',
      () async {
    final db = await LocalDatabase.openAt(dbPath);
    try {
      final version = await db.rawQuery('PRAGMA user_version');
      expect(version.first.values.first, LocalDatabase.schemaVersion);

      final ops = await db.query('stock_operations');
      expect(ops, isA<List>());

      final movements = await db.query('stock_movements');
      expect(movements, hasLength(1));
      expect(movements.single['id'], 'mv1');
      expect(movements.single['operation_id'], isNull);
      expect(movements.single['kind'], 'SALE_DEDUCTION');

      final fk = await db.rawQuery('PRAGMA foreign_key_check');
      expect(fk, isEmpty);
    } finally {
      await db.close();
    }
  });
}
