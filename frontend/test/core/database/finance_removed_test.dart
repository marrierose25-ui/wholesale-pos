import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform {
  final String documentsPath;
  _FakePathProvider(this.documentsPath);

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    PathProviderPlatform.instance = _FakePathProvider(
      Directory.systemTemp.path,
    );
  });

  test('v50 finance data is dropped by the v51 upgrade', () async {
    final dir = await Directory.systemTemp.createTemp('fin_removed_');
    final path = p.join(dir.path, 'old.db');
    final now = DateTime.now().toIso8601String();
    var db = await LocalDatabase.openAt(path);
    await db.execute('PRAGMA user_version = 50');
    await db.execute('''
      CREATE TABLE finance_categories (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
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
        payment_method TEXT,
        deleted_by TEXT,
        FOREIGN KEY(category_id) REFERENCES finance_categories(id)
      )
    ''');
    await db.execute(
      'ALTER TABLE cash_movements ADD COLUMN source_finance_entry_id TEXT',
    );
    await db.insert('finance_categories', {
      'id': 'cat-1',
      'name': 'Transport',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('finance_entries', {
      'id': 'entry-1',
      'category_id': 'cat-1',
      'source': 'Supplier',
      'amount_minor_units': 5000,
      'status': 'PENDING',
      'entry_date': now,
      'created_at': now,
      'created_by': 'owner-1',
      'updated_at': now,
    });
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'owner-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('cash_movements', {
      'id': 'mv-1',
      'shift_id': 'shift-1',
      'user_id': 'owner-1',
      'type': 'WITHDRAWAL',
      'amount_minor_units': 5000,
      'reason': 'Paid',
      'created_at': now,
      'source_finance_entry_id': 'entry-1',
    });
    await db.insert('sync_outbox', {
      'id': 'ob-1',
      'entity_type': 'finance_category',
      'entity_id': 'cat-1',
      'payload': '{}',
      'operation': 'UPSERT',
      'created_at': now,
    });
    await db.insert('sync_outbox', {
      'id': 'ob-2',
      'entity_type': 'finance_entry',
      'entity_id': 'entry-1',
      'payload': '{}',
      'operation': 'UPSERT',
      'created_at': now,
    });
    await db.close();

    db = await LocalDatabase.openAt(path);
    final version = (await db.rawQuery('PRAGMA user_version')).first.values.first;
    expect(version, LocalDatabase.schemaVersion);
    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();
    expect(tables, isNot(contains('finance_categories')));
    expect(tables, isNot(contains('finance_entries')));
    expect(
      await db.query(
        'sync_outbox',
        where: "entity_type LIKE 'finance%'",
      ),
      isEmpty,
    );
    final movement = (await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: ['mv-1'],
    )).single;
    expect(movement['amount_minor_units'], 5000);
    final columns = (await db.rawQuery('PRAGMA table_info(cash_movements)'))
        .map((row) => row['name'] as String)
        .toSet();
    expect(columns, isNot(contains('source_finance_entry_id')));
    await db.close();
    await dir.delete(recursive: true);
  });

  test('an old backup with finance keys imports and stays finance-free', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    final backup = <String, dynamic>{
      'exported_at': now,
      'version': 6,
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
      'products': <dynamic>[],
      'sales': <dynamic>[],
      'sale_items': <dynamic>[],
      'shifts': <dynamic>[],
      'cash_movements': <dynamic>[],
      'audit_logs': <dynamic>[],
      'devices': [
        {'id': 'device-1', 'name': 'PC', 'platform': 'Windows'},
      ],
      'counters': <dynamic>[],
      'settings': <dynamic>[],
      'finance_categories': [
        {
          'id': 'cat-1',
          'name': 'Transport',
          'created_at': now,
          'updated_at': now,
        },
      ],
      'finance_entries': <dynamic>[],
    };
    final dir = await Directory.systemTemp.createTemp('fin_import_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'backup.json'));
    await file.writeAsString(jsonEncode(backup));

    await DataImporter.importFromJson(
      db,
      file.path,
      requestingUserId: 'owner-1',
    );

    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();
    expect(tables, isNot(contains('finance_categories')));
    expect(tables, isNot(contains('finance_entries')));
  });
}
