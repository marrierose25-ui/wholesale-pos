import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pos_local_engine/pos_local_engine.dart';

void main() {
  test('Database initializes and creates all required tables', () async {
    final db = await LocalDatabase.openInMemory();

    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'android_%'",
    );

    final tableNames = tables.map((t) => t['name'] as String).toList();

    expect(tableNames, contains('users'));
    expect(tableNames, contains('products'));
    expect(tableNames, contains('sales'));
    expect(tableNames, contains('sale_items'));
    expect(tableNames, contains('audit_logs'));
    expect(tableNames, contains('devices'));

    await db.close();
  });

  test('Registers and reuses a generated device ID', () async {
    final db = await LocalDatabase.openInMemory();
    final first = await LocalDatabase.registerCurrentDevice(db);
    final second = await LocalDatabase.registerCurrentDevice(db);
    expect(first, isNot('device-1'));
    expect(second, first);
    await db.close();
  });

  test('Registers the kept device ID again after a restore', () async {
    final dir = await Directory.systemTemp.createTemp('device_id_');
    addTearDown(() => dir.delete(recursive: true));
    final db = await LocalDatabase.openAt(
      p.join(dir.path, LocalDatabase.databaseName),
    );
    addTearDown(db.close);
    final id = await LocalDatabase.registerCurrentDevice(db);
    expect(
      File(p.join(dir.path, LocalDatabase.deviceIdFileName)).existsSync(),
      isTrue,
    );
    await db.delete('devices');
    expect(await LocalDatabase.registerCurrentDevice(db), id);
    expect((await db.query('devices')).single['id'], id);
  });
}
