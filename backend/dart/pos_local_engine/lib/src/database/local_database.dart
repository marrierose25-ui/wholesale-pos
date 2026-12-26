import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite_common/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';

/// Thrown when the on-disk database carries a `user_version` newer than
/// [LocalDatabase.schemaVersion] — it was last written by a newer build of
/// the app (for example after a rollback to an older installer).
///
/// The open is refused inside sqflite's version transaction, before
/// `user_version` is rewritten, so the file, its tables, indexes, triggers and
/// rows are left byte-for-byte intact. There is no automatic repair: an older
/// build cannot know what the newer schema means, and guessing is how data
/// gets destroyed.
class UnsupportedDatabaseVersionException implements Exception {
  const UnsupportedDatabaseVersionException({
    required this.foundVersion,
    required this.supportedVersion,
  });

  /// The `PRAGMA user_version` found on disk.
  final int foundVersion;

  /// The newest schema this build knows how to migrate.
  final int supportedVersion;

  @override
  String toString() {
    return 'This database was created by a newer version of Wholesale POS '
        '(schema v$foundVersion); this build only supports up to schema '
        'v$supportedVersion. The app will not open it rather than risk '
        'damaging your data. Install the newer version of the app (or restore '
        'the previous installation), then open the database again. The file '
        'was not modified.';
  }
}

class LocalDatabase {
  static const String databaseName = 'wholesale_pos.db';
  static const int schemaVersion = 54;
  static const String deviceIdFileName = 'device_id.txt';
  static const String themeSettingKey = 'theme_mode';

  /// Suffix of the safety copy taken before a schema change. See
  /// [_backupBeforeSchemaChange].
  static const String backupSuffix = '.bak';

  LocalDatabase._();

