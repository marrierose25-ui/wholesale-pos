import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Round 3 (schema v50) migration guard. The database is downgraded to the
/// v49 shape on purpose, then reopened through the real [LocalDatabase]
/// upgrade chain: every v50 addition must appear, and no existing row may
/// change.
void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('round3_v49_');
    dbPath = '${tempDir.path}/wholesale_pos.db';
  });

  tearDown(() async {
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  test('v49 upgrades to v50 with the Round 3 additions', () async {
    var db = await LocalDatabase.openAt(dbPath);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('products', {
      'id': 'p1',
      'name': 'Sugar',
      'code': 'SUG',
      'unit': 'Karton',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.close();

    // Rewind the file to the v49 shape.
    db = await databaseFactoryFfi.openDatabase(dbPath);
    await db.execute(
      'ALTER TABLE products DROP COLUMN workers_price_minor_units',
    );
    await db.execute('ALTER TABLE bulk_orders DROP COLUMN paid_step_at');
    await db.execute('ALTER TABLE bulk_orders DROP COLUMN paid_step_by');
    await db.execute('ALTER TABLE cash_movements DROP COLUMN void_status');
    await db.execute('ALTER TABLE cash_movements DROP COLUMN void_reason');
    await db.execute(
      'ALTER TABLE cash_movements DROP COLUMN void_requested_by',
    );
    await db.execute(
      'ALTER TABLE cash_movements DROP COLUMN void_requested_at',
    );
    await db.execute('ALTER TABLE cash_movements DROP COLUMN voided_by');
    await db.execute('ALTER TABLE cash_movements DROP COLUMN voided_at');
    await db.execute('ALTER TABLE sales DROP COLUMN edited_at');
    await db.execute('ALTER TABLE sales DROP COLUMN edit_count');
    await db.execute('DROP TABLE IF EXISTS sale_revisions');
    await db.execute('DROP TABLE IF EXISTS sale_payment_changes');
    await db.execute('PRAGMA user_version = 49');
    await db.close();

    // Reopen through the real upgrade chain.
    db = await LocalDatabase.openAt(dbPath);
    final version = (await db.rawQuery('PRAGMA user_version'))
        .first
        .values
        .first;
    expect(version, LocalDatabase.schemaVersion);
    expect(LocalDatabase.schemaVersion, 51); // Round 4: E2

    Future<void> expectColumn(String table, String column) async {
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      expect(
        cols.map((c) => c['name']),
        contains(column),
        reason: '$table.$column must exist after the v49 upgrade',
      );
    }

    await expectColumn('products', 'workers_price_minor_units');
    await expectColumn('bulk_orders', 'paid_step_at');
    await expectColumn('bulk_orders', 'paid_step_by');
    await expectColumn('cash_movements', 'void_status');
    await expectColumn('cash_movements', 'void_reason');
    await expectColumn('sales', 'edited_at');
    await expectColumn('sales', 'edit_count');

    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    final names = tables.map((t) => t['name']).toList();
    expect(names, contains('sale_revisions'));
    expect(names, contains('sale_payment_changes'));

    // Existing rows survive with their values.
    final product = await db.query(
      'products',
      where: 'id = ?',
      whereArgs: ['p1'],
    );
    expect(product.first['name'], 'Sugar');
    expect(product.first['workers_price_minor_units'], 0);
    await db.close();
  });
}
