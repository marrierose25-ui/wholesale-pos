import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show databaseFactoryFfi, sqfliteFfiInit;
import 'package:pos_local_engine/pos_local_engine.dart';

/// Schema v42 repairs databases damaged by the v31 `stock_movements` rebuild.
///
/// The two inputs are genuine files, not reconstructions made by deleting
/// columns from a current database:
///
/// * `v30/` — built from the `_onCreate` of `f74cd12`, the last schema whose
///   `stock_movements` still has the v28 sale-only shape, carrying one sale
///   movement and one `inventory_stock_adjustments` row.
/// * `v31_damaged/` — that same file with the *pre-fix* v31 rebuild applied
///   (see `tool/database_fixtures/build_historical_fixtures.py`), i.e. an
///   install that already went through the buggy upgrade.
void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  const repairedIndexes = <String>[
    'stock_movements_sale_line_kind',
    'stock_movements_cloud_seq',
    'stock_movements_sale_id',
    'stock_movements_store_product',
    'stock_operations_store',
  ];
  const repairedTriggers = <String>[
    'stock_movements_sale_line_match_insert',
    'stock_movements_restore_requires_deduction',
  ];

  for (final fixtureName in <String>['v30', 'v31_damaged']) {
    group('$fixtureName fixture upgraded to v42', () {
      late Directory tempDir;
      late Database db;

      setUp(() async {
        tempDir = await Directory.systemTemp.createTemp('v42_$fixtureName');
        final source = File(
          p.join('test', 'fixtures', 'database', fixtureName, 'wholesale_pos.db'),
        );
        expect(
          source.existsSync(),
          isTrue,
          reason:
              'Run python tool/database_fixtures/build_historical_fixtures.py',
        );
        final copy = File(p.join(tempDir.path, 'wholesale_pos.db'));
        await source.copy(copy.path);
        db = await LocalDatabase.openAt(copy.path);
      });

      tearDown(() async {
        try {
          await db.close();
        } catch (_) {}
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {
          // Windows may hold the handle for a moment.
        }
      });

      test('reaches the current schema version', () async {
        final version = await db.rawQuery('PRAGMA user_version');
        expect(version.first.values.first, LocalDatabase.schemaVersion);
      });

      test('every movement and operation index exists again', () async {
        final indexes = (await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'index'",
        )).map((row) => row['name'] as String).toSet();
        expect(indexes, containsAll(repairedIndexes));
      });

      test('both stock movement triggers exist again', () async {
        final triggers = (await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'trigger'",
        )).map((row) => row['name'] as String).toSet();
        expect(triggers, containsAll(repairedTriggers));
      });

      test('the adjustment foreign key points at stock_movements', () async {
        final sql = await db.rawQuery(
          "SELECT sql FROM sqlite_master WHERE type = 'table' "
          "AND name = 'inventory_stock_adjustments'",
        );
        expect(sql, isNotEmpty);
        final ddl = sql.first['sql'] as String? ?? '';
        expect(ddl, isNot(contains('stock_movements_v28')));
        expect(ddl, contains('REFERENCES stock_movements(id)'));
      });

      test('the temporary table is gone and the ledger survived', () async {
        final temporary = await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE name LIKE 'stock_movements_v28%'",
        );
        expect(temporary, isEmpty);
        final movements = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM stock_movements',
        );
        expect(movements.first['c'], 1);
        final adjustments = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM inventory_stock_adjustments',
        );
        expect(adjustments.first['c'], 1);
      });

      test('foreign_key_check is clean', () async {
        expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      });

      test('a new adjustment row can be inserted', () async {
        // A second conflict is needed: conflict_id is UNIQUE per adjustment.
        await db.insert('inventory_sync_conflicts', {
          'id': 'ISC-2',
          'movement_id': 'SM-1',
          'sale_id': 'SALE-1',
          'sale_item_id': 'ITEM-1',
          'kind': 'SALE_DEDUCTION',
          'store_id': 'ST-main',
          'product_id': 'P-sugar',
          'requested_milliunits': 1000,
          'available_milliunits': 0,
          'reason_code': 'INSUFFICIENT_STOCK',
          'details': 'Second count.',
          'status': 'OPEN',
          'created_at': '2024-02-01T11:00:00.000Z',
          'received_at': '2024-02-01T11:00:00.000Z',
        });
        await db.insert('inventory_stock_adjustments', {
          'id': 'ISA-2',
          'conflict_id': 'ISC-2',
          'movement_id': 'SM-1',
          'sale_id': 'SALE-1',
          'sale_item_id': 'ITEM-1',
          'store_id': 'ST-main',
          'product_id': 'P-sugar',
          'previous_on_hand_milliunits': 0,
          'counted_on_hand_milliunits': 0,
          'adjustment_seq': 2,
          'resolution_note': 'No further change.',
          'created_by': 'U-owner',
          'created_at': '2024-02-01T11:00:00.000Z',
          'received_at': '2024-02-01T11:00:00.000Z',
        });
        final rows = await db.rawQuery(
          "SELECT COUNT(*) AS c FROM inventory_stock_adjustments "
          "WHERE id = 'ISA-2'",
        );
        expect(rows.first['c'], 1);
      });

      test('a duplicate sale-line movement is rejected', () async {
        await expectLater(
          db.insert('stock_movements', {
            'id': 'SM-2',
            'sale_id': 'SALE-1',
            'sale_item_id': 'ITEM-1',
            'kind': 'SALE_DEDUCTION',
            'store_id': 'ST-main',
            'product_id': 'P-sugar',
            'quantity_milliunits': 1000,
            'occurred_at': '2024-02-01T09:05:00.000Z',
            'created_at': '2024-02-01T09:05:00.000Z',
            'created_by': 'U-owner',
            'status': 'APPLIED',
          }),
          throwsA(isA<DatabaseException>()),
        );
      });
    });
  }

  test(
    'a healthy database is untouched: fresh install and a healthy v41 upgrade '
    'produce an identical sqlite_master',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('v42_healthy');
      final path = p.join(tempDir.path, 'healthy.db');
      try {
        var db = await LocalDatabase.openAt(path);
        final fresh = await _master(db);
        final freshIndexes = await _objects(db);
        await db.close();

        // Stamp the healthy file back to v41: reopening runs the v42 step on
        // a database that is already correct, which must be a no-op.
        db = await LocalDatabase.openAt(path);
        await db.execute('PRAGMA user_version = 41');
        await db.close();

        db = await LocalDatabase.openAt(path);
        final upgraded = await _master(db);
        final upgradedIndexes = await _objects(db);
        await db.close();

        expect(upgraded, equals(fresh));
        expect(upgradedIndexes, equals(freshIndexes));
      } finally {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {}
      }
    },
  );
}

Future<List<Map<String, Object?>>> _master(Database db) => db.rawQuery(
  "SELECT type, name, tbl_name, sql FROM sqlite_master "
  "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
);

Future<Set<String>> _objects(Database db) async {
  final rows = await db.rawQuery(
    "SELECT type, name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'",
  );
  return rows.map((row) => '${row['type']}:${row['name']}').toSet();
}
