import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Native-platform verification: exercises the REAL sqflite plugin
/// (not sqflite_common_ffi) on Android — factory selection, making the
/// database and refusing one from a newer version on device SQLite.
///
/// Run: flutter test integration_test -d DEVICE
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory workDir;
  late String dbPath;

  setUpAll(() async {
    final support = await getApplicationSupportDirectory();
    workDir = await Directory(
      p.join(support.path, 'database_it'),
    ).create(recursive: true);
    dbPath = p.join(workDir.path, LocalDatabase.databaseName);
  });

  tearDownAll(() async {
    try {
      await workDir.delete(recursive: true);
    } catch (_) {}
  });

  test('a new database is made and opens again', () async {
    final db = await LocalDatabase.openAt(dbPath);
    try {
      expect(await db.getVersion(), LocalDatabase.schemaVersion);
      expect(
        (await db.rawQuery('PRAGMA integrity_check')).first.values.first,
        'ok',
      );
      expect(await db.query('pos_customers'), isNotEmpty);
    } finally {
      await db.close();
    }
    final again = await LocalDatabase.openAt(dbPath);
    await again.close();
  });

  test('a newer-version database is refused on device', () async {
    final db = await LocalDatabase.openAt(dbPath);
    await db.execute(
      'PRAGMA user_version = ${LocalDatabase.schemaVersion + 1}',
    );
    await db.close();

    await expectLater(
      LocalDatabase.openAt(dbPath),
      throwsA(isA<UnsupportedDatabaseVersionException>()),
    );

    final check = await openDatabase(
      dbPath,
      options: OpenDatabaseOptions(readOnly: true),
    );
    try {
      expect(
        (await check.rawQuery('PRAGMA user_version')).first.values.first,
        LocalDatabase.schemaVersion + 1,
      );
      expect(await check.query('pos_customers'), isNotEmpty);
    } finally {
      await check.close();
    }
  });
}