  /// Selects the SQLite factory for the current platform. Called by
  /// [openAt]/[openInMemory] and by the Flutter-side `openApplicationDatabase`.
  static void configureFactoryForPlatform() {
    // On desktop (and in `flutter test`, which runs on the host VM) use the
    // pure-Dart FFI engine. On Android the native sqflite plugin is already
    // the default factory, so nothing is overridden there.
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      ffi.sqfliteFfiInit();
      databaseFactory = ffi.databaseFactoryFfi;
    }
  }

  /// Opens a database at an explicit path. Used by tests that need to exercise
  /// migrations against a real file.
  static Future<Database> openAt(String path) async {
    configureFactoryForPlatform();
    return _openAt(path);
  }

  static Future<Database> openInMemory() async {
    configureFactoryForPlatform();
    return databaseFactory.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onConfigure: (db) async => await db.execute('PRAGMA foreign_keys = ON'),
        onCreate: _onCreate,
        onUpgrade: _onUpgrade,
        onDowngrade: _onDowngrade,
      ),
    );
  }

  static Future<Database> _openAt(String path) {
    return databaseFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          // `onConfigure` is the last moment before sqflite reads `user_version`
          // and starts writing, so the copy taken here is the pre-migration
          // file, byte for byte.
          await _backupBeforeSchemaChange(db);
        },
        onCreate: _onCreate,
        onUpgrade: _onUpgrade,
        onDowngrade: _onDowngrade,
      ),
    );
  }

  /// Refuses to open a database written by a newer build.
  ///
  /// sqflite calls this inside the version transaction, before it stamps
  /// `user_version` with this build's version. Throwing rolls the transaction
  /// back, so the on-disk version — and everything else in the file — is
  /// preserved exactly. Without this callback sqflite would silently rewrite
  /// `user_version` to the lower number while leaving the newer schema in
  /// place, and every later open by the newer build would see a database it
  /// no longer recognises.
  static Future<void> _onDowngrade(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    throw UnsupportedDatabaseVersionException(
      foundVersion: oldVersion,
      supportedVersion: newVersion,
    );
  }

  /// Copies the on-disk database to `<path>.bak` when this build is about to
  /// change its schema version.
  ///
  /// `onUpgrade` runs inside one SQLite transaction, so a migration that throws
  /// rolls back and the file is left as it was. What that does NOT protect
  /// against is a migration that completes and is simply wrong — a rebuild that
  /// copies a table and drops a column it did not mean to, which is the failure
  /// mode every past schema bug in this project has had. By then the damage is
  /// committed and the only copy of the shop's real ledger is the `.bak` this
  /// made first, and renaming it back over `wholesale_pos.db` is the whole
  /// recovery procedure.
  ///
  /// Three deliberate details:
  ///   * A brand-new file (`user_version == 0`) is skipped: there is nothing in
  ///     it to save, and `onCreate` is not a migration.
  ///   * An already-current file is skipped, so a bad migration that DID land
  ///     cannot overwrite last week's good backup on the next launch.
  ///   * A file NEWER than this build is backed up too. `_onDowngrade` then
  ///     refuses the open, so the copy is the only write-adjacent artefact:
  ///     it preserves the newer file's bytes before the shop rolls a till back
  ///     to an older installer and wonders where the data went.
  ///
  /// A failed backup does NOT stop the open. A till that cannot write its
  /// backup still has to trade; refusing to start turns a disk problem into a
  /// closed shop. The failure is logged, and logged loudly, because it means
  /// this run has no safety copy.
  static Future<void> _backupBeforeSchemaChange(Database db) async {
    final path = db.path;
    if (path == inMemoryDatabasePath) return;

    final int onDisk;
    try {
      onDisk = await db.getVersion();
    } catch (e) {
      AppLogger.warn(
        'MIGRATION BACKUP SKIPPED: could not read the schema '
        'version of $path: $e',
      );
      return;
    }
    if (onDisk == 0 || onDisk == schemaVersion) return;

    try {
      final file = File(path);
      if (!await file.exists()) return;
      // The database has no `-wal`/`-shm` sidecars to worry about: this project
      // never sets `journal_mode = WAL`, so SQLite is in rollback-journal mode,
      // where the main file is only amended once a transaction has committed
      // and its journal is gone. This process holds the only handle and has run
      // no write yet, so a plain copy is a consistent snapshot.
      await file.copy('$path$backupSuffix');
      AppLogger.info(
        'MIGRATION BACKUP: schema v$onDisk -> v$schemaVersion, '
        'pre-change copy at $path$backupSuffix',
      );
    } catch (e) {
      AppLogger.warn(
        'MIGRATION BACKUP FAILED for v$onDisk -> v$schemaVersion: '
        '$e — the migration will run with NO safety copy of this file.',
      );
    }
  }

  /// Ensures at most one OPEN shift. Older data may contain >1 if a
  /// historical close bug left rows stuck; auto-close all but the newest.
  static Future<void> _closeDuplicateOpenShifts(Database db) async {
    final rows = await db.rawQuery(
      "SELECT id, opened_at FROM shifts WHERE status = 'OPEN' ORDER BY opened_at ASC",
    );
    if (rows.length <= 1) return;
    final now = DateTime.now().toUtc().toIso8601String();
    for (var i = 0; i < rows.length - 1; i++) {
      final id = rows[i]['id'] as String;
      AppLogger.warn('MIGRATION: auto-closing stale duplicate open shift $id');
      await db.update(
        'shifts',
        {'status': 'CLOSED', 'closed_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
    }
  }

  /// Returns the stable ID of this installation. The ID is persisted next to
  /// the database so a restored backup can safely add the row back instead of
  /// attaching new sales to another machine's device record.
  static Future<String> registerCurrentDevice(Database db) async {
    if (db.path == inMemoryDatabasePath) {
      final existing = await db.query('devices', orderBy: 'rowid', limit: 1);
      if (existing.isNotEmpty) return existing.first['id']! as String;
      final id = const Uuid().v4();
      await _insertDeviceIfMissing(db, id);
      return id;
    }

    final stateFile = File(p.join(p.dirname(db.path), deviceIdFileName));
    String? id;
    try {
      if (await stateFile.exists()) {
        final saved = (await stateFile.readAsString()).trim();
        if (saved.isNotEmpty) id = saved;
      }
    } catch (_) {
      id = null;
    }
    if (id == null) {
      id = const Uuid().v4();
      await stateFile.writeAsString(id, flush: true);
    }
    await _insertDeviceIfMissing(db, id);
    return id;
  }

  static Future<void> _insertDeviceIfMissing(Database db, String id) async {
    final existing = await db.query(
      'devices',
      columns: ['id'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (existing.isNotEmpty) return;
    await db.insert('devices', {
      'id': id,
      'name': '${Platform.localHostname} Register',
      'platform': Platform.operatingSystem,
    });
  }

  static Future<String?> getSetting(Database db, String key) async {
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  static Future<void> setSetting(Database db, String key, String value) async {
    await db.insert('settings', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// Test-only hook invoked inside the upgrade transaction at named
  /// checkpoints (`start`, `mid`, `late`). It is always null in production;
  /// tests use it to pause a migration deterministically so a worker process
  /// can be killed mid-transaction and SQLite's crash recovery verified.
  /// Not a production control — never set it outside tests.
  static Future<void> Function(String checkpoint)? migrationTestPauseHook;

  static Future<void> _onUpgrade(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    final pause = migrationTestPauseHook;
    if (pause != null) await pause('start');
    if (oldVersion < 2) {
      await db.execute('''
        CREATE TABLE shifts (
          id TEXT PRIMARY KEY,
          cashier_id TEXT NOT NULL,
          opening_cash_minor_units INTEGER NOT NULL,
          closing_cash_minor_units INTEGER,
          expected_cash_minor_units INTEGER,
          status TEXT NOT NULL,
          opened_at TEXT NOT NULL,
          closed_at TEXT
        )
      ''');
    }
    if (oldVersion < 3) {
      await db.execute(
        "ALTER TABLE sales ADD COLUMN payment_method TEXT NOT NULL DEFAULT 'CASH'",
      );
    }
    if (oldVersion < 4) {
      await db.execute(
        "ALTER TABLE users ADD COLUMN salt TEXT NOT NULL DEFAULT ''",
      );
      await db.execute("ALTER TABLE sales ADD COLUMN shift_id TEXT");
      await db.execute("ALTER TABLE sales ADD COLUMN void_reason TEXT");
      await db.execute('''
        CREATE TABLE cash_movements (
          id TEXT PRIMARY KEY,
          shift_id TEXT NOT NULL,
          type TEXT NOT NULL,
          amount_minor_units INTEGER NOT NULL,
          reason TEXT,
          created_at TEXT NOT NULL
        )
      ''');
    }
    if (oldVersion < 5) {
      await db.execute('ALTER TABLE sales ADD COLUMN voided_at TEXT');
      await db.execute('ALTER TABLE sales ADD COLUMN voided_by TEXT');
      await db.execute('ALTER TABLE sales ADD COLUMN voided_shift_id TEXT');
      await db.execute('ALTER TABLE cash_movements ADD COLUMN user_id TEXT');
      try {
        await _closeDuplicateOpenShifts(db);
      } catch (e) {
        AppLogger.warn(
          'MIGRATION WARNING: could not close duplicate open shifts: $e',
        );
      }
      try {
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS one_open_shift '
          "ON shifts(status) WHERE status = 'OPEN'",
        );
      } catch (e) {
        AppLogger.warn('MIGRATION WARNING: one_open_shift index failed: $e');
      }
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS prevent_second_open_shift_insert
        BEFORE INSERT ON shifts WHEN NEW.status = 'OPEN'
        AND EXISTS (SELECT 1 FROM shifts WHERE status = 'OPEN')
        BEGIN SELECT RAISE(ABORT, 'A shift is already open'); END
      ''');
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS prevent_second_open_shift_update
        BEFORE UPDATE OF status ON shifts WHEN NEW.status = 'OPEN'
        AND EXISTS (SELECT 1 FROM shifts WHERE status = 'OPEN' AND id != NEW.id)
        BEGIN SELECT RAISE(ABORT, 'A shift is already open'); END
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS sales_shift_id ON sales(shift_id)',
      );
    }
    if (oldVersion < 6) {
      await _rebuildCashMovementsWithUserForeignKey(db);
      await db.execute('''
        CREATE TABLE IF NOT EXISTS counters (
          name TEXT PRIMARY KEY,
          value INTEGER NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS settings (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
      ''');
      await _createIndexesAndTriggers(db);
    }
    if (oldVersion < 7) {
      await _rebuildSaleItemsWithFlexibleQuantities(db);
      await db.execute('''
        CREATE TABLE IF NOT EXISTS finance_categories (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS finance_entries (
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
          FOREIGN KEY(category_id) REFERENCES finance_categories(id),
          FOREIGN KEY(created_by) REFERENCES users(id),
          FOREIGN KEY(completed_by) REFERENCES users(id)
        )
      ''');
      await _createIndexesAndTriggers(db);
    }
    if (oldVersion < 8) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS void_requests (
          id TEXT PRIMARY KEY,
          sale_id TEXT NOT NULL,
          requested_by TEXT NOT NULL,
          reason TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'PENDING',
          created_at TEXT NOT NULL,
          decided_by TEXT,
          decided_at TEXT,
          FOREIGN KEY(sale_id) REFERENCES sales(id),
          FOREIGN KEY(requested_by) REFERENCES users(id),
          FOREIGN KEY(decided_by) REFERENCES users(id)
        )
      ''');
      await _createIndexesAndTriggers(db);
    }
    if (oldVersion < 9) {
      // Local-only change queue for the future cloud sync. Business tables are
      // unchanged; this just records what still needs pushing to the server.
      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_outbox (
          id TEXT PRIMARY KEY,
          entity_type TEXT NOT NULL,
          entity_id TEXT NOT NULL,
          operation TEXT NOT NULL,
          payload TEXT NOT NULL,
          created_at TEXT NOT NULL,
          synced_at TEXT
        )
      ''');
      await _createIndexesAndTriggers(db);
    }
    if (oldVersion < 10) {
      // Money tracking gains a recycle bin (soft delete on people) and a
      // payment method on entries so cash collections can deposit to the
      // register. Both are additive ALTERs, guarded so a re-run is a no-op.
      // Round 4: E2 - the finance tables are gone from fresh v51 installs,
      // so a test/rewind from v51 must not fail when they are absent.
      final catCols = await db.rawQuery(
        'PRAGMA table_info(finance_categories)',
      );
      if (catCols.isNotEmpty &&
          !catCols.any((column) => column['name'] == 'deleted_at')) {
        await db.execute(
          'ALTER TABLE finance_categories ADD COLUMN deleted_at TEXT',
        );
      }
      final entryCols = await db.rawQuery('PRAGMA table_info(finance_entries)');
      if (entryCols.isNotEmpty &&
          !entryCols.any((column) => column['name'] == 'payment_method')) {
        await db.execute(
          "ALTER TABLE finance_entries ADD COLUMN payment_method TEXT",
        );
      }
      await _createIndexesAndTriggers(db);
    }
    if (pause != null) await pause('mid');
    if (oldVersion < 11) {
      // Per-account feature permissions replace the fixed Owner/Cashier nav
      // split. Additive column, guarded so a re-run is a no-op, then backfill
      // existing CASHIER rows with the tabs they already saw (today's cashier
      // matrix) so an upgrade never strips a cashier's access. OWNER rows stay
      // '[]' — they bypass the tick list.
      final userCols = await db.rawQuery('PRAGMA table_info(users)');
      if (!userCols.any((column) => column['name'] == 'permissions')) {
        await db.execute(
          "ALTER TABLE users ADD COLUMN permissions TEXT NOT NULL DEFAULT '[]'",
        );
      }
      await db.execute(
        "UPDATE users SET permissions = '[\"pos\",\"register\",\"reports\"]' "
        "WHERE role = 'CASHIER' AND permissions = '[]'",
      );
    }
    if (oldVersion < 12) {
      // Optional proof photo on register movements (mainly debits): a
      // compressed JPEG stored as base64 TEXT so it rides the row everywhere
      // the movement goes — ledger, outbox payload, backups. Additive column,
      // guarded so a re-run is a no-op.
      final movementCols = await db.rawQuery(
        'PRAGMA table_info(cash_movements)',
      );
      if (!movementCols.any((column) => column['name'] == 'photo')) {
        await db.execute('ALTER TABLE cash_movements ADD COLUMN photo TEXT');
      }
    }
    if (oldVersion < 13) {
      // Marks the permanent, non-deactivatable training account. Additive
      // column, guarded so a re-run is a no-op; existing rows are all 0 and the
      // demo row is seeded by UserRepository.ensureDemoUser().
      final userCols = await db.rawQuery('PRAGMA table_info(users)');
      if (!userCols.any((column) => column['name'] == 'is_demo')) {
        await db.execute(
          'ALTER TABLE users ADD COLUMN is_demo INTEGER NOT NULL DEFAULT 0',
        );
      }
    }
    if (oldVersion < 14) {
      // Deleted accounts. A row that already recorded sales, shifts, cash
      // movements, finance entries or void requests cannot be dropped without
      // orphaning that history (and the FK would reject it), so it is flagged
      // here instead and hidden from every user-facing query. Additive column,
      // guarded so a re-run is a no-op.
      final detailCols = await db.rawQuery('PRAGMA table_info(users)');
      if (!detailCols.any((column) => column['name'] == 'deleted_at')) {
        await db.execute('ALTER TABLE users ADD COLUMN deleted_at TEXT');
      }
    }
    if (oldVersion < 15) {
      // An account created or reset in the browser is hashed by `pos-api` into
      // a different format from this app's PBKDF2 rows, and it is re-issued
      // whenever the owner resets it there. Keeping it in its own pair means a
      // browser password can be accepted here without ever overwriting a
      // password this device set. Additive columns, guarded so a re-run is a
      // no-op.
      final userCols = await db.rawQuery('PRAGMA table_info(users)');
      if (!userCols.any((column) => column['name'] == 'cloud_pw_hash')) {
        await db.execute('ALTER TABLE users ADD COLUMN cloud_pw_hash TEXT');
      }
      if (!userCols.any((column) => column['name'] == 'cloud_pw_salt')) {
        await db.execute('ALTER TABLE users ADD COLUMN cloud_pw_salt TEXT');
      }
    }
    if (oldVersion < 16) {
      // Proof photos move out of the movement row into a BLOB table. Storing
      // them as base64 TEXT on `cash_movements` inflated every ledger query and
      // every backup by a third, and the row travelled with the photo attached
      // everywhere it was read. The column is kept (nullable, no longer
      // written) so an older build pointed at this file still opens it.
      await _createCashMovementPhotosTable(db);
      final pending = await db.rawQuery(
        "SELECT id, photo FROM cash_movements "
        "WHERE photo IS NOT NULL AND photo <> ''",
      );
      final now = DateTime.now().toUtc().toIso8601String();
      for (final row in pending) {
        try {
          await db.insert('cash_movement_photos', {
            'movement_id': row['id'] as String,
            'jpeg_bytes': base64Decode(row['photo'] as String),
            'created_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        } catch (_) {
          // A corrupt base64 payload keeps its legacy TEXT value: dropping the
          // photo silently would be worse than leaving the row unmigrated.
          continue;
        }
        await db.update(
          'cash_movements',
          {'photo': null},
          where: 'id = ?',
          whereArgs: [row['id']],
        );
      }
    }
    if (oldVersion < 17) {
      // Which collection put this money in the drawer. A cash collection is
      // deposited by the till AND, if the browser completed the same entry, by
      // `pos_complete_finance` — and the cloud refuses a second deposit per
      // entry through `cash_movements_one_per_finance_entry` while this device
      // had nothing to compare against. The id travels in the outbox payload
      // now, so the two paths agree on one movement instead of writing two.
      // Additive column, guarded so a re-run is a no-op.
      final movementCols = await db.rawQuery(
        'PRAGMA table_info(cash_movements)',
      );
      if (!movementCols.any(
        (column) => column['name'] == 'source_finance_entry_id',
      )) {
        await db.execute(
          'ALTER TABLE cash_movements ADD COLUMN source_finance_entry_id TEXT',
        );
      }
    }
    if (oldVersion < 18) {
      // A drawer belongs to an account (see [_createShiftCashierGuards]).
      await _createShiftCashierGuards(db);
    }
    if (oldVersion < 19) {
      // The stamp the cloud compares before it lets one surface overwrite
      // another. Without it, an older edit pulled from the browser could
      // replace a newer one made on the till.
      final userCols = await db.rawQuery('PRAGMA table_info(users)');
      if (!userCols.any((column) => column['name'] == 'updated_at')) {
        await db.execute('ALTER TABLE users ADD COLUMN updated_at TEXT');
      }
      await db.execute(
        'UPDATE users SET updated_at = created_at WHERE updated_at IS NULL',
      );
    }
    if (oldVersion < 20) {
      // Warehouse Picklists (Digital Fulfillment): an independent feature with
      // its own tables. A picklist header is created against a customer name
      // and its line items are ticked up as warehouse workers take stock, so
      // both tables are mutable and carry an `updated_at` the sync compares.
      // Kept entirely separate from Sales/Shifts/Finance — nothing here points
      // at those tables and they point at nothing here.
      await db.execute('''
        CREATE TABLE IF NOT EXISTS picklists (
          id TEXT PRIMARY KEY,
          customer_name TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'PENDING',
          created_by TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS picklist_items (
          id TEXT PRIMARY KEY,
          picklist_id TEXT NOT NULL,
          product_name TEXT NOT NULL,
          requested_qty INTEGER NOT NULL,
          taken_qty INTEGER NOT NULL DEFAULT 0,
          updated_at TEXT NOT NULL,
          FOREIGN KEY(picklist_id) REFERENCES picklists(id) ON DELETE CASCADE
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS picklist_items_picklist_id '
        'ON picklist_items(picklist_id)',
      );
    }
    if (oldVersion < 21) {
      // Warehouse Picklist upgrade: line pricing (unit, unit price, computed
      // line total) so a picklist can carry a value, and a reusable customer
      // directory so the create form can pick a saved customer instead of
      // retyping it. Purely additive — the existing picklist rows keep working
      // with the defaulted zero/null pricing, and nothing here touches Sales /
      // Shifts / Finance.
      final itemCols = await db.rawQuery('PRAGMA table_info(picklist_items)');
      if (!itemCols.any((column) => column['name'] == 'unit')) {
        await db.execute('ALTER TABLE picklist_items ADD COLUMN unit TEXT');
      }
      if (!itemCols.any(
        (column) => column['name'] == 'unit_price_minor_units',
      )) {
        await db.execute(
          'ALTER TABLE picklist_items ADD COLUMN unit_price_minor_units '
          'INTEGER NOT NULL DEFAULT 0',
        );
      }
      if (!itemCols.any(
        (column) => column['name'] == 'line_total_minor_units',
      )) {
        await db.execute(
          'ALTER TABLE picklist_items ADD COLUMN line_total_minor_units '
          'INTEGER NOT NULL DEFAULT 0',
        );
      }
      await db.execute('''
        CREATE TABLE IF NOT EXISTS picklist_customers (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          phone TEXT,
          created_at TEXT NOT NULL
        )
      ''');
    }
    if (oldVersion < 22) {
      // Warehouse Picklist edit/delete: a soft-delete tombstone on both the
      // header and its lines. A physical delete would vanish from one device
      // and never reach the others (the sync feed has no delete channel), so
      // the row stays and every read filters `deleted_at IS NULL`. Additive and
      // guarded, so a re-run is a no-op.
      final headerCols = await db.rawQuery('PRAGMA table_info(picklists)');
      if (!headerCols.any((column) => column['name'] == 'deleted_at')) {
        await db.execute('ALTER TABLE picklists ADD COLUMN deleted_at TEXT');
      }
      final itemCols = await db.rawQuery('PRAGMA table_info(picklist_items)');
      if (!itemCols.any((column) => column['name'] == 'deleted_at')) {
        await db.execute(
          'ALTER TABLE picklist_items ADD COLUMN deleted_at TEXT',
        );
      }
    }
    if (oldVersion < 23) {
      // Converge `picklist_items_picklist_id` onto every database. The index
      // was introduced with the picklist tables at v20 but only created on
      // the `<20` upgrade branch, so databases created at v20 or later —
      // fresh installs and v20/v21/v22 upgrades alike — never received it.
      // `IF NOT EXISTS` makes this a no-op wherever it already exists.
      await db.execute(
        'CREATE INDEX IF NOT EXISTS picklist_items_picklist_id '
        'ON picklist_items(picklist_id)',
      );
    }
    if (oldVersion < 24) {
      // Request 3 acceptance — durable quarantine for rejected sync rows and
      // independent deleter attribution on finance entries. Additive and
      // guarded so a re-run is a no-op.
      final outboxCols = await db.rawQuery('PRAGMA table_info(sync_outbox)');
      if (!outboxCols.any((column) => column['name'] == 'status')) {
        await db.execute(
          "ALTER TABLE sync_outbox ADD COLUMN status TEXT NOT NULL DEFAULT 'pending'",
        );
      }
      if (!outboxCols.any((column) => column['name'] == 'last_error')) {
        await db.execute('ALTER TABLE sync_outbox ADD COLUMN last_error TEXT');
      }
      if (!outboxCols.any((column) => column['name'] == 'quarantined_at')) {
        await db.execute(
          'ALTER TABLE sync_outbox ADD COLUMN quarantined_at TEXT',
        );
      }
      await db.execute(
        'CREATE INDEX IF NOT EXISTS sync_outbox_quarantined '
        "ON sync_outbox(status) WHERE status = 'quarantined'",
      );
      final entryCols = await db.rawQuery('PRAGMA table_info(finance_entries)');
      if (entryCols.isNotEmpty &&
          !entryCols.any((column) => column['name'] == 'deleted_by')) {
        await db.execute(
          'ALTER TABLE finance_entries ADD COLUMN deleted_by TEXT',
        );
      }
    }
    if (oldVersion < 25) {
      // Inventory foundation: stores (locations holding stock) and the
      // per-store product stock records. Quantities are milliunits, matching
      // `sale_items.billing_quantity_milliunits`. Products gain the cost
      // price and optional image the creation wizard collects. Additive
      // columns/indexes/tables only — existing rows are untouched.
      final productCols = await db.rawQuery('PRAGMA table_info(products)');
      if (!productCols.any(
        (column) => column['name'] == 'bought_price_minor_units',
      )) {
        await db.execute(
          'ALTER TABLE products ADD COLUMN bought_price_minor_units '
          'INTEGER NOT NULL DEFAULT 0',
        );
      }
      await _createProductImagesTable(db);
      await db.execute('''
        CREATE TABLE IF NOT EXISTS stores (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          deleted_at TEXT
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS store_inventory (
          id TEXT PRIMARY KEY,
          store_id TEXT NOT NULL,
          product_id TEXT NOT NULL,
          on_hand_milliunits INTEGER NOT NULL DEFAULT 0,
          reorder_milliunits INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          deleted_at TEXT,
          FOREIGN KEY(store_id) REFERENCES stores(id),
          FOREIGN KEY(product_id) REFERENCES products(id)
        )
      ''');
      await _createInventoryIndexes(db);
    }
    if (oldVersion < 26) {
      // Product-image lifecycle completion: `updated_at` lets the pull
      // applier apply newest-wins like every other mutable entity, and
      // existing rows inherit their creation stamp. Additive only.
      final imageCols = await db.rawQuery('PRAGMA table_info(product_images)');
      if (!imageCols.any((c) => c['name'] == 'updated_at')) {
        await db.execute(
          'ALTER TABLE product_images ADD COLUMN updated_at TEXT',
        );
        await db.execute(
          'UPDATE product_images SET updated_at = created_at '
          'WHERE updated_at IS NULL',
        );
      }
    }
    if (oldVersion < 27) {
      // POS inventory: explicit, fail-closed direct-deduction eligibility and
      // the original store snapshot on each sale line. Historical stores and
      // sales remain valid; no store is classified from its name or balance.
      final storeCols = await db.rawQuery('PRAGMA table_info(stores)');
      if (!storeCols.any((c) => c['name'] == 'pos_direct_deduction')) {
        await db.execute(
          'ALTER TABLE stores ADD COLUMN pos_direct_deduction '
          'INTEGER NOT NULL DEFAULT 0 CHECK (pos_direct_deduction IN (0, 1))',
        );
      }
      final itemCols = await db.rawQuery('PRAGMA table_info(sale_items)');
      if (!itemCols.any((c) => c['name'] == 'stock_store_id')) {
        await db.execute(
          'ALTER TABLE sale_items ADD COLUMN stock_store_id TEXT',
        );
      }
      await _createPosInventoryGuards(db);
    }
    if (oldVersion < 28) {
      // Durable POS stock ledger. Movement identities are deterministic per
      // sale line so local retries, cloud retries and restored backups all
      // converge on the same deduction/reversal rows.
      await _createStockMovementSchema(db);
    }
    if (oldVersion < 29) {
      // Reconstruct the cloud's authoritative baseline from the current
      // projected balance and unacknowledged local movements.
      await _createStockMovementSchema(db);
      await db.execute('''
        UPDATE stock_movements
        SET status = CASE WHEN cloud_seq IS NULL THEN 'PENDING' ELSE 'APPLIED' END
      ''');
      await db.execute('''
        UPDATE store_inventory
        SET cloud_on_hand_milliunits = on_hand_milliunits - COALESCE((
          SELECT SUM(CASE
            WHEN movement.kind = 'SALE_DEDUCTION'
              THEN -movement.quantity_milliunits
            ELSE movement.quantity_milliunits
          END)
          FROM stock_movements movement
          WHERE movement.store_id = store_inventory.store_id
            AND movement.product_id = store_inventory.product_id
            AND movement.status = 'PENDING'
            AND movement.cloud_seq IS NULL
        ), 0)
      ''');
    }
    if (oldVersion < 30) {
      // Adds the audit-grade physical stock reconciliation feed.
      await _createStockMovementSchema(db);
    }
    if (oldVersion < 31) {
      // Generalizes the stock ledger beyond sale lines (adjustments,
      // transfers, stocktakes, purchase receipts, sellable returns) and adds
      // the stock_operations header tables. Existing databases still carry
      // the v28 sale-only shape, so the movement table is rebuilt when the
      // generalized columns are absent. PRAGMA legacy_alter_table stops
      // SQLite from rewriting foreign keys to the temporary table name and
      // dropping indexes/triggers with the old table.
      await _createStockOperationsSchema(db);
    }
    if (oldVersion < 32) {
      // Suppliers, purchase orders and goods receipts. The stock_operations
      // CHECK gains PURCHASE_RECEIPT, which SQLite cannot relax in place,
      // so the header table is rebuilt with its rows preserved.
      await _createProcurementSchema(db);
    }
    if (oldVersion < 33) {
      // Direct purchases: immediate buy-and-stock transactions that bypass
      // the order/receipt lifecycle. Purely additive — two new tables.
      await _createDirectPurchaseSchema(db);
    }
    if (oldVersion < 34) {
      // Schema v34: multi-image support with composite PK (product_id, image_id),
      // product categories, weight and description fields on products, and a store
      // code column. Additive ALTERs and new tables only — existing rows are untouched.
      // --- product_images rebuild with composite PK ---
      // PRAGMA table_info returns [] for a missing table; the minimal v30
      // fixture in stock_operations_migration_test has no product_images.
      final imageCols = await db.rawQuery('PRAGMA table_info(product_images)');
      final hasCompositePK = imageCols.any((c) => c['name'] == 'image_id');
      if (imageCols.isNotEmpty && !hasCompositePK) {
        // v25 created it as single-PK product_id; rebuild to (product_id, image_id) + sort_order
        await db.execute('PRAGMA legacy_alter_table = ON');
        await db.execute(
          'ALTER TABLE product_images RENAME TO product_images_v25',
        );
        await db.execute('''
          CREATE TABLE product_images (
            product_id TEXT NOT NULL,
            image_id TEXT NOT NULL,
            sort_order INTEGER NOT NULL DEFAULT 0,
            jpeg_bytes BLOB NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT,
            PRIMARY KEY (product_id, image_id),
            FOREIGN KEY(product_id) REFERENCES products(id) ON DELETE CASCADE
          )
        ''');
        await db.execute('''
          INSERT INTO product_images (product_id, image_id, sort_order, jpeg_bytes, created_at, updated_at)
          SELECT product_id, 'primary', 0, jpeg_bytes, created_at, updated_at
          FROM product_images_v25
        ''');
        await db.execute('DROP TABLE product_images_v25');
        await db.execute('PRAGMA legacy_alter_table = OFF');
      }
      // --- product_categories table ---
      final catCols = await db.rawQuery(
        'PRAGMA table_info(product_categories)',
      );
      if (!catCols.any((c) => c['name'] == 'id')) {
        await db.execute('''
          CREATE TABLE IF NOT EXISTS product_categories (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            archived INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
          )
        ''');
      }
      // --- weight_text column on products ---
      final pCols = await db.rawQuery('PRAGMA table_info(products)');
      if (!pCols.any((c) => c['name'] == 'weight_text')) {
        await db.execute('ALTER TABLE products ADD COLUMN weight_text TEXT');
      }
      // --- description_text column on products ---
      if (!pCols.any((c) => c['name'] == 'description_text')) {
        await db.execute(
          'ALTER TABLE products ADD COLUMN description_text TEXT',
        );
      }
      // --- code column on products ---
      // Added as nullable-UNIQUE: a NOT NULL add on a populated table would
      // give every pre-v34 row the same default and violate the constraint.
      // Backfill each row with its id — the same stable stand-in the sync
      // applier uses for cloud rows without a code. Fresh installs carry
      // NOT NULL (every create path sets it); the nullability difference is
      // invisible to the app.
      if (!pCols.any((c) => c['name'] == 'code')) {
        await db.execute('ALTER TABLE products ADD COLUMN code TEXT UNIQUE');
        await db.execute('UPDATE products SET code = id WHERE code IS NULL');
      }
      // --- image_id column on products ---
      // Stable image identity for the composite PK; nullable — products
      // without a photo carry no image row.
      if (!pCols.any((c) => c['name'] == 'image_id')) {
        await db.execute('ALTER TABLE products ADD COLUMN image_id TEXT');
      }
      // --- stores.code column ---
      // SQLite does not allow ADD COLUMN ... UNIQUE on a populated table
      // because every existing row gets the same default (NULL) and would
      // violate the constraint. Add as nullable, backfill with row id, then
      // create a unique index — same pattern as products.code in this block.
      final sCols = await db.rawQuery('PRAGMA table_info(stores)');
      if (!sCols.any((c) => c['name'] == 'code')) {
        await db.execute('ALTER TABLE stores ADD COLUMN code TEXT');
        await db.execute('UPDATE stores SET code = id WHERE code IS NULL');
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS stores_code_unique '
          'ON stores(code) WHERE code IS NOT NULL',
        );
      }
    }
    if (oldVersion < 35) {
      // Schema v35: mixed payments. `sale_payments` records how a sale's
      // total was actually tendered — CASH collected at the till, BANK
      // transferred, and LOAN left outstanding as customer credit. Rows sum
      // to `sales.total_minor_units`; `sales.payment_method` stays a derived
      // header ('CASH'/'BANK'/'LOAN'/'MIXED'). Sales written before this
      // table have no rows and are read through the header fields.
      await db.execute('''
        CREATE TABLE IF NOT EXISTS sale_payments (
          id TEXT PRIMARY KEY,
          sale_id TEXT NOT NULL,
          method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
          amount_minor_units INTEGER NOT NULL CHECK (amount_minor_units > 0),
          created_at TEXT NOT NULL,
          FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS sale_payments_sale_id '
        'ON sale_payments(sale_id)',
      );
    }
    if (oldVersion < 36) {
      // Schema v36: customer credit. `pos_customers` is the receivables
      // directory; `credit_repayments` is the append-only collection
      // ledger; `sales.customer_id` links a sale's loan portion to the
      // customer who owes it (null for legacy loans, which still carry the
      // free-text customer_name).
      final saleCols = await db.rawQuery('PRAGMA table_info(sales)');
      if (!saleCols.any((c) => c['name'] == 'customer_id')) {
        await db.execute('ALTER TABLE sales ADD COLUMN customer_id TEXT');
      }
      await db.execute('''
        CREATE TABLE IF NOT EXISTS pos_customers (
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          phone TEXT,
          customer_no INTEGER,
          notes TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT,
          deleted_at TEXT
        )
      ''');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS credit_repayments (
          id TEXT PRIMARY KEY,
          customer_id TEXT NOT NULL,
          cash_minor_units INTEGER NOT NULL DEFAULT 0,
          bank_minor_units INTEGER NOT NULL DEFAULT 0,
          note TEXT,
          shift_id TEXT,
          created_by TEXT NOT NULL,
          created_at TEXT NOT NULL,
          FOREIGN KEY(customer_id) REFERENCES pos_customers(id),
          FOREIGN KEY(shift_id) REFERENCES shifts(id),
          FOREIGN KEY(created_by) REFERENCES users(id),
          CHECK (cash_minor_units + bank_minor_units > 0)
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS credit_repayments_customer_id '
        'ON credit_repayments(customer_id)',
      );
      // v46-fix: a fresh install ran the v36 DDL above (positive-only CHECK)
      // and never reached the v44 rebuild; bring it to the refund-aware
      // shape so 'refund:%' rows can be written on a new database too.
      await _rebuildCreditRepaymentsForRefunds(db);
    }
    if (oldVersion < 37) {
      // Schema v37: sellable pack units. `products.pack_units_json` holds a
      // JSON array of {unit, factor_milliunits} — extra units a product can
      // be billed in (e.g. carton = 12 pieces). Stock always stays in the
      // base `unit`; `sale_items.unit_factor_milliunits` snapshots the
      // billed-unit -> base-unit conversion per line so deduction,
      // restoration, sync and cloud apply all move the same base quantity.
      final productCols = await db.rawQuery('PRAGMA table_info(products)');
      if (!productCols.any((c) => c['name'] == 'pack_units_json')) {
        await db.execute(
          'ALTER TABLE products ADD COLUMN pack_units_json TEXT',
        );
      }
      final itemCols = await db.rawQuery('PRAGMA table_info(sale_items)');
      if (!itemCols.any((c) => c['name'] == 'unit_factor_milliunits')) {
        await db.execute(
          'ALTER TABLE sale_items ADD COLUMN unit_factor_milliunits INTEGER',
        );
      }
    }
    if (oldVersion < 38) {
      // Schema v38: pack-unit semantics flipped before release. v37 stored
      // bigger pack units whose factor counted base units per pack; v38
      // stores smaller sub-units whose factor counts how many fit inside
      // the unit above, with `products.unit` now the biggest unit. The two
      // formats are indistinguishable in the JSON blob, and the feature
      // never shipped, so existing entries are cleared rather than
      // misinterpreted. Stock quantities are unaffected — they were and
      // remain smallest-unit milliunits.
      await db.execute('UPDATE products SET pack_units_json = NULL');
    }
    if (oldVersion < 39) {
      // Schema v39: direct-purchase lines may now be billed in any
      // configured unit, not only the product's biggest unit.
      // `unit_factor_milliunits` snapshots the billed-unit -> smallest-unit
      // conversion per line (same semantics as
      // `sale_items.unit_factor_milliunits`); NULL marks rows written
      // before multi-unit purchasing, which were always billed in the
      // biggest unit.
      final lineCols = await db.rawQuery(
        'PRAGMA table_info(direct_purchase_lines)',
      );
      if (!lineCols.any((c) => c['name'] == 'unit_factor_milliunits')) {
        await db.execute(
          'ALTER TABLE direct_purchase_lines '
          'ADD COLUMN unit_factor_milliunits INTEGER',
        );
      }
    }
    if (oldVersion < 40) {
      // Schema v40: POS sale → warehouse picklist link. `stores.auto_picklist`
      // opts a POS-deduction store into generating a picklist per sale, and
      // `picklists.sale_id` records which sale an auto picklist fulfils (NULL
      // for manual lists). Sale fulfilment is derived at read time from the
      // completed picklist, so no sales column is needed. Additive only.
      final storeTable = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name = 'stores'",
      );
      if (storeTable.isNotEmpty) {
        final storeCols = await db.rawQuery('PRAGMA table_info(stores)');
        if (!storeCols.any((c) => c['name'] == 'auto_picklist')) {
          await db.execute(
            'ALTER TABLE stores ADD COLUMN auto_picklist '
            'INTEGER NOT NULL DEFAULT 0 CHECK (auto_picklist IN (0, 1))',
          );
        }
      }
      // Minimal test fixtures may predate the picklists table entirely;
      // PRAGMA table_info returns [] for a missing table, so guard on
      // existence before altering.
      final picklistTable = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name = 'picklists'",
      );
      if (picklistTable.isNotEmpty) {
        final picklistCols = await db.rawQuery('PRAGMA table_info(picklists)');
        if (!picklistCols.any((c) => c['name'] == 'sale_id')) {
          await db.execute('ALTER TABLE picklists ADD COLUMN sale_id TEXT');
          await db.execute(
            'CREATE INDEX IF NOT EXISTS picklists_sale_id '
            'ON picklists(sale_id)',
          );
        }
      }
    }
    if (oldVersion < 41) {
      // Schema v41: convergence fix. Early v40 builds added
      // `stores.auto_picklist` before `picklists.sale_id` existed in the same
      // step, so databases already at v40 never received the picklists column.
      // Re-run both guards idempotently; fresh v40+ installs no-op here.
      final storeTable = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name = 'stores'",
      );
      if (storeTable.isNotEmpty) {
        final storeCols = await db.rawQuery('PRAGMA table_info(stores)');
        if (!storeCols.any((c) => c['name'] == 'auto_picklist')) {
          await db.execute(
            'ALTER TABLE stores ADD COLUMN auto_picklist '
            'INTEGER NOT NULL DEFAULT 0 CHECK (auto_picklist IN (0, 1))',
          );
        }
      }
      final picklistTable = await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name = 'picklists'",
      );
      if (picklistTable.isNotEmpty) {
        final picklistCols = await db.rawQuery('PRAGMA table_info(picklists)');
        if (!picklistCols.any((c) => c['name'] == 'sale_id')) {
          await db.execute('ALTER TABLE picklists ADD COLUMN sale_id TEXT');
          await db.execute(
            'CREATE INDEX IF NOT EXISTS picklists_sale_id '
            'ON picklists(sale_id)',
          );
        }
      }
    }
    if (oldVersion < 42) {
      // Schema v42: repair databases damaged by the v31 rebuild. The rename of
      // stock_movements rewrote inventory_stock_adjustments' foreign key onto
      // the temporary name, and the movement indexes/triggers followed the
      // renamed table and were dropped with it. Both repairs detect before
      // acting, so a healthy database is left untouched.
      await _rebuildStockAdjustmentsForeignKeyIfDangling(db);
      await _ensureStockMovementIndexesAndTriggers(db);
    }
    if (oldVersion < 43) {
      // Schema v43 (SYNC-06): per-entry backoff for the outbox. A deferred
      // entry records how often it was deferred and when it may be offered
      // again, so a pile of deferred rows no longer holds the front of the
      // queue. Additive and guarded.
      await _ensureOutboxBackoffColumns(db);
    }
    if (oldVersion < 44) {
      // Schema v44 (owner decision 2026-12-13): voiding a credit sale the
      // customer already partly repaid refunds the excess as a NEGATIVE
      // credit_repayments row with id 'refund:<sale id>'. The v36 table
      // forbade negatives in CHECK constraints, which SQLite cannot alter,
      // so the table is rebuilt with the fresh-install DDL.
      await _rebuildCreditRepaymentsForRefunds(db);
    }
    if (oldVersion < 45) {
      // Schema v45 (cost foundation): weighted-average cost columns on
      // products/sale_items/stock_movements, source linkage on
      // stock_operations (used from Phase 4), the one-time
      // profit_tracking_started_at marker and the avg_cost_mm seed.
      await _applyCostFoundation(db);
    }
    if (oldVersion < 46) {
      // Schema v46 (F1 collect later): sales.collect_later, the append-only
      // sale_pickups ledger and the sale_item link on picklist_items.
      await _applyCollectLater(db);
    }
    if (oldVersion < 47) {
      await _applyReviewFixes(db);
    }
    if (oldVersion < 48) {
      // Schema v48 (F2 bulk orders): orders, lines, append-only takes and
      // payments.
      await _applyBulkOrders(db);
    }
    if (oldVersion < 49) {
      // Schema v49 (F3 printing): owner-set shop header for printed documents.
      await _applyShopProfile(db);
    }
    if (oldVersion < 50) {
      // Schema v50 (Round 3 data): workers' price, paid step, cash voids
      // and sale-edit revisions.
      await _applyRound3(db);
    }
    if (oldVersion < 51) {
      await _applyRound4(db);
    }
    if (oldVersion < 52) {
      await _applyRound5(db);
    }
    if (oldVersion < 53) await _applyRound6(db);
    if (oldVersion < 54) {
      await _applySalesman(db);
      // Older versions stepped over rows they could not read, and those never
      // come again by themselves. Read the shop once more from the start; the
      // cloud's row wins where nothing waits here.
      final whole = await db.query(
        'sqlite_master',
        where: "type = 'table' AND name IN ('settings', 'shifts')",
      );
      if (whole.length == 2) {
        await db.delete(
          'settings',
          where: "key LIKE 'sync_cursor.%' OR key LIKE 'sync_orphan_strikes.%'",
        );
        await _adoptLostShifts(db);
      }
    }
    if (pause != null) await pause('late');
  }

  /// The v44 `credit_repayments` DDL, shared by fresh installs and the v44
  /// rebuild so both produce the same `sqlite_master` text. A normal
  /// collection is positive; only a void refund ('refund:<sale id>') may be
  /// negative.
  static const String creditRepaymentsDdl = '''
      CREATE TABLE credit_repayments (
        id TEXT PRIMARY KEY,
        customer_id TEXT NOT NULL,
        cash_minor_units INTEGER NOT NULL DEFAULT 0,
        bank_minor_units INTEGER NOT NULL DEFAULT 0,
        note TEXT,
        shift_id TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY(customer_id) REFERENCES pos_customers(id),
        FOREIGN KEY(shift_id) REFERENCES shifts(id),
        FOREIGN KEY(created_by) REFERENCES users(id),
        CHECK (
          (cash_minor_units >= 0 AND bank_minor_units >= 0
            AND cash_minor_units + bank_minor_units > 0)
          OR (id LIKE 'refund:%' AND cash_minor_units <= 0
            AND bank_minor_units <= 0
            AND cash_minor_units + bank_minor_units < 0)
        )
      )
    ''';

  /// v44: rebuilds `credit_repayments` with [creditRepaymentsDdl] when it
  /// still carries the v36 constraints. The OLD table is renamed away (not
  /// the new one renamed in), so the new table's stored SQL is byte-for-byte
  /// the fresh-install text; nothing references `credit_repayments`, so the
  /// rename rewrites no other table. Idempotent: a rebuilt table is left as
  /// is.
  static Future<void> _rebuildCreditRepaymentsForRefunds(
    DatabaseExecutor db,
  ) async {
    final rows = await db.rawQuery(
      "SELECT sql FROM sqlite_master WHERE type = 'table' "
      "AND name = 'credit_repayments'",
    );
    if (rows.isEmpty) return;
    final sql = (rows.single['sql'] as String?) ?? '';
    if (sql.contains("'refund:%'")) return;
    await db.execute('DROP TABLE IF EXISTS credit_repayments_v43');
    await db.execute(
      'ALTER TABLE credit_repayments RENAME TO credit_repayments_v43',
    );
    await db.execute(creditRepaymentsDdl);
    // Copy only when there is something to copy: with foreign keys on,
    // SQLite resolves the parent tables even for an empty INSERT ... SELECT,
    // and a partial (test or damaged) schema may lack one of them.
    final countRows = await db.rawQuery(
      'SELECT COUNT(*) AS n FROM credit_repayments_v43',
    );
    if (((countRows.first['n'] as int?) ?? 0) > 0) {
      await db.execute(
        'INSERT INTO credit_repayments (id, customer_id, cash_minor_units, '
        'bank_minor_units, note, shift_id, created_by, created_at) '
        'SELECT id, customer_id, cash_minor_units, bank_minor_units, note, '
        'shift_id, created_by, created_at FROM credit_repayments_v43',
      );
    }
    await db.execute('DROP TABLE credit_repayments_v43');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS credit_repayments_customer_id '
      'ON credit_repayments(customer_id)',
    );
  }

  /// v43 outbox backoff columns and their index (SYNC-06). Shared by the
  /// upgrade step and fresh installs; every step is guarded.
  static Future<void> _ensureOutboxBackoffColumns(DatabaseExecutor db) async {
    final cols = await db.rawQuery('PRAGMA table_info(sync_outbox)');
    if (cols.isEmpty) return;
    if (!cols.any((c) => c['name'] == 'next_attempt_at')) {
      await db.execute(
        'ALTER TABLE sync_outbox ADD COLUMN next_attempt_at TEXT',
      );
    }
    if (!cols.any((c) => c['name'] == 'attempt_count')) {
      await db.execute(
        'ALTER TABLE sync_outbox ADD COLUMN attempt_count '
        'INTEGER NOT NULL DEFAULT 0',
      );
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sync_outbox_next_attempt '
      'ON sync_outbox(next_attempt_at, created_at)',
    );
  }

  /// Product photos are BLOBs in their own table, mirroring
  /// `cash_movement_photos` (schema 16): the product row stays slim so catalog
  /// and sync payloads never carry image bytes.
  /// Round 4 v51: remove the money-tracking tables, repair take-now picklist
  /// line totals, and add the purchase-edit / workers-pay / bulk-customer
  /// tables. All statements run in one sqflite migration transaction.
  static Future<void> _applyRound4(Database db) async {
    // A partial/rewound legacy schema may not have the outbox yet.
    final outboxExists = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' "
      "AND name = 'sync_outbox'",
    );
    if (outboxExists.isNotEmpty) {
      await db.execute(
        "DELETE FROM sync_outbox WHERE entity_type LIKE 'finance%'",
      );
    }
    await db.execute('DROP INDEX IF EXISTS finance_entries_category_id');
    await db.execute('DROP INDEX IF EXISTS finance_entries_status');
    await db.execute('DROP INDEX IF EXISTS finance_entries_entry_date');
    await db.execute('DROP TABLE IF EXISTS finance_entries');
    await db.execute('DROP TABLE IF EXISTS finance_categories');
    final movementColumns = await db.rawQuery(
      'PRAGMA table_info(cash_movements)',
    );
    if (movementColumns.any(
      (row) => row['name'] == 'source_finance_entry_id',
    )) {
      await db.execute(
        'UPDATE cash_movements SET source_finance_entry_id = NULL',
      );
    }
    final versionRows = await db.rawQuery('SELECT sqlite_version() AS v');
    final version = (versionRows.first['v'] as String)
        .split('.')
        .map((part) => int.tryParse(part) ?? 0)
        .toList();
    final atLeast335 =
        version.length >= 3 &&
        (version[0] > 3 ||
            (version[0] == 3 && version[1] > 35) ||
            (version[0] == 3 && version[1] == 35 && version[2] >= 0));
    if (atLeast335 &&
        movementColumns.any(
          (row) => row['name'] == 'source_finance_entry_id',
        )) {
      await db.execute(
        'ALTER TABLE cash_movements DROP COLUMN source_finance_entry_id',
      );
    }
    // Partial/legacy schemas may not carry the picklist/sale tables yet.
    final repairTables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('picklist_items', 'sale_items')",
    );
    if (repairTables.length == 2) {
      await db.execute(
        // Not UPDATE ... FROM: Android 13 and older can not read that.
        'UPDATE picklist_items SET line_total_minor_units = ('
        'SELECT CAST(ROUND(si.line_total_minor_units * '
        'picklist_items.pickup_milliunits * 1.0 / '
        '(si.billing_quantity_milliunits * '
        'si.unit_factor_milliunits / 1000.0)) AS INTEGER) '
        'FROM sale_items si WHERE si.id = picklist_items.sale_item_id) '
        'WHERE pickup_milliunits > 0 AND sale_item_id IN ('
        'SELECT id FROM sale_items WHERE billing_quantity_milliunits > 0 '
        'AND unit_factor_milliunits > 0)',
      );
    }
    await _applyRound4PurchaseEdit(db);
    await _applyRound4BulkCustomers(db);
  }

  /// The Salesman tables (v54), parents first. Their rows never point at
  /// products, stores, sales or shifts.
  static const salesmanTables = [
    'salesman_items',
    'salesman_item_costs',
    'salesman_customers',
    'salesman_sales',
    'salesman_payments',
    'salesman_adjustments',
  ];

  /// Before v54 a device that took over the cloud's drawer forgot some of the
  /// money it had already booked on its own: those rows name a drawer that is
  /// gone, and the Register left them out. They move to the newest drawer; the
  /// Register counts by day, so only their being on one matters.
  static Future<void> _adoptLostShifts(Database db) async {
    const newest =
        "(SELECT id FROM shifts ORDER BY status = 'OPEN' DESC, "
        'opened_at DESC LIMIT 1)';
    // Two of these are append-only: their guard steps aside for a moment.
    final guards = await db.query(
      'sqlite_master',
      columns: const ['name', 'sql'],
      where:
          "type = 'trigger' AND sql LIKE '%BEFORE UPDATE ON%' "
          "AND tbl_name IN ('bulk_order_payments', 'sale_pickups')",
    );
    for (final guard in guards) {
      await db.execute('DROP TRIGGER ${guard['name']}');
    }
    for (final (table, column) in const [
      ('sales', 'shift_id'),
      ('sales', 'voided_shift_id'),
      ('cash_movements', 'shift_id'),
      ('credit_repayments', 'shift_id'),
      ('bulk_order_payments', 'shift_id'),
      ('sale_pickups', 'shift_id'),
    ]) {
      await db.execute(
        'UPDATE $table SET $column = $newest WHERE $column IS NOT NULL '
        'AND EXISTS (SELECT 1 FROM shifts) '
        'AND $column NOT IN (SELECT id FROM shifts)',
      );
    }
    for (final guard in guards) {
      await db.execute(guard['sql'] as String);
    }
  }

  static Future<void> _applySalesman(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS salesman_items (
        id TEXT PRIMARY KEY,
        base_name TEXT NOT NULL,
        batch_no INTEGER NOT NULL,
        name TEXT NOT NULL,
        unit TEXT NOT NULL,
        selling_price_minor_units INTEGER NOT NULL
          CHECK (selling_price_minor_units >= 0),
        quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
        came_at TEXT NOT NULL,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    // The bought price is secret: owner only, and never in the device pull.
    // `id` is the item's id.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS salesman_item_costs (
        id TEXT PRIMARY KEY,
        bought_price_minor_units INTEGER NOT NULL
          CHECK (bought_price_minor_units >= 0),
        updated_by TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS salesman_customers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        phone TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS salesman_sales (
        id TEXT PRIMARY KEY,
        sale_no INTEGER NOT NULL,
        item_id TEXT NOT NULL REFERENCES salesman_items(id),
        customer_id TEXT NOT NULL REFERENCES salesman_customers(id),
        quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
        unit_price_minor_units INTEGER NOT NULL
          CHECK (unit_price_minor_units >= 0),
        released_at TEXT,
        released_by TEXT,
        given_at TEXT,
        given_by TEXT,
        cancelled_at TEXT,
        cancelled_by TEXT,
        archived_at TEXT,
        archived_by TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS salesman_payments (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL REFERENCES salesman_sales(id),
        method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK')),
        amount_minor_units INTEGER NOT NULL CHECK (amount_minor_units > 0),
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS salesman_adjustments (
        id TEXT PRIMARY KEY,
        item_id TEXT NOT NULL REFERENCES salesman_items(id),
        delta_milliunits INTEGER NOT NULL CHECK (delta_milliunits <> 0),
        reason TEXT NOT NULL CHECK (trim(reason) <> ''),
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    for (final (table, column) in const [
      ('salesman_sales', 'item_id'),
      ('salesman_payments', 'sale_id'),
      ('salesman_adjustments', 'item_id'),
    ]) {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS ${table}_$column ON $table($column)',
      );
    }
  }

  static Future<void> _applyRound6(Database db) async {
    const additions = {
      'products': {'discount_price_minor_units': 'INTEGER'},
      'bulk_orders': {
        'front_balance_minor_units': 'INTEGER NOT NULL DEFAULT 0',
        'discount_on': 'INTEGER NOT NULL DEFAULT 0',
        'archived_at': 'TEXT',
        'archived_by': 'TEXT',
        'rest_moved_at': 'TEXT',
        'rest_moved_by': 'TEXT',
      },
      'direct_purchases': {
        'void_status': 'TEXT',
        'void_request_id': 'TEXT',
        'void_reason': 'TEXT',
        'void_requested_by': 'TEXT',
        'void_requested_at': 'TEXT',
        'void_decided_by': 'TEXT',
        'void_decided_at': 'TEXT',
      },
    };
    for (final table in additions.entries) {
      final columns = await db.rawQuery('PRAGMA table_info(${table.key})');
      final names = columns.map((c) => c['name']).toSet();
      for (final column in table.value.entries) {
        if (!names.contains(column.key)) {
          await db.execute(
            'ALTER TABLE ${table.key} ADD COLUMN ${column.key} ${column.value}',
          );
        }
      }
    }
    await ensureBerari(db);
  }

  /// Round 5 v52: Berari seed, customer numbers, faktur cities and city_id,
  /// the faktur takes rebuild and payment group ids. Every step is guarded so
  /// a fresh install and an upgrade converge.
  static Future<void> _applyRound5(Database db) async {
    await _seedFixedCustomer(db, 'walk-in', 'Berari');
    await _applyRound5CustomerNumbers(db);
    await _applyRound5C3(db);
    await _applyRound5C4(db);
    await _applyRound5C7(db);
  }

  /// Round 5 B1: puts the fixed walk-in customer back to its one valid state
  /// (named "Berari", live, no phone, numbered). Also run after a JSON
  /// restore, because an older backup can hold the old name or no row.
  static Future<void> ensureBerari(DatabaseExecutor db) async {
    await _seedFixedCustomer(db, 'walk-in', 'Berari');
    await _seedFixedCustomer(db, 'giveaway', 'Home/Giveaway');
    await _applyRound5CustomerNumbers(db);
  }

  /// Round 5 B1: the fixed walk-in customer "Berari" (id 'walk-in').
  static Future<void> _seedFixedCustomer(
    DatabaseExecutor db,
    String id,
    String name,
  ) async {
    final cols = await db.rawQuery('PRAGMA table_info(pos_customers)');
    if (cols.isEmpty) return;
    final rows = await db.query(
      'pos_customers',
      columns: ['id', 'name', 'phone', 'deleted_at'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    final now = DateTime.now().toIso8601String();
    var changed = false;
    if (rows.isEmpty) {
      await db.insert('pos_customers', {
        'id': id,
        'name': name,
        'phone': null,
        'created_at': now,
        'updated_at': now,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      changed = true;
    } else {
      final row = rows.first;
      final updates = <String, Object?>{};
      if (row['name'] != name) updates['name'] = name;
      if (row['phone'] != null) updates['phone'] = null;
      if (row['deleted_at'] != null) updates['deleted_at'] = null;
      if (updates.isNotEmpty) {
        updates['updated_at'] = now;
        await db.update(
          'pos_customers',
          updates,
          where: 'id = ?',
          whereArgs: [id],
        );
        changed = true;
      }
    }
    if (!changed) return;
    final outbox = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' "
      "AND name = 'sync_outbox'",
    );
    if (outbox.isEmpty) return;
    final fresh = await db.query(
      'pos_customers',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (fresh.isEmpty) return;
    await SyncOutbox.upsert(
      db,
      entityType: SyncEntities.posCustomer,
      entityId: id,
      payload: {'customer': fresh.first},
    );
  }

  /// Round 5 A10: give every customer without a number the next one, walk-in
  /// first, then by created_at and id.
  static Future<void> _applyRound5CustomerNumbers(DatabaseExecutor db) async {
    final cols = await db.rawQuery('PRAGMA table_info(pos_customers)');
    if (cols.isEmpty) return;
    final maxRows = await db.rawQuery(
      'SELECT COALESCE(MAX(customer_no), 0) AS m FROM pos_customers',
    );
    var next = ((maxRows.first['m'] as num?)?.toInt() ?? 0) + 1;
    final rows = await db.rawQuery(
      'SELECT id FROM pos_customers WHERE customer_no IS NULL '
      "ORDER BY CASE WHEN id = 'walk-in' THEN 0 ELSE 1 END, "
      'created_at ASC, id ASC',
    );
    for (final r in rows) {
      await db.update(
        'pos_customers',
        {'customer_no': next++},
        where: 'id = ?',
        whereArgs: [r['id']],
      );
    }
  }

  /// Round 5 C3: faktur cities and the city_id column on bulk_customers.
  static Future<void> _applyRound5C3(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS faktur_cities (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');
    await _uniqueName(
      db,
      'faktur_cities_live_name',
      'faktur_cities',
      'lower(name)',
      where: ' WHERE deleted_at IS NULL',
    );
    final bcCols = await db.rawQuery('PRAGMA table_info(bulk_customers)');
    if (bcCols.isNotEmpty && !bcCols.any((c) => c['name'] == 'city_id')) {
      await db.execute('ALTER TABLE bulk_customers ADD COLUMN city_id TEXT');
    }
  }

  /// Round 5 C4: bulk_order_takes rebuild so stock_operation_id is nullable
  /// and kind allows 'LATER' (M3, M9).
  static Future<void> _applyRound5C4(DatabaseExecutor db) async {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'bulk_order_takes'",
    );
    if (tables.isEmpty) return;
    await db.execute('''
      CREATE TABLE bulk_order_takes_new (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL REFERENCES bulk_orders(id),
        line_id TEXT NOT NULL REFERENCES bulk_order_lines(id),
        kind TEXT NOT NULL CHECK (kind IN ('TAKE', 'RETURN', 'LATER')),
        quantity_milliunits INTEGER NOT NULL
          CHECK (quantity_milliunits > 0),
        stock_operation_id TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      INSERT INTO bulk_order_takes_new
        (id, order_id, line_id, kind, quantity_milliunits,
         stock_operation_id, created_by, created_at)
      SELECT id, order_id, line_id, kind, quantity_milliunits,
             stock_operation_id, created_by, created_at
        FROM bulk_order_takes
    ''');
    await db.execute('DROP TABLE bulk_order_takes');
    await db.execute(
      'ALTER TABLE bulk_order_takes_new RENAME TO bulk_order_takes',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_order_takes_line_id '
      'ON bulk_order_takes(line_id)',
    );
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS bulk_order_takes_no_update
      BEFORE UPDATE ON bulk_order_takes
      BEGIN
        SELECT RAISE(ABORT, 'bulk_order_takes is append-only');
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS bulk_order_takes_no_delete
      BEFORE DELETE ON bulk_order_takes
      BEGIN
        SELECT RAISE(ABORT, 'bulk_order_takes is append-only');
      END
    ''');
  }

  /// Round 5 C7: bulk_order_payments.group_id (M6).
  static Future<void> _applyRound5C7(DatabaseExecutor db) async {
    final cols = await db.rawQuery('PRAGMA table_info(bulk_order_payments)');
    if (cols.isEmpty) return;
    if (!cols.any((c) => c['name'] == 'group_id')) {
      await db.execute(
        'ALTER TABLE bulk_order_payments ADD COLUMN group_id TEXT',
      );
    }
  }

  /// Round 4 v51 (I1 bulk-order customer list + price list): the owner's
  /// list of bulk-order customers and their fixed per-product prices. The
  /// upgrade seeds the list from the customers of existing bulk orders
  /// (except walk-in) and enqueues one `bulk_customer` outbox row per
  /// inserted row in the same v51 transaction.
  static Future<void> _applyRound4BulkCustomers(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulk_customers (
        id TEXT PRIMARY KEY,
        customer_id TEXT NOT NULL,
        added_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS bulk_customers_customer '
      'ON bulk_customers(customer_id) WHERE deleted_at IS NULL',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulk_customer_prices (
        id TEXT PRIMARY KEY,
        customer_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        price_minor_units INTEGER NOT NULL CHECK (price_minor_units >= 0),
        updated_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS bulk_customer_prices_pair '
      'ON bulk_customer_prices(customer_id, product_id) '
      'WHERE deleted_at IS NULL',
    );
    final bulkExists = await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' "
      "AND name = 'bulk_orders'",
    );
    if (bulkExists.isEmpty) return;
    final rows = await db.rawQuery('''
      SELECT bo.customer_id AS customer_id,
             MIN(bo.created_by) AS added_by,
             MIN(bo.created_at) AS created_at,
             MAX(bo.updated_at) AS updated_at
      FROM bulk_orders bo
      WHERE bo.customer_id <> 'walk-in'
        AND NOT EXISTS (
          SELECT 1 FROM bulk_customers bc
          WHERE bc.customer_id = bo.customer_id AND bc.deleted_at IS NULL)
      GROUP BY bo.customer_id
    ''');
    for (final row in rows) {
      final id = 'bc:${row['customer_id']}';
      final inserted = <String, Object?>{
        'id': id,
        'customer_id': row['customer_id'],
        'added_by': row['added_by'],
        'created_at': row['created_at'],
        'updated_at': row['updated_at'],
        'deleted_at': null,
      };
      await db.insert('bulk_customers', inserted);
    }
  }

  /// Round 4 v51 (G1 purchase edit + H1 workers' pay): the revision ledger
  /// behind "Edit purchase", the purchase/line columns the editor and the
  /// sync pull need, the append-only workers' pay entries and the cash
  /// purpose tag for payouts. Shared by fresh installs and the v51 upgrade;
  /// every step is guarded so re-runs converge.
  static Future<void> _applyRound4PurchaseEdit(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS purchase_revisions (
        id TEXT PRIMARY KEY,
        purchase_id TEXT NOT NULL,
        revision_no INTEGER NOT NULL,
        old_lines_json TEXT NOT NULL,
        new_lines_json TEXT NOT NULL,
        old_store_id TEXT,
        new_store_id TEXT,
        edited_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        UNIQUE (purchase_id, revision_no)
      )
    ''');
    Future<void> addColumnIfMissing(
      String table,
      String column,
      String ddl,
    ) async {
      final tableExists = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table],
      );
      if (tableExists.isEmpty) return;
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      if (cols.any((c) => c['name'] == column)) return;
      await db.execute('ALTER TABLE $table ADD COLUMN $ddl');
    }

    await addColumnIfMissing('direct_purchases', 'edited_at', 'edited_at TEXT');
    await addColumnIfMissing(
      'direct_purchases',
      'edit_count',
      'edit_count INTEGER NOT NULL DEFAULT 0',
    );
    await addColumnIfMissing(
      'direct_purchase_lines',
      'workers_price_minor_units',
      'workers_price_minor_units INTEGER',
    );
    await addColumnIfMissing('cash_movements', 'purpose', 'purpose TEXT');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS workers_pay_entries (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL CHECK (kind IN
          ('PURCHASE', 'PURCHASE_EDIT', 'BULK_LOAD', 'BULK_RETURN',
           'PAYOUT', 'PAYOUT_VOID')),
        source_id TEXT,
        amount_minor_units INTEGER NOT NULL,
        note TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS workers_pay_entries_created '
      'ON workers_pay_entries(created_at)',
    );
  }

  static Future<void> _createProductImagesTable(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS product_images (
        product_id TEXT NOT NULL,
        image_id TEXT NOT NULL,
        sort_order INTEGER NOT NULL DEFAULT 0,
        jpeg_bytes BLOB NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT,
        PRIMARY KEY (product_id, image_id),
        FOREIGN KEY(product_id) REFERENCES products(id) ON DELETE CASCADE
      )
    ''');
  }

  /// POS eligibility indexes and balance guards shared by fresh installs and
  /// the additive v27 upgrade.
  static Future<void> _createPosInventoryGuards(DatabaseExecutor db) async {
    await db.execute(
      'CREATE INDEX IF NOT EXISTS stores_pos_direct_deduction '
      'ON stores(id) WHERE deleted_at IS NULL AND pos_direct_deduction = 1',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sale_items_stock_store_id '
      'ON sale_items(stock_store_id)',
    );
    // The table predates POS stock deduction and cannot gain a CHECK through
    // ALTER TABLE without rebuilding historical rows. Triggers enforce the same
    // invariant for every writer while keeping the upgrade additive.
    await db.execute('''
        CREATE TRIGGER IF NOT EXISTS store_inventory_nonneg_insert
        BEFORE INSERT ON store_inventory
        WHEN NEW.on_hand_milliunits < 0
        BEGIN
          SELECT RAISE(ABORT, 'Store inventory cannot be negative.');
        END
      ''');
    await db.execute('''
        CREATE TRIGGER IF NOT EXISTS store_inventory_nonneg_update
        BEFORE UPDATE OF on_hand_milliunits ON store_inventory
        WHEN NEW.on_hand_milliunits < 0
        BEGIN
          SELECT RAISE(ABORT, 'Store inventory cannot be negative.');
        END
      ''');
  }

  /// Append-only POS stock movements and the per-stock-row cloud watermark.
  /// Shared by fresh installs and the additive v28 upgrade.
  static Future<void> _createStockMovementSchema(DatabaseExecutor db) async {
    final stockCols = await db.rawQuery('PRAGMA table_info(store_inventory)');
    if (!stockCols.any(
      (column) => column['name'] == 'cloud_on_hand_milliunits',
    )) {
      await db.execute(
        'ALTER TABLE store_inventory ADD COLUMN '
        'cloud_on_hand_milliunits INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!stockCols.any((column) => column['name'] == 'movement_sync_seq')) {
      await db.execute(
        'ALTER TABLE store_inventory ADD COLUMN '
        'movement_sync_seq INTEGER NOT NULL DEFAULT 0',
      );
    }
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_movements (
        id TEXT PRIMARY KEY,
        sale_id TEXT,
        sale_item_id TEXT,
        operation_id TEXT,
        kind TEXT NOT NULL CHECK (kind IN (
          'SALE_DEDUCTION', 'VOID_RESTORATION',
          'ADJUSTMENT_IN', 'ADJUSTMENT_OUT',
          'TRANSFER_OUT', 'TRANSFER_IN',
          'STOCKTAKE_IN', 'STOCKTAKE_OUT',
          'PURCHASE_RECEIPT', 'SALE_RETURN'
        )),
        store_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
        occurred_at TEXT NOT NULL,
        created_at TEXT NOT NULL,
        created_by TEXT,
        cloud_seq INTEGER,
        status TEXT NOT NULL DEFAULT 'PENDING'
          CHECK (status IN ('PENDING', 'APPLIED', 'REJECTED')),
        FOREIGN KEY(sale_id) REFERENCES sales(id),
        FOREIGN KEY(sale_item_id) REFERENCES sale_items(id),
        FOREIGN KEY(operation_id) REFERENCES stock_operations(id),
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(product_id) REFERENCES products(id),
        FOREIGN KEY(created_by) REFERENCES users(id)
      )
    ''');
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS stock_movements_sale_line_kind '
      'ON stock_movements(sale_item_id, kind)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS stock_movements_sale_id '
      'ON stock_movements(sale_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS stock_movements_operation_id '
      'ON stock_movements(operation_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS stock_movements_store_product '
      'ON stock_movements(store_id, product_id, cloud_seq)',
    );
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS stock_movements_cloud_seq '
      'ON stock_movements(cloud_seq) WHERE cloud_seq IS NOT NULL',
    );
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS stock_movements_sale_line_match_insert
      BEFORE INSERT ON stock_movements
      WHEN NEW.kind = 'SALE_DEDUCTION'
        AND NOT EXISTS (
        SELECT 1 FROM sale_items si
        WHERE si.id = NEW.sale_item_id
          AND si.sale_id = NEW.sale_id
          AND si.product_id = NEW.product_id
          AND si.stock_store_id = NEW.store_id
        )
      BEGIN
        SELECT RAISE(ABORT, 'Stock movement must match its original sale line.');
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS stock_movements_restore_requires_deduction
      BEFORE INSERT ON stock_movements
      WHEN NEW.kind = 'VOID_RESTORATION'
        AND NOT EXISTS (
          SELECT 1 FROM stock_movements deduction
          WHERE deduction.sale_item_id = NEW.sale_item_id
            AND deduction.kind = 'SALE_DEDUCTION'
            AND deduction.sale_id = NEW.sale_id
            AND deduction.store_id = NEW.store_id
            AND deduction.product_id = NEW.product_id
            AND deduction.quantity_milliunits = NEW.quantity_milliunits
        )
      BEGIN
        SELECT RAISE(ABORT, 'A void restoration requires its original deduction.');
      END
    ''');
    final movementCols = await db.rawQuery(
      'PRAGMA table_info(stock_movements)',
    );
    if (!movementCols.any((column) => column['name'] == 'status')) {
      await db.execute(
        "ALTER TABLE stock_movements ADD COLUMN status TEXT NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'APPLIED', 'REJECTED'))",
      );
    }
    await _createInventorySyncConflictsTable(db);
  }

  /// Device-local copy of owner-reviewed conflicts. An OPEN rejected sale
  /// remains visible as an inventory reservation until owner reconciliation.
  static Future<void> _createInventorySyncConflictsTable(
    DatabaseExecutor db,
  ) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS inventory_sync_conflicts (
        id TEXT PRIMARY KEY,
        movement_id TEXT NOT NULL,
        sale_id TEXT NOT NULL,
        sale_item_id TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('SALE_DEDUCTION', 'VOID_RESTORATION')),
        store_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        requested_milliunits INTEGER NOT NULL CHECK (requested_milliunits > 0),
        available_milliunits INTEGER,
        reason_code TEXT NOT NULL,
        details TEXT NOT NULL,
        status TEXT NOT NULL CHECK (status IN ('OPEN', 'RESOLVED')),
        resolution_note TEXT,
        resolved_by TEXT,
        resolved_at TEXT,
        created_at TEXT NOT NULL,
        received_at TEXT NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS inventory_sync_conflicts_store_product '
      'ON inventory_sync_conflicts(store_id, product_id, status)',
    );
    final conflictCols = await db.rawQuery(
      'PRAGMA table_info(inventory_sync_conflicts)',
    );
    if (!conflictCols.any(
      (column) => column['name'] == 'counted_on_hand_milliunits',
    )) {
      await db.execute(
        'ALTER TABLE inventory_sync_conflicts ADD COLUMN '
        'counted_on_hand_milliunits INTEGER',
      );
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS inventory_sync_conflicts_sale '
      'ON inventory_sync_conflicts(sale_id, status)',
    );
    await _createInventoryStockAdjustmentsTable(db);
  }

  /// Immutable record of a physical count used to reconcile an offline sale.
  /// The adjustment sequence fences older stock snapshots and composes with
  /// pending local sales without overwriting their provisional projection.
  static Future<void> _createInventoryStockAdjustmentsTable(
    DatabaseExecutor db,
  ) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS inventory_stock_adjustments (
        id TEXT PRIMARY KEY,
        conflict_id TEXT NOT NULL UNIQUE,
        movement_id TEXT NOT NULL,
        sale_id TEXT NOT NULL,
        sale_item_id TEXT NOT NULL,
        store_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        previous_on_hand_milliunits INTEGER NOT NULL
          CHECK (previous_on_hand_milliunits >= 0),
        counted_on_hand_milliunits INTEGER NOT NULL
          CHECK (counted_on_hand_milliunits >= 0),
        adjustment_seq INTEGER NOT NULL UNIQUE CHECK (adjustment_seq > 0),
        resolution_note TEXT NOT NULL,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        received_at TEXT NOT NULL,
        FOREIGN KEY(conflict_id) REFERENCES inventory_sync_conflicts(id),
        FOREIGN KEY(movement_id) REFERENCES stock_movements(id),
        FOREIGN KEY(sale_id) REFERENCES sales(id),
        FOREIGN KEY(sale_item_id) REFERENCES sale_items(id),
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(product_id) REFERENCES products(id),
        FOREIGN KEY(created_by) REFERENCES users(id)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS inventory_stock_adjustments_store_product_seq '
      'ON inventory_stock_adjustments(store_id, product_id, adjustment_seq)',
    );
  }

  /// Schema v31: stock operations (adjustments, transfers, stocktakes) and
  /// the generalized movement ledger. Upgraded databases still carry the
  /// v28 sale-only `stock_movements` shape — sale references NOT NULL and a
  /// two-kind CHECK — which SQLite cannot relax in place, so the table is
  /// rebuilt when the generalized columns are absent. Fresh installs already
  /// have the new shape from [_createStockMovementSchema] and skip the copy.
  static Future<void> _createStockOperationsSchema(DatabaseExecutor db) async {
    // stock_operations must exist BEFORE the stock_movements rebuild below:
    // the generalized movement table carries
    // FOREIGN KEY(operation_id) REFERENCES stock_operations(id), and with
    // foreign_keys=ON the copy INSERT fails with "no such table" if the
    // parent has not been created yet.
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stock_operations (
        id TEXT PRIMARY KEY,
        kind TEXT NOT NULL CHECK (kind IN ('ADJUSTMENT', 'TRANSFER', 'STOCKTAKE', 'PURCHASE_RECEIPT')),
        status TEXT NOT NULL DEFAULT 'DRAFT'
          CHECK (status IN ('DRAFT', 'POSTED', 'CANCELLED')),
        store_id TEXT NOT NULL,
        to_store_id TEXT,
        notes TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        posted_at TEXT,
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(to_store_id) REFERENCES stores(id),
        FOREIGN KEY(created_by) REFERENCES users(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS stocktake_lines (
        operation_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        counted_milliunits INTEGER NOT NULL CHECK (counted_milliunits >= 0),
        system_milliunits INTEGER NOT NULL CHECK (system_milliunits >= 0),
        PRIMARY KEY (operation_id, product_id),
        FOREIGN KEY(operation_id) REFERENCES stock_operations(id),
        FOREIGN KEY(product_id) REFERENCES products(id)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS stock_operations_store '
      'ON stock_operations(store_id, created_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS stocktake_lines_product '
      'ON stocktake_lines(product_id)',
    );

    final movementCols = await db.rawQuery(
      'PRAGMA table_info(stock_movements)',
    );
    final hasOperationId = movementCols.any(
      (column) => column['name'] == 'operation_id',
    );
    if (!hasOperationId) {
      // This rebuild cannot be made safe with PRAGMA legacy_alter_table: the
      // rename rewrites inventory_stock_adjustments' foreign key onto the
      // temporary name either way, and the movement indexes/triggers travel
      // with the renamed table. So the adjustment foreign key is put back
      // before the old table is dropped (otherwise the drop aborts on the
      // dependent rows and the whole upgrade rolls back), and the
      // indexes/triggers are recreated afterwards.
      await db.execute('PRAGMA legacy_alter_table = ON');
      await db.execute(
        'ALTER TABLE stock_movements RENAME TO stock_movements_v28',
      );
      await _createStockMovementSchema(db);
      await db.execute('''
        INSERT INTO stock_movements (
          id, sale_id, sale_item_id, operation_id, kind, store_id, product_id,
          quantity_milliunits, occurred_at, created_at, created_by, cloud_seq,
          status
        )
        SELECT id, sale_id, sale_item_id, NULL, kind, store_id, product_id,
               quantity_milliunits, occurred_at, created_at, created_by,
               cloud_seq, status
        FROM stock_movements_v28
      ''');
      await _rebuildStockAdjustmentsForeignKeyIfDangling(db);
      await db.execute('DROP TABLE stock_movements_v28');
      await _ensureStockMovementIndexesAndTriggers(db);
      await db.execute('PRAGMA legacy_alter_table = OFF');
    }
  }

  /// Rebuilds `inventory_stock_adjustments` when its `movement_id` foreign key
  /// still points at the temporary `stock_movements_v28` table.
  ///
  /// `ALTER TABLE ... RENAME` rewrites `REFERENCES` clauses in dependent tables
  /// whether or not `PRAGMA legacy_alter_table` is set (verified on SQLite
  /// 3.53.1), so the v31 rebuild left the adjustment table pointing at a table
  /// that is dropped moments later. Rebuilding it from the fresh-install DDL is
  /// the only way back. No-op on a healthy table.
  static Future<void> _rebuildStockAdjustmentsForeignKeyIfDangling(
    DatabaseExecutor db,
  ) async {
    final adjustSql = await db.rawQuery(
      "SELECT sql FROM sqlite_master WHERE type = 'table' "
      "AND name = 'inventory_stock_adjustments'",
    );
    if (adjustSql.isEmpty) return;
    final ddl = adjustSql.first['sql'] as String? ?? '';
    if (!ddl.contains('stock_movements_v28')) return;

    await db.execute('PRAGMA legacy_alter_table = ON');
    await db.execute(
      'ALTER TABLE inventory_stock_adjustments '
      'RENAME TO inventory_stock_adjustments_repair',
    );
    await _createInventoryStockAdjustmentsTable(db);
    await db.execute('''
      INSERT INTO inventory_stock_adjustments
      SELECT * FROM inventory_stock_adjustments_repair
    ''');
    await db.execute('DROP TABLE inventory_stock_adjustments_repair');
    await db.execute('PRAGMA legacy_alter_table = OFF');
  }

  /// Recreates any missing stock-movement index or trigger.
  ///
  /// The v31 rebuild calls [_createStockMovementSchema] *before* dropping the
  /// renamed table, so its `CREATE INDEX IF NOT EXISTS` statements are skipped
  /// while the originals still hang off the old table — and are then dropped
  /// with it. Running this after the drop puts them back. No-op when every
  /// object is already present.
  static Future<void> _ensureStockMovementIndexesAndTriggers(
    DatabaseExecutor db,
  ) async {
    final indexes = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'index'",
    )).map((row) => row['name'] as String).toSet();
    final triggers = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'trigger'",
    )).map((row) => row['name'] as String).toSet();

    if (!indexes.contains('stock_movements_sale_line_kind')) {
      await db.execute(
        'CREATE UNIQUE INDEX stock_movements_sale_line_kind '
        'ON stock_movements(sale_item_id, kind)',
      );
    }
    if (!indexes.contains('stock_movements_cloud_seq')) {
      await db.execute(
        'CREATE UNIQUE INDEX stock_movements_cloud_seq '
        'ON stock_movements(cloud_seq) WHERE cloud_seq IS NOT NULL',
      );
    }
    if (!indexes.contains('stock_movements_sale_id')) {
      await db.execute(
        'CREATE INDEX stock_movements_sale_id ON stock_movements(sale_id)',
      );
    }
    if (!indexes.contains('stock_movements_store_product')) {
      await db.execute(
        'CREATE INDEX stock_movements_store_product '
        'ON stock_movements(store_id, product_id, cloud_seq)',
      );
    }
    if (!indexes.contains('stock_operations_store')) {
      await db.execute(
        'CREATE INDEX stock_operations_store '
        'ON stock_operations(store_id, created_at)',
      );
    }
    if (!triggers.contains('stock_movements_sale_line_match_insert')) {
      await db.execute('''
        CREATE TRIGGER stock_movements_sale_line_match_insert
        BEFORE INSERT ON stock_movements
        WHEN NEW.kind = 'SALE_DEDUCTION'
          AND NOT EXISTS (
          SELECT 1 FROM sale_items si
          WHERE si.id = NEW.sale_item_id
            AND si.sale_id = NEW.sale_id
            AND si.product_id = NEW.product_id
            AND si.stock_store_id = NEW.store_id
          )
        BEGIN
          SELECT RAISE(ABORT, 'Stock movement must match its original sale line.');
        END
      ''');
    }
    if (!triggers.contains('stock_movements_restore_requires_deduction')) {
      await db.execute('''
        CREATE TRIGGER stock_movements_restore_requires_deduction
        BEFORE INSERT ON stock_movements
        WHEN NEW.kind = 'VOID_RESTORATION'
          AND NOT EXISTS (
          SELECT 1 FROM stock_movements deduction
          WHERE deduction.sale_item_id = NEW.sale_item_id
            AND deduction.kind = 'SALE_DEDUCTION'
            AND deduction.sale_id = NEW.sale_id
            AND deduction.store_id = NEW.store_id
            AND deduction.product_id = NEW.product_id
            AND deduction.quantity_milliunits = NEW.quantity_milliunits
        )
        BEGIN
          SELECT RAISE(ABORT, 'A void restoration requires its original deduction.');
        END
      ''');
    }
  }

  /// Indexes and the name-uniqueness constraint for the inventory tables.
  /// Kept out of [_createIndexesAndTriggers] because that helper also runs
  /// during upgrades from schema < 23, before `stores` exists.
  static Future<void> _createInventoryIndexes(DatabaseExecutor db) async {
    // Database-level duplicate protection, not just the repository check:
    // live stores may not share a name ignoring case and surrounding
    // whitespace. Tombstoned stores are excluded so a deleted name can be
    // registered again.
    await _uniqueName(
      db,
      'stores_name_unique',
      'stores',
      'LOWER(TRIM(name))',
      where: ' WHERE deleted_at IS NULL',
    );
    // One live stock record per product per store. Partial so a tombstoned
    // row never blocks re-stocking the same pair.
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS store_inventory_pair '
      'ON store_inventory(store_id, product_id) WHERE deleted_at IS NULL',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS store_inventory_store_id '
      'ON store_inventory(store_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS store_inventory_product_id '
      'ON store_inventory(product_id)',
    );
  }

  /// Proof photos are BLOBs in their own table (schema 16), one per movement.
  /// `IF NOT EXISTS` keeps the upgrade idempotent and lets both the migration
  /// and a fresh install share one definition.
  static Future<void> _createCashMovementPhotosTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cash_movement_photos (
        movement_id TEXT PRIMARY KEY,
        jpeg_bytes BLOB NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY(movement_id) REFERENCES cash_movements(id) ON DELETE CASCADE
      )
    ''');
  }

  /// Schema 6 stored quantities as plain integers. Schema 7 keeps the exact
  /// text the cashier typed ("2 boxes and 1 piece") plus a separate numeric
  /// billing quantity in milliunits, so descriptive entries are never forced
  /// into a number. Existing rows keep their values: the integer quantity is
  /// copied into both new columns.
  static Future<void> _rebuildSaleItemsWithFlexibleQuantities(
    Database db,
  ) async {
    final columns = await db.rawQuery('PRAGMA table_info(sale_items)');
    if (columns.any((column) => column['name'] == 'quantity_text')) return;

    await db.execute('''
      CREATE TABLE sale_items_v7 (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        product_name_snapshot TEXT NOT NULL,
        unit_price_snapshot_minor_units INTEGER NOT NULL,
        quantity_text TEXT NOT NULL,
        billing_quantity_milliunits INTEGER,
        line_discount_minor_units INTEGER NOT NULL DEFAULT 0,
        line_total_minor_units INTEGER NOT NULL,
        notes TEXT,
        FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
      )
    ''');
    await db.execute('''
      INSERT INTO sale_items_v7
        (id, sale_id, product_id, product_name_snapshot,
         unit_price_snapshot_minor_units, quantity_text,
         billing_quantity_milliunits, line_discount_minor_units,
         line_total_minor_units, notes)
      SELECT id, sale_id, product_id, product_name_snapshot,
         unit_price_snapshot_minor_units, CAST(quantity AS TEXT),
         quantity * 1000, line_discount_minor_units,
         line_total_minor_units, NULL
      FROM sale_items
    ''');
    await db.execute('DROP TABLE sale_items');
    await db.execute('ALTER TABLE sale_items_v7 RENAME TO sale_items');
  }

  /// Schema 5 added `user_id` with ALTER TABLE, which SQLite cannot attach a
  /// foreign key to. Rebuild the table once so upgraded databases match fresh
  /// installs.
  static Future<void> _rebuildCashMovementsWithUserForeignKey(
    Database db,
  ) async {
    final foreignKeys = await db.rawQuery(
      'PRAGMA foreign_key_list(cash_movements)',
    );
    if (foreignKeys.any((row) => row['table'] == 'users')) return;

    await db.execute('''
      CREATE TABLE cash_movements_v6 (
        id TEXT PRIMARY KEY,
        shift_id TEXT NOT NULL,
        type TEXT NOT NULL,
        amount_minor_units INTEGER NOT NULL,
        reason TEXT,
        created_at TEXT NOT NULL,
        user_id TEXT,
        FOREIGN KEY(shift_id) REFERENCES shifts(id),
        FOREIGN KEY(user_id) REFERENCES users(id)
      )
    ''');
    await db.execute('''
      INSERT INTO cash_movements_v6
        (id, shift_id, type, amount_minor_units, reason, created_at, user_id)
      SELECT id, shift_id, type, amount_minor_units, reason, created_at, user_id
      FROM cash_movements
    ''');
    await db.execute('DROP TABLE cash_movements');
    await db.execute('ALTER TABLE cash_movements_v6 RENAME TO cash_movements');
  }

  /// Creates every index and trigger the current schema expects.
  ///
  /// `_onUpgrade` calls this helper at several points (`<6` through `<10`),
  /// which means it can run while `finance_entries`, `void_requests` or
  /// `sync_outbox` do not exist yet — their tables are only created by later
  /// steps in the same upgrade. Every statement is therefore gated on the
  /// table actually being present; a later call later in the same upgrade
  /// creates whatever was deferred, so every supported path still converges
  /// on the full index/trigger set.
  static Future<void> _createIndexesAndTriggers(DatabaseExecutor db) async {
    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();

    Future<void> indexOn(String table, String sql) async {
      if (tables.contains(table)) await db.execute(sql);
    }

    if (tables.contains('shifts')) {
      try {
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS one_open_shift '
          "ON shifts(status) WHERE status = 'OPEN'",
        );
      } catch (e) {
        AppLogger.warn('WARNING: one_open_shift index failed: $e');
      }
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS prevent_second_open_shift_insert
        BEFORE INSERT ON shifts WHEN NEW.status = 'OPEN'
        AND EXISTS (SELECT 1 FROM shifts WHERE status = 'OPEN')
        BEGIN SELECT RAISE(ABORT, 'A shift is already open'); END
      ''');
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS prevent_second_open_shift_update
        BEFORE UPDATE OF status ON shifts WHEN NEW.status = 'OPEN'
        AND EXISTS (SELECT 1 FROM shifts WHERE status = 'OPEN' AND id != NEW.id)
        BEGIN SELECT RAISE(ABORT, 'A shift is already open'); END
      ''');
    }
    await indexOn(
      'sales',
      'CREATE INDEX IF NOT EXISTS sales_shift_id ON sales(shift_id)',
    );
    await indexOn(
      'sales',
      'CREATE INDEX IF NOT EXISTS sales_created_at ON sales(created_at)',
    );
    await indexOn(
      'sale_items',
      'CREATE INDEX IF NOT EXISTS sale_items_sale_id ON sale_items(sale_id)',
    );
    await indexOn(
      'sale_payments',
      'CREATE INDEX IF NOT EXISTS sale_payments_sale_id '
          'ON sale_payments(sale_id)',
    );
    await indexOn(
      'audit_logs',
      'CREATE INDEX IF NOT EXISTS audit_logs_created_at '
          'ON audit_logs(created_at)',
    );
    await indexOn(
      'cash_movements',
      'CREATE INDEX IF NOT EXISTS cash_movements_shift_id '
          'ON cash_movements(shift_id)',
    );
    await indexOn(
      'void_requests',
      'CREATE INDEX IF NOT EXISTS void_requests_sale_id '
          'ON void_requests(sale_id)',
    );
    await indexOn(
      'void_requests',
      'CREATE INDEX IF NOT EXISTS void_requests_status '
          'ON void_requests(status)',
    );
    await indexOn(
      'sync_outbox',
      'CREATE INDEX IF NOT EXISTS sync_outbox_pending '
          'ON sync_outbox(synced_at)',
    );
    // The quarantine index needs the v24 `status` column, which does not
    // exist yet on mid-upgrade calls — only create it once the column is
    // there (fresh installs have it in the CREATE TABLE; upgrades get it in
    // the <24 block, which also creates this index itself).
    final outboxCols = await db.rawQuery('PRAGMA table_info(sync_outbox)');
    if (outboxCols.any((column) => column['name'] == 'status')) {
      await indexOn(
        'sync_outbox',
        'CREATE INDEX IF NOT EXISTS sync_outbox_quarantined '
            "ON sync_outbox(status) WHERE status = 'quarantined'",
      );
    }
    await indexOn(
      'picklist_items',
      'CREATE INDEX IF NOT EXISTS picklist_items_picklist_id '
          'ON picklist_items(picklist_id)',
    );
    await _createShiftCashierGuards(db);
  }

  /// A drawer belongs to an account. A pulled shift could otherwise name an
  /// operator this file has never heard of, and the ledger then showed a blank
  /// cashier for the whole session.
  ///
  /// This is enforced with guards rather than a `cashier_id` foreign key:
  /// SQLite cannot attach one with ALTER TABLE, and rebuilding `shifts` is not
  /// an option because `sales` and `cash_movements` reference it — dropping it
  /// fails the deferred foreign key check at COMMIT even once the copy is
  /// renamed back into place. The guards apply the same rule on the way in and
  /// leave every stored row untouched.
  ///
  /// The empty cashier stays allowed: it is the placeholder the pull writes
  /// when a sale lands before its drawer, and it is replaced when the shift row
  /// itself arrives.
  static Future<void> _createShiftCashierGuards(DatabaseExecutor db) async {
    final tables = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((row) => row['name'] as String).toSet();
    if (!tables.contains('shifts') || !tables.contains('users')) return;
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS shifts_cashier_must_exist_insert
      BEFORE INSERT ON shifts WHEN NEW.cashier_id != ''
      AND NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.cashier_id)
      BEGIN SELECT RAISE(ABORT, 'shifts.cashier_id must reference a known user'); END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS shifts_cashier_must_exist_update
      BEFORE UPDATE OF cashier_id ON shifts WHEN NEW.cashier_id != ''
      AND NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.cashier_id)
      BEGIN SELECT RAISE(ABORT, 'shifts.cashier_id must reference a known user'); END
    ''');
  }

  static Future<void> _onCreate(Database db, int version) async {
    final batch = db.batch();

    batch.execute('''
      CREATE TABLE users (
        id TEXT PRIMARY KEY,
        username TEXT UNIQUE NOT NULL,
        password_hash TEXT NOT NULL,
        salt TEXT NOT NULL,
        cloud_pw_hash TEXT,
        cloud_pw_salt TEXT,
        role TEXT NOT NULL,
        is_active INTEGER NOT NULL DEFAULT 1,
        permissions TEXT NOT NULL DEFAULT '[]',
        is_demo INTEGER NOT NULL DEFAULT 0,
        deleted_at TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT
      )
    ''');

    batch.execute('''
      CREATE TABLE products (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        code TEXT UNIQUE NOT NULL,
        category TEXT,
        unit TEXT NOT NULL,
        selling_price_minor_units INTEGER NOT NULL,
        bought_price_minor_units INTEGER NOT NULL DEFAULT 0,
        workers_price_minor_units INTEGER NOT NULL DEFAULT 0
          CHECK (workers_price_minor_units >= 0),
        weight_text TEXT,
        description_text TEXT,
        image_id TEXT,
        pack_units_json TEXT,
        is_active INTEGER NOT NULL DEFAULT 1,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE devices (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        platform TEXT NOT NULL,
        license_key TEXT,
        last_sync_at TEXT
      )
    ''');

    batch.execute('''
      CREATE TABLE shifts (
        id TEXT PRIMARY KEY,
        cashier_id TEXT NOT NULL,
        opening_cash_minor_units INTEGER NOT NULL,
        closing_cash_minor_units INTEGER,
        expected_cash_minor_units INTEGER,
        status TEXT NOT NULL,
        opened_at TEXT NOT NULL,
        closed_at TEXT
      )
    ''');

    batch.execute('''
      CREATE TABLE cash_movements (
        id TEXT PRIMARY KEY,
        shift_id TEXT NOT NULL,
        type TEXT NOT NULL,
        amount_minor_units INTEGER NOT NULL,
        reason TEXT,
        created_at TEXT NOT NULL,
        user_id TEXT,
        photo TEXT,
        FOREIGN KEY(shift_id) REFERENCES shifts(id),
        FOREIGN KEY(user_id) REFERENCES users(id)
      )
    ''');

    batch.execute('''
      CREATE TABLE cash_movement_photos (
        movement_id TEXT PRIMARY KEY,
        jpeg_bytes BLOB NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY(movement_id) REFERENCES cash_movements(id) ON DELETE CASCADE
      )
    ''');

    batch.execute('''
      CREATE TABLE sales (
        id TEXT PRIMARY KEY,
        receipt_number TEXT UNIQUE NOT NULL,
        cashier_id TEXT NOT NULL,
        device_id TEXT NOT NULL,
        shift_id TEXT NOT NULL,
        customer_name TEXT,
        customer_id TEXT,
        payment_method TEXT NOT NULL DEFAULT 'CASH',
        subtotal_minor_units INTEGER NOT NULL,
        discount_minor_units INTEGER NOT NULL,
        total_minor_units INTEGER NOT NULL,
        amount_paid_minor_units INTEGER NOT NULL,
        change_minor_units INTEGER NOT NULL,
        status TEXT NOT NULL,
        void_reason TEXT,
        voided_at TEXT,
        voided_by TEXT,
        voided_shift_id TEXT,
        created_at TEXT NOT NULL,
        synced_at TEXT,
        FOREIGN KEY(cashier_id) REFERENCES users(id),
        FOREIGN KEY(device_id) REFERENCES devices(id),
        FOREIGN KEY(shift_id) REFERENCES shifts(id)
      )
    ''');

    batch.execute('''
      CREATE TABLE sale_items (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        stock_store_id TEXT,
        product_name_snapshot TEXT NOT NULL,
        unit_price_snapshot_minor_units INTEGER NOT NULL,
        quantity_text TEXT NOT NULL,
        billing_quantity_milliunits INTEGER,
        unit_factor_milliunits INTEGER,
        line_discount_minor_units INTEGER NOT NULL DEFAULT 0,
        line_total_minor_units INTEGER NOT NULL,
        notes TEXT,
        FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
      )
    ''');

    // Mixed payments (schema 35): the tender allocation behind each sale.
    batch.execute('''
      CREATE TABLE sale_payments (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
        amount_minor_units INTEGER NOT NULL CHECK (amount_minor_units > 0),
        created_at TEXT NOT NULL,
        FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE
      )
    ''');

    // Customer credit (schema 36): the receivables directory and the
    // append-only repayment ledger.
    batch.execute('''
      CREATE TABLE pos_customers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        phone TEXT,
        customer_no INTEGER,
        notes TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT,
        deleted_at TEXT
      )
    ''');

    batch.execute(creditRepaymentsDdl);
    batch.execute(
      'CREATE INDEX IF NOT EXISTS credit_repayments_customer_id '
      'ON credit_repayments(customer_id)',
    );

    batch.execute('''
      CREATE TABLE void_requests (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        requested_by TEXT NOT NULL,
        reason TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'PENDING',
        created_at TEXT NOT NULL,
        decided_by TEXT,
        decided_at TEXT,
        FOREIGN KEY(sale_id) REFERENCES sales(id),
        FOREIGN KEY(requested_by) REFERENCES users(id),
        FOREIGN KEY(decided_by) REFERENCES users(id)
      )
    ''');

    // Warehouse Picklists (schema 20): independent of Sales/Shifts/Finance.
    batch.execute('''
      CREATE TABLE picklists (
        id TEXT PRIMARY KEY,
        customer_name TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'PENDING',
        created_by TEXT NOT NULL,
        sale_id TEXT,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');

    // Picklist -> sale link (schema 40): upgraded databases get this index
    // from the v40/v41 steps; fresh installs must match them.
    batch.execute(
      'CREATE INDEX IF NOT EXISTS picklists_sale_id ON picklists(sale_id)',
    );

    batch.execute('''
      CREATE TABLE picklist_items (
        id TEXT PRIMARY KEY,
        picklist_id TEXT NOT NULL,
        product_name TEXT NOT NULL,
        requested_qty INTEGER NOT NULL,
        taken_qty INTEGER NOT NULL DEFAULT 0,
        unit TEXT,
        unit_price_minor_units INTEGER NOT NULL DEFAULT 0,
        line_total_minor_units INTEGER NOT NULL DEFAULT 0,
        pickup_milliunits INTEGER,
        pickup_store_id TEXT,
        updated_at TEXT NOT NULL,
        deleted_at TEXT,
        FOREIGN KEY(picklist_id) REFERENCES picklists(id) ON DELETE CASCADE
      )
    ''');

    // Reusable customer directory for the Warehouse create form (schema 21).
    // Independent of the ledger customers/users tables — it only names who a
    // picklist is for, so it never touches Sales or Finance.
    batch.execute('''
      CREATE TABLE picklist_customers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        phone TEXT,
        created_at TEXT NOT NULL
      )
    ''');

    await _createProductImagesTable(db);

    // Inventory foundation (schema 25): stores and per-store stock. Kept
    // independent of Sales/Shifts/Finance like the picklists — nothing here
    // points at those tables.
    batch.execute('''
      CREATE TABLE stores (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        code TEXT UNIQUE,
        pos_direct_deduction INTEGER NOT NULL DEFAULT 0
          CHECK (pos_direct_deduction IN (0, 1)),
        auto_picklist INTEGER NOT NULL DEFAULT 0
          CHECK (auto_picklist IN (0, 1)),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');

    batch.execute('''
      CREATE TABLE product_categories (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        archived INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE store_inventory (
        id TEXT PRIMARY KEY,
        store_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        on_hand_milliunits INTEGER NOT NULL DEFAULT 0,
        cloud_on_hand_milliunits INTEGER NOT NULL DEFAULT 0,
        reorder_milliunits INTEGER NOT NULL DEFAULT 0,
        movement_sync_seq INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT,
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(product_id) REFERENCES products(id)
      )
    ''');

    batch.execute('''
      CREATE TABLE audit_logs (
        id TEXT PRIMARY KEY,
        user_id TEXT,
        action TEXT NOT NULL,
        details TEXT,
        created_at TEXT NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE counters (
        name TEXT PRIMARY KEY,
        value INTEGER NOT NULL
      )
    ''');

    batch.execute('''
      CREATE TABLE settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');

    // Transactional outbox: every business write appends a row here inside the
    // same transaction, and a background worker drains it to the cloud when a
    // SyncBackend is configured. Rows survive restarts and offline periods.
    batch.execute('''
      CREATE TABLE sync_outbox (
        id TEXT PRIMARY KEY,
        entity_type TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        operation TEXT NOT NULL,
        payload TEXT NOT NULL,
        created_at TEXT NOT NULL,
        synced_at TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        last_error TEXT,
        quarantined_at TEXT,
        next_attempt_at TEXT,
        attempt_count INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await batch.commit(noResult: true);
    await _ensureOutboxBackoffColumns(db);
    await _createIndexesAndTriggers(db);
    await _createInventoryIndexes(db);
    await _createPosInventoryGuards(db);
    await _createStockMovementSchema(db);
    await _createStockOperationsSchema(db);
    await _createProcurementSchema(db);
    await _createDirectPurchaseSchema(db);
    await _applyCostFoundation(db);
    await _applyCollectLater(db);
    await _applyBulkOrders(db);
    await _applyShopProfile(db);
    await _applyRound3(db);
    await _applyRound4PurchaseEdit(db);
    await _applyRound4BulkCustomers(db);
    await _applyRound5(db);
    await _applyRound6(db);
    await _applySalesman(db);
  }

  /// Schema v46 (F1): collect-later header flag, append-only pickup ledger and
  /// the sale-item link used by auto-picklists. Every step is guarded so a
  /// fresh install (which creates the base tables without these columns), a
  /// v45 upgrade, and a partly-migrated database all converge.
  static Future<void> _applyCollectLater(DatabaseExecutor db) async {
    Future<void> addColumnIfMissing(
      String table,
      String column,
      String ddl,
    ) async {
      final tableExists = await db.rawQuery(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        [table],
      );
      if (tableExists.isEmpty) return;
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      if (cols.any((c) => c['name'] == column)) return;
      await db.execute('ALTER TABLE $table ADD COLUMN $ddl');
    }

    await addColumnIfMissing(
      'sales',
      'collect_later',
      'collect_later INTEGER NOT NULL DEFAULT 0 CHECK (collect_later IN (0,1))',
    );
    await addColumnIfMissing(
      'picklist_items',
      'sale_item_id',
      'sale_item_id TEXT',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sale_pickups (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        sale_item_id TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('PICKUP', 'CANCEL')),
        quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
        refund_minor_units INTEGER NOT NULL DEFAULT 0
          CHECK (refund_minor_units >= 0),
        refund_method TEXT CHECK (refund_method IN ('CASH', 'BANK', 'LOAN')),
        shift_id TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        note TEXT,
        FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE,
        FOREIGN KEY(sale_item_id) REFERENCES sale_items(id) ON DELETE CASCADE,
        FOREIGN KEY(shift_id) REFERENCES shifts(id)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sale_pickups_sale_id '
      'ON sale_pickups(sale_id, created_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS sale_pickups_sale_item_id '
      'ON sale_pickups(sale_item_id, kind)',
    );
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS sale_pickups_no_update
      BEFORE UPDATE ON sale_pickups
      BEGIN
        SELECT RAISE(ABORT, 'sale_pickups is append-only');
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS sale_pickups_no_delete
      BEFORE DELETE ON sale_pickups
      BEGIN
        SELECT RAISE(ABORT, 'sale_pickups is append-only');
      END
    ''');
    // v46 also relaxes the void-restoration trigger for collect-later lines:
    // a void after a partial cancellation restores only the remainder of the
    // original deduction (the cancelled part came back via PICKUP_CANCEL).
    // An older v45 database still carries the strict trigger, so replace it
    // once when its SQL lacks the CANCEL-aware branch.
    final restoreTriggers = await db.rawQuery(
      "SELECT sql FROM sqlite_master WHERE type = 'trigger' "
      "AND name = 'stock_movements_restore_requires_deduction'",
    );
    final restoreSql = restoreTriggers.isEmpty
        ? ''
        : ((restoreTriggers.single['sql'] as String?) ?? '');
    if (restoreSql.isNotEmpty && !restoreSql.contains("'CANCEL'")) {
      await db.execute(
        'DROP TRIGGER IF EXISTS stock_movements_restore_requires_deduction',
      );
      await db.execute('''
        CREATE TRIGGER stock_movements_restore_requires_deduction
        BEFORE INSERT ON stock_movements
        WHEN NEW.kind = 'VOID_RESTORATION'
          AND NOT EXISTS (
          SELECT 1 FROM stock_movements deduction
          WHERE deduction.sale_item_id = NEW.sale_item_id
            AND deduction.kind = 'SALE_DEDUCTION'
            AND deduction.sale_id = NEW.sale_id
            AND deduction.store_id = NEW.store_id
            AND deduction.product_id = NEW.product_id
            AND (
              deduction.quantity_milliunits = NEW.quantity_milliunits
              OR deduction.quantity_milliunits = NEW.quantity_milliunits
                + COALESCE((
                  SELECT SUM(c.quantity_milliunits) FROM sale_pickups c
                  WHERE c.sale_item_id = NEW.sale_item_id
                    AND c.kind = 'CANCEL'
                ), 0)
            )
        )
        BEGIN
          SELECT RAISE(ABORT, 'A void restoration requires its original deduction.');
        END
      ''');
    }
  }

  static Future<void> _applyReviewFixes(DatabaseExecutor db) async {
    final cols = await db.rawQuery('PRAGMA table_info(picklist_items)');
    if (cols.isNotEmpty &&
        !cols.any((row) => row['name'] == 'pickup_milliunits')) {
      await db.execute(
        'ALTER TABLE picklist_items ADD COLUMN pickup_milliunits INTEGER',
      );
    }
    if (cols.isNotEmpty &&
        !cols.any((row) => row['name'] == 'pickup_store_id')) {
      await db.execute(
        'ALTER TABLE picklist_items ADD COLUMN pickup_store_id TEXT',
      );
    }
    final customerCols = await db.rawQuery('PRAGMA table_info(pos_customers)');
    if (!customerCols.any((row) => row['name'] == 'customer_no')) {
      await db.execute(
        'ALTER TABLE pos_customers ADD COLUMN customer_no INTEGER',
      );
    }
  }

  /// Schema v49 (F3 printing): the owner's optional shop header. One row at
  /// most (`id = 'shop'`). Shared by fresh installs and the v48 upgrade.
  static Future<void> _applyShopProfile(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS shop_profile (
        id TEXT PRIMARY KEY CHECK (id = 'shop'),
        name TEXT,
        phone TEXT,
        address TEXT,
        tin TEXT,
        footer_note TEXT,
        logo_base64 TEXT,
        updated_at TEXT NOT NULL,
        updated_by TEXT
      )
    ''');
  }

  /// Schema v50 (Round 3 data). Additive only: new columns are guarded so
  /// fresh installs (where some are already in the CREATE TABLE) and v49
  /// upgrades converge on the same schema.
  static Future<void> _applyRound3(DatabaseExecutor db) async {
    Future<void> addColumn(String table, String column, String ddl) async {
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      // Minimal historical fixtures may not carry every table yet; the
      // column is added when its table exists.
      if (cols.isEmpty) return;
      if (cols.any((c) => c['name'] == column)) return;
      await db.execute('ALTER TABLE $table ADD COLUMN $ddl');
    }

    await addColumn(
      'products',
      'workers_price_minor_units',
      'workers_price_minor_units INTEGER NOT NULL DEFAULT 0 '
          'CHECK (workers_price_minor_units >= 0)',
    );
    await addColumn('bulk_orders', 'paid_step_at', 'paid_step_at TEXT');
    await addColumn('bulk_orders', 'paid_step_by', 'paid_step_by TEXT');

    await addColumn(
      'cash_movements',
      'void_status',
      "void_status TEXT CHECK (void_status IN ('PENDING', 'APPROVED', "
          "'REJECTED'))",
    );
    await addColumn('cash_movements', 'void_reason', 'void_reason TEXT');
    await addColumn(
      'cash_movements',
      'void_requested_by',
      'void_requested_by TEXT',
    );
    await addColumn(
      'cash_movements',
      'void_requested_at',
      'void_requested_at TEXT',
    );
    await addColumn('cash_movements', 'voided_by', 'voided_by TEXT');
    await addColumn('cash_movements', 'voided_at', 'voided_at TEXT');

    await addColumn('sales', 'edited_at', 'edited_at TEXT');
    await addColumn(
      'sales',
      'edit_count',
      'edit_count INTEGER NOT NULL DEFAULT 0',
    );

    await db.execute('''
      CREATE TABLE IF NOT EXISTS sale_revisions (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        revision_no INTEGER NOT NULL,
        edited_by TEXT NOT NULL,
        edited_at TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('ITEMS', 'PAYMENTS', 'RETURN')),
        before_json TEXT NOT NULL,
        after_json TEXT NOT NULL,
        note TEXT,
        UNIQUE (sale_id, revision_no)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS sale_payment_changes (
        id TEXT PRIMARY KEY,
        sale_id TEXT NOT NULL,
        revision_id TEXT NOT NULL,
        method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK', 'LOAN')),
        delta_minor_units INTEGER NOT NULL CHECK (delta_minor_units <> 0),
        created_at TEXT NOT NULL,
        user_id TEXT NOT NULL
      )
    ''');
  }

  /// Schema v48 (F2 bulk orders): a big sale paid later. Orders and lines
  /// are mutable (owner edits, check/release/cancel stamps); takes and
  /// payments are append-only ledgers like `sale_pickups`. Every statement
  /// is IF NOT EXISTS / guarded so fresh installs, v47 upgrades and
  /// re-runs all converge.
  static Future<void> _applyBulkOrders(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulk_orders (
        id TEXT PRIMARY KEY,
        order_no INTEGER,
        customer_id TEXT NOT NULL REFERENCES pos_customers(id),
        store_id TEXT NOT NULL REFERENCES stores(id),
        status TEXT NOT NULL DEFAULT 'OPEN'
          CHECK (status IN ('OPEN', 'CANCELLED')),
        note TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        checked_at TEXT,
        checked_by TEXT,
        released_at TEXT,
        released_by TEXT,
        cancelled_at TEXT,
        cancelled_by TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulk_order_lines (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL REFERENCES bulk_orders(id) ON DELETE CASCADE,
        line_no INTEGER NOT NULL,
        product_id TEXT NOT NULL REFERENCES products(id),
        product_name_snapshot TEXT NOT NULL,
        unit_label TEXT,
        unit_factor_milliunits INTEGER NOT NULL,
        quantity_milliunits INTEGER NOT NULL
          CHECK (quantity_milliunits > 0),
        list_price_minor_units INTEGER NOT NULL
          CHECK (list_price_minor_units >= 0),
        unit_price_minor_units INTEGER NOT NULL
          CHECK (unit_price_minor_units >= 0),
        workers_price_minor_units INTEGER NOT NULL DEFAULT 0
          CHECK (workers_price_minor_units >= 0),
        unit_cost_mm INTEGER,
        cancelled_milliunits INTEGER NOT NULL DEFAULT 0
          CHECK (cancelled_milliunits >= 0),
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        deleted_at TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulk_order_takes (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL REFERENCES bulk_orders(id),
        line_id TEXT NOT NULL REFERENCES bulk_order_lines(id),
        kind TEXT NOT NULL CHECK (kind IN ('TAKE', 'RETURN', 'LATER')),
        quantity_milliunits INTEGER NOT NULL
          CHECK (quantity_milliunits > 0),
        stock_operation_id TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS bulk_order_payments (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL REFERENCES bulk_orders(id),
        kind TEXT NOT NULL CHECK (kind IN ('PAYMENT', 'REFUND')),
        method TEXT NOT NULL CHECK (method IN ('CASH', 'BANK')),
        amount_minor_units INTEGER NOT NULL
          CHECK (amount_minor_units > 0),
        items_part_minor_units INTEGER NOT NULL
          CHECK (items_part_minor_units >= 0),
        workers_part_minor_units INTEGER NOT NULL
          CHECK (workers_part_minor_units >= 0),
        shift_id TEXT,
        group_id TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        CHECK (
          items_part_minor_units + workers_part_minor_units
            = amount_minor_units
        )
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_orders_customer_id '
      'ON bulk_orders(customer_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_orders_status_checked '
      'ON bulk_orders(status, checked_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_order_lines_order_id '
      'ON bulk_order_lines(order_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_order_takes_line_id '
      'ON bulk_order_takes(line_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_order_payments_order_id '
      'ON bulk_order_payments(order_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS bulk_order_payments_shift_id '
      'ON bulk_order_payments(shift_id)',
    );
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS bulk_order_takes_no_update
      BEFORE UPDATE ON bulk_order_takes
      BEGIN
        SELECT RAISE(ABORT, 'bulk_order_takes is append-only');
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS bulk_order_takes_no_delete
      BEFORE DELETE ON bulk_order_takes
      BEGIN
        SELECT RAISE(ABORT, 'bulk_order_takes is append-only');
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS bulk_order_payments_no_update
      BEFORE UPDATE ON bulk_order_payments
      BEGIN
        SELECT RAISE(ABORT, 'bulk_order_payments is append-only');
      END
    ''');
    await db.execute('''
      CREATE TRIGGER IF NOT EXISTS bulk_order_payments_no_delete
      BEFORE DELETE ON bulk_order_payments
      BEGIN
        SELECT RAISE(ABORT, 'bulk_order_payments is append-only');
      END
    ''');
  }

  /// Schema v45 (cost foundation): additive cost columns plus the one-time
  /// average-cost seed. Every step is guarded so it is safe on a fresh
  /// install (where the CREATE TABLEs already ran without these columns),
  /// on a v44 upgrade, and on a database that somehow carries some of the
  /// columns already.
  ///
  /// Columns:
  ///  * `products.avg_cost_mm` — weighted-average cost per smallest unit,
  ///    in milli-minor units (CostMath.costMm scale). Server is the
  ///    authority once synced; locally maintained by the posting paths.
  ///  * `sale_items.unit_cost_mm` — the product's average cost snapshot at
  ///    sale time. NULL = unknown (pre-v45 rows).
  ///  * `stock_movements.unit_cost_mm` — the cost the movement carried.
  ///  * `stock_operations.source_kind`/`source_id` — reserved for the
  ///    Phase-4 source linkage; added now so v45 is the only stock-table
  ///    change.
  ///  * settings `profit_tracking_started_at` — written once, marks the
  ///    moment cost-aware profit reporting begins.
  static Future<void> _applyCostFoundation(DatabaseExecutor db) async {
    Future<void> addColumnIfMissing(
      String table,
      String column,
      String ddl,
    ) async {
      final cols = await db.rawQuery('PRAGMA table_info($table)');
      if (cols.any((c) => c['name'] == column)) return;
      await db.execute('ALTER TABLE $table ADD COLUMN $ddl');
    }

    await addColumnIfMissing('products', 'avg_cost_mm', 'avg_cost_mm INTEGER');
    await addColumnIfMissing(
      'sale_items',
      'unit_cost_mm',
      'unit_cost_mm INTEGER',
    );
    await addColumnIfMissing(
      'stock_movements',
      'unit_cost_mm',
      'unit_cost_mm INTEGER',
    );
    await addColumnIfMissing(
      'stock_operations',
      'source_kind',
      'source_kind TEXT',
    );
    await addColumnIfMissing('stock_operations', 'source_id', 'source_id TEXT');

    await _seedAverageCosts(db);
    // Hand-built minimal fixtures (e.g. the stock-operations migration
    // test) skip the early schema steps that create `settings`; a real
    // database at v44 always has it.
    final settingsTable = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'settings'",
    );
    if (settingsTable.isNotEmpty) {
      await db.insert('settings', {
        'key': 'profit_tracking_started_at',
        'value': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  /// Re-runs the v45 average-cost seed. Backup restore calls this for
  /// pre-v45 backups whose product rows carry no `avg_cost_mm`.
  static Future<void> reseedAverageCosts(DatabaseExecutor db) =>
      _seedAverageCosts(db);

  /// Seeds `products.avg_cost_mm` for every product: the newest purchase
  /// line's cost (direct purchases and posted receipts, same ordering and
  /// direct-purchase tie rule as
  /// [DirectPurchaseRepository.lastUnitCostPerSmallestUnitMm]), else the
  /// bought price converted through the biggest-unit factor, else NULL
  /// (a bought price of 0 means unknown, not free).
  static Future<void> _seedAverageCosts(DatabaseExecutor db) async {
    final products = await db.query(
      'products',
      columns: ['id', 'pack_units_json', 'bought_price_minor_units'],
    );
    for (final product in products) {
      final productId = product['id'] as String;
      final packs = Product.packUnitsFromJson(product['pack_units_json']);
      final biggestFactor = Product.unitFactorMilliunitsForChain(0, packs);

      int? costMm;
      final direct = await db.rawQuery(
        'SELECT l.unit_cost_minor_units AS cost, '
        'l.unit_factor_milliunits AS factor, '
        'p.purchased_at AS occurred_at, p.created_at AS created_at '
        'FROM direct_purchase_lines l '
        'JOIN direct_purchases p ON p.id = l.purchase_id '
        'WHERE l.product_id = ? '
        'ORDER BY p.purchased_at DESC, p.created_at DESC, l.line_no DESC '
        'LIMIT 1',
        [productId],
      );
      final receipts = await db.rawQuery(
        'SELECT l.unit_cost_minor_units AS cost, '
        'r.received_at AS occurred_at, r.created_at AS created_at '
        'FROM purchase_receipt_lines l '
        'JOIN purchase_receipts r ON r.id = l.receipt_id '
        'WHERE l.product_id = ? '
        'ORDER BY r.received_at DESC, r.created_at DESC, l.rowid DESC '
        'LIMIT 1',
        [productId],
      );

      Map<String, Object?>? best;
      var bestOccurred = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      var bestCreated = bestOccurred;
      for (final row in [
        if (direct.isNotEmpty) {...direct.first, 'is_direct': true},
        if (receipts.isNotEmpty) {...receipts.first, 'is_direct': false},
      ]) {
        final occurred =
            DateTime.tryParse(row['occurred_at'] as String? ?? '')?.toUtc() ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
        final created =
            DateTime.tryParse(row['created_at'] as String? ?? '')?.toUtc() ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
        final newer =
            best == null ||
            occurred.isAfter(bestOccurred) ||
            (occurred.isAtSameMomentAs(bestOccurred) &&
                created.isAfter(bestCreated));
        if (newer) {
          best = row;
          bestOccurred = occurred;
          bestCreated = created;
        }
      }
      if (best != null) {
        var factor = best['factor'] == null
            ? null
            : (best['factor'] as num).toInt();
        if (factor == null || !(best['is_direct'] as bool)) {
          factor = biggestFactor;
        }
        if (factor > 0) {
          costMm = CostMath.costMmFromBilled(
            (best['cost'] as num).toInt(),
            factor,
          );
        }
      }
      if (costMm == null) {
        final bought =
            (product['bought_price_minor_units'] as num?)?.toInt() ?? 0;
        if (bought > 0 && biggestFactor > 0) {
          costMm = CostMath.costMmFromBilled(bought, biggestFactor);
        }
      }
      if (costMm != null) {
        await db.update(
          'products',
          {'avg_cost_mm': costMm},
          where: 'id = ?',
          whereArgs: [productId],
        );
      }
    }
  }

  /// Schema v32: procurement — suppliers, purchase orders with immutable
  /// ordered lines once submitted, and immutable posted receipts whose
  /// stock effect is carried by a PURCHASE_RECEIPT stock operation.
  ///
  /// Integrity rules enforced here (and mirrored in the repository):
  ///  * quantities are non-negative milliunits, money non-negative minor
  ///    units — CHECK constraints, never floats;
  ///  * `received_milliunits <= ordered_milliunits` per order line, so a
  ///    receipt can never over-receive even if the repository check is
  ///    bypassed;
  ///  * one receipt line per order line per receipt (UNIQUE), so replayed
  ///    or duplicated submissions converge instead of double-posting;
  ///  * receipts only exist POSTED — there is no draft state to corrupt;
  ///  * archived suppliers keep their rows (orders/receipts reference
  ///    them) but `archived_at` blocks new purchase orders.
  static Future<void> _createProcurementSchema(DatabaseExecutor db) async {
    // stock_operations.kind CHECK predates purchase receipts; rebuild the
    // header table preserving rows, lines and movements reference it by id.
    final opCols = await db.rawQuery('PRAGMA table_info(stock_operations)');
    final kindCheck = opCols.any((c) => c['name'] == 'kind');
    if (kindCheck) {
      final ddl = await db.rawQuery(
        "SELECT sql FROM sqlite_master WHERE type='table' "
        "AND name='stock_operations'",
      );
      final sql = (ddl.isEmpty ? '' : ddl.first['sql'] as String? ?? '');
      if (!sql.contains('PURCHASE_RECEIPT')) {
        // legacy_alter_table stops SQLite rewriting stock_movements' FK to
        // the temporary name; the recreated table keeps the canonical name.
        await db.execute('PRAGMA legacy_alter_table = ON');
        await db.execute(
          'ALTER TABLE stock_operations RENAME TO stock_operations_v31',
        );
        await db.execute('''
          CREATE TABLE stock_operations (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL CHECK (kind IN ('ADJUSTMENT', 'TRANSFER',
              'STOCKTAKE', 'PURCHASE_RECEIPT')),
            status TEXT NOT NULL DEFAULT 'DRAFT'
              CHECK (status IN ('DRAFT', 'POSTED', 'CANCELLED')),
            store_id TEXT NOT NULL,
            to_store_id TEXT,
            notes TEXT,
            created_by TEXT NOT NULL,
            created_at TEXT NOT NULL,
            posted_at TEXT,
            FOREIGN KEY(store_id) REFERENCES stores(id),
            FOREIGN KEY(to_store_id) REFERENCES stores(id),
            FOREIGN KEY(created_by) REFERENCES users(id)
          )
        ''');
        await db.execute('''
          INSERT INTO stock_operations
          SELECT * FROM stock_operations_v31
        ''');
        await db.execute('DROP TABLE stock_operations_v31');
        await db.execute('PRAGMA legacy_alter_table = OFF');
      }
    }

    await db.execute('''
      CREATE TABLE IF NOT EXISTS suppliers (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL CHECK (length(TRIM(name)) > 0),
        contact_person TEXT,
        phone TEXT,
        email TEXT,
        address TEXT,
        notes TEXT,
        archived_at TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY(created_by) REFERENCES users(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS purchase_orders (
        id TEXT PRIMARY KEY,
        supplier_id TEXT NOT NULL,
        store_id TEXT NOT NULL,
        status TEXT NOT NULL DEFAULT 'DRAFT' CHECK (status IN
          ('DRAFT', 'ORDERED', 'PARTIALLY_RECEIVED', 'FULLY_RECEIVED',
           'CANCELLED')),
        notes TEXT,
        created_by TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        submitted_at TEXT,
        cancelled_at TEXT,
        completed_at TEXT,
        FOREIGN KEY(supplier_id) REFERENCES suppliers(id),
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(created_by) REFERENCES users(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS purchase_order_lines (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        line_no INTEGER NOT NULL CHECK (line_no > 0),
        description TEXT,
        ordered_milliunits INTEGER NOT NULL
          CHECK (ordered_milliunits > 0),
        received_milliunits INTEGER NOT NULL DEFAULT 0
          CHECK (received_milliunits >= 0),
        unit_cost_minor_units INTEGER NOT NULL
          CHECK (unit_cost_minor_units >= 0),
        UNIQUE(order_id, product_id),
        CHECK (received_milliunits <= ordered_milliunits),
        FOREIGN KEY(order_id) REFERENCES purchase_orders(id),
        FOREIGN KEY(product_id) REFERENCES products(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS purchase_receipts (
        id TEXT PRIMARY KEY,
        order_id TEXT NOT NULL,
        store_id TEXT NOT NULL,
        destination_override_reason TEXT,
        notes TEXT,
        received_by TEXT NOT NULL,
        received_at TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY(order_id) REFERENCES purchase_orders(id),
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(received_by) REFERENCES users(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS purchase_receipt_lines (
        id TEXT PRIMARY KEY,
        receipt_id TEXT NOT NULL,
        order_line_id TEXT NOT NULL,
        product_id TEXT NOT NULL,
        quantity_milliunits INTEGER NOT NULL
          CHECK (quantity_milliunits > 0),
        unit_cost_minor_units INTEGER NOT NULL
          CHECK (unit_cost_minor_units >= 0),
        UNIQUE(receipt_id, order_line_id),
        FOREIGN KEY(receipt_id) REFERENCES purchase_receipts(id),
        FOREIGN KEY(order_line_id) REFERENCES purchase_order_lines(id),
        FOREIGN KEY(product_id) REFERENCES products(id)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS purchase_orders_supplier '
      'ON purchase_orders(supplier_id, created_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS purchase_order_lines_order '
      'ON purchase_order_lines(order_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS purchase_receipts_order '
      'ON purchase_receipts(order_id, received_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS purchase_receipt_lines_receipt '
      'ON purchase_receipt_lines(receipt_id)',
    );
    await _uniqueName(
      db,
      'suppliers_name_unique',
      'suppliers',
      'LOWER(TRIM(name))',
    );
  }

  /// No two rows of [table] with one name, ignoring case and outer spaces.
  /// Old Androids (7 was tried) refuse LOWER in an index; NOCASE is the same
  /// rule there.
  static Future<void> _uniqueName(
    DatabaseExecutor db,
    String index,
    String table,
    String name, {
    String where = '',
  }) async {
    String sql(String name) =>
        'CREATE UNIQUE INDEX IF NOT EXISTS $index ON $table($name)$where';
    try {
      await db.execute(sql(name));
    } on DatabaseException catch (e) {
      if (!'$e'.contains('non-deterministic')) rethrow;
      await db.execute(sql('TRIM(name) COLLATE NOCASE'));
    }
  }

  /// Schema v33: direct purchases — an immediate buy-and-stock transaction
  /// with no supplier and no purchase order. The stock effect is carried by
  /// a PURCHASE_RECEIPT stock operation exactly like a goods receipt, so no
  /// movement-kind or balance schema changes were needed.
  ///
  /// Integrity rules enforced here (and mirrored in the repository):
  ///  * quantities are positive milliunits, money non-negative minor units,
  ///    payment method restricted to the sales vocabulary — CHECK
  ///    constraints, never floats;
  ///  * product name and unit are snapshotted per line so history survives
  ///    later catalogue edits;
  ///  * purchases only exist POSTED — there is no draft state to corrupt.
  static Future<void> _createDirectPurchaseSchema(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS direct_purchases (
        id TEXT PRIMARY KEY,
        store_id TEXT NOT NULL,
        payment_method TEXT NOT NULL
          CHECK (payment_method IN ('CASH', 'BANK', 'LOAN')),
        notes TEXT,
        status TEXT NOT NULL DEFAULT 'POSTED',
        purchased_by TEXT NOT NULL,
        purchased_at TEXT NOT NULL,
        created_at TEXT NOT NULL,
        FOREIGN KEY(store_id) REFERENCES stores(id),
        FOREIGN KEY(purchased_by) REFERENCES users(id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS direct_purchase_lines (
        id TEXT PRIMARY KEY,
        purchase_id TEXT NOT NULL,
        line_no INTEGER NOT NULL CHECK (line_no > 0),
        product_id TEXT NOT NULL,
        product_name TEXT NOT NULL,
        unit TEXT NOT NULL,
        quantity_milliunits INTEGER NOT NULL
          CHECK (quantity_milliunits > 0),
        unit_cost_minor_units INTEGER NOT NULL
          CHECK (unit_cost_minor_units >= 0),
        unit_factor_milliunits INTEGER,
        FOREIGN KEY(purchase_id) REFERENCES direct_purchases(id),
        FOREIGN KEY(product_id) REFERENCES products(id)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS direct_purchases_store '
      'ON direct_purchases(store_id, purchased_at)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS direct_purchase_lines_purchase '
      'ON direct_purchase_lines(purchase_id)',
    );
  }
}
