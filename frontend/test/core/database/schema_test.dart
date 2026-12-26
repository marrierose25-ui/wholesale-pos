import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

/// `schema_v<version>.json` holds every table, index and trigger of a new
/// database. Devices in the shop already have that schema, so a change to it
/// needs a new `schemaVersion` with an upgrade step, never an edit of the old
/// one. Then write the file for the new version:
/// `UPDATE_SCHEMA=1 flutter test test/core/database/schema_test.dart`
void main() {
  test('a new database is exactly what this version promises', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    final now = {
      for (final row in await db.rawQuery(
        "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL "
        "AND name NOT LIKE 'sqlite_%' ORDER BY type, name",
      ))
        '${row['type']} ${row['name']}': '${row['sql']}'
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim(),
    };
    final file = File(
      'test/core/database/schema_v${LocalDatabase.schemaVersion}.json',
    );
    if (Platform.environment['UPDATE_SCHEMA'] == '1') {
      file.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(now)}\n',
      );
    }
    expect(now, jsonDecode(file.readAsStringSync()));
    expect(now.keys.where((k) => k.startsWith('table ')), hasLength(54));
  });
}
