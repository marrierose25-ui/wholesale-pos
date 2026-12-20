import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('shop_profile_test_');
    dbPath = p.join(tempDir.path, 'test.db');
  });

  tearDown(() async {
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows can hold the SQLite handle briefly.
    }
  });

  test('v48 fixture upgrades to v49 with the shop_profile table', () async {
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
    await db.insert('products', {
      'id': 'p-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 100,
      'bought_price_minor_units': 0,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });

    // Simulate the v48 on-disk shape: no shop_profile table, version 48.
    await db.execute('DROP TABLE IF EXISTS shop_profile');
    await db.execute('PRAGMA user_version = 48');
    await db.close();

    db = await LocalDatabase.openAt(dbPath);
    expect(
      (await db.rawQuery('PRAGMA user_version')).first.values.first,
      LocalDatabase.schemaVersion,
    );
    expect(LocalDatabase.schemaVersion, 51); // Round 4: E2
    // Pre-existing rows survive the upgrade.
    expect((await db.query('products')).single['id'], 'p-1');

    final cols = (await db.rawQuery('PRAGMA table_info(shop_profile)'))
        .map((c) => c['name'] as String)
        .toSet();
    expect(
      cols,
      containsAll(<String>[
        'id',
        'name',
        'phone',
        'address',
        'tin',
        'footer_note',
        'logo_base64',
        'updated_at',
        'updated_by',
      ]),
    );

    await db.insert('shop_profile', {
      'id': 'shop',
      'name': 'Abebe Shop',
      'updated_at': now,
      'updated_by': 'u-1',
    });
    await expectLater(
      db.insert('shop_profile', {
        'id': 'other',
        'name': 'Nope',
        'updated_at': now,
      }),
      throwsA(isA<DatabaseException>()),
    );
    await db.close();
  });

  test('fresh install creates the same v49 shop_profile table', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    expect(
      (await db.rawQuery('PRAGMA user_version')).first.values.first,
      LocalDatabase.schemaVersion,
    );
    final rows = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'shop_profile'",
    );
    expect(rows, hasLength(1));
  });
}
