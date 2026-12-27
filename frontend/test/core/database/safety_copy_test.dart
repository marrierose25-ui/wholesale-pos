import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show databaseFactoryFfi, sqfliteFfiInit;
import 'package:pos_local_engine/pos_local_engine.dart';

/// [LocalDatabase.openAt] copies the database aside whenever its version is not
/// the one of this app, and only then.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late String dbPath;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('pos_backup_test');
    dbPath = '${temp.path}/till.db';
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  String backupPath() => '$dbPath${LocalDatabase.backupSuffix}';

  test('a fresh install writes no backup', () async {
    final db = await LocalDatabase.openAt(dbPath);
    expect(await db.getVersion(), LocalDatabase.schemaVersion);
    await db.close();

    expect(await File(backupPath()).exists(), isFalse);
  });

  test('reopening a current database leaves an earlier copy alone', () async {
    await (await LocalDatabase.openAt(dbPath)).close();
    await File(backupPath()).writeAsString('the good copy');
    for (var day = 0; day < 2; day++) {
      await (await LocalDatabase.openAt(dbPath)).close();
    }
    expect(await File(backupPath()).readAsString(), 'the good copy');
  });

  test(
    'a database newer than this build is refused, not stamped down',
    () async {
      // A till that last ran a newer build (or a beta that touched the file).
      final db = await LocalDatabase.openAt(dbPath);
      await db.insert('users', {
        'id': 'u-newer',
        'username': 'newer',
        'password_hash': 'hash',
        'salt': 'salt',
        'role': 'OWNER',
        'is_active': 1,
        'created_at': '2026-11-23T08:00:00.000Z',
      });
      await db.execute(
        'PRAGMA user_version = ${LocalDatabase.schemaVersion + 1}',
      );
      await db.close();

      final before = await File(dbPath).readAsBytes();

      await expectLater(
        LocalDatabase.openAt(dbPath),
        throwsA(isA<UnsupportedDatabaseVersionException>()),
      );

      // The version was never rewritten and the rows are all still there.
      sqfliteFfiInit();
      final check = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(readOnly: true),
      );
      try {
        expect(
          (await check.rawQuery('PRAGMA user_version')).first.values.first,
          LocalDatabase.schemaVersion + 1,
        );
        expect((await check.query('users')).single['id'], 'u-newer');
      } finally {
        await check.close();
      }

      // The safety copy still preserves the newer file's bytes.
      expect(await File(backupPath()).readAsBytes(), before);
    },
  );
}
