import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';


/// Round 5 A6: customer tiles add up — voided credit sales do not count as
/// borrowed and the check line matches Still owes.
void main() {
  late Database db;
  late SqfliteCreditRepository credit;
  setUp(() async {
    db = await LocalDatabase.openInMemory();
    credit = SqfliteCreditRepository(db);
  });

  tearDown(() async => db.close());

  test('new customers get consecutive numbers; upgrade fills NULL numbers', () async {
    await credit.saveCustomer(
      PosCustomer(id: 'nc-1', name: 'First', createdAt: DateTime.now()),
    );
    await credit.saveCustomer(
      PosCustomer(id: 'nc-2', name: 'Second', createdAt: DateTime.now()),
    );
    final rows = await db.query(
      'pos_customers',
      where: "id IN ('nc-1', 'nc-2')",
      orderBy: 'id ASC',
    );
    expect(rows[0]['customer_no'], isNotNull);
    final first = rows[0]['customer_no'] as int;
    expect(rows[1]['customer_no'], first + 1);

    // Upgrade path: a v51 database with NULL customer numbers gets them
    // assigned, walk-in first.
    final dir = await Directory.systemTemp.createTemp('round5_cust_no_');
    try {
      final path = p.join(dir.path, 'upgrade.db');
      final fresh = await LocalDatabase.openAt(path);
      // Fresh v52 seeds Berari ('walk-in') with customer_no 1.
      await fresh.insert('pos_customers', {
        'id': 'z-old',
        'name': 'Older',
        'created_at': '2026-01-02T00:00:00.000',
      });
      await fresh.insert('pos_customers', {
        'id': 'a-new',
        'name': 'Newer',
        'created_at': '2026-01-03T00:00:00.000',
      });
      await fresh.rawUpdate('PRAGMA user_version = 51');
      await fresh.close();
      final upgraded = await LocalDatabase.openAt(path);
      final after = await upgraded.query(
        'pos_customers',
        columns: ['id', 'customer_no'],
        where: "id IN ('walk-in', 'z-old', 'a-new')",
      );
      await upgraded.close();
      final byId = {
        for (final r in after) r['id'] as String: r['customer_no'] as int,
      };
      expect(byId['walk-in'], 1);
      expect(byId['z-old'], 3);
      expect(byId['a-new'], 4);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
