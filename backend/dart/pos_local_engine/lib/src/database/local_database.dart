import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite_common/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';

import '../sync/sync_outbox.dart';
import '../sync/sync_pull_applier.dart';
import 'schema.dart';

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
  static const int schemaVersion = kLocalSchemaVersion;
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
  /// a real file.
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

  /// The Salesman tables, parents first. Their rows never point at
  /// products, stores, sales or shifts.
  static const salesmanTables = [
    'salesman_items',
    'salesman_item_costs',
    'salesman_customers',
    'salesman_sales',
    'salesman_payments',
    'salesman_returns',
    'salesman_adjustments',
  ];

  /// Puts the fixed walk-in customer back to its one valid state
  /// (named "Berari", live, no phone, numbered). Also run after a JSON
  /// restore, because an older backup can hold the old name or no row.
  static Future<void> ensureBerari(DatabaseExecutor db) async {
    await _seedFixedCustomer(db, 'walk-in', 'Berari');
    await _seedFixedCustomer(db, 'giveaway', 'Home/Giveaway');
    await _numberCustomers(db);
  }

  /// The fixed walk-in customer "Berari" (id 'walk-in').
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

  /// Give every customer without a number the next one, walk-in
  /// first, then by created_at and id.
  static Future<void> _numberCustomers(DatabaseExecutor db) async {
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

  /// sqflite runs this in the same transaction that stamps the new version.
  static Future<void> _onUpgrade(Database db, int from, int to) async {
    if (from < 2) {
    for (final (table, column, type) in const [
      (
        'salesman_payments',
        'status',
        "TEXT CHECK (status IN ('PENDING', 'APPROVED', 'REJECTED'))",
      ),
      ('salesman_payments', 'decided_by', 'TEXT'),
      ('salesman_payments', 'decided_at', 'TEXT'),
      ('salesman_payments', 'shift_id', 'TEXT'),
      ('bulk_customers', 'discount_on', 'INTEGER NOT NULL DEFAULT 0'),
    ]) {
      final columns = await db.rawQuery('PRAGMA table_info($table)');
      if (columns.any((c) => c['name'] == column)) continue;
      await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
    }
    // The older app may have pulled rows without these columns, and kept only
    // one bank of a sale: fetch again.
    await db.delete(
      'settings',
      where: 'key IN (?, ?, ?)',
      whereArgs: [
        CloudSyncPuller.cursorKeyFor('salesman_payments'),
        CloudSyncPuller.cursorKeyFor('bulk_customers'),
        CloudSyncPuller.cursorKeyFor('sale_payments'),
      ],
    );
    }
    if (from < 3) {
      final columns = await db.rawQuery('PRAGMA table_info(picklist_items)');
      if (!columns.any((c) => c['name'] == 'qty_scale')) {
        await db.execute('ALTER TABLE picklist_items ADD COLUMN qty_scale '
            'INTEGER NOT NULL DEFAULT 1 CHECK (qty_scale IN (1, 1000))');
      }
      if (!columns.any((c) => c['name'] == 'undone_qty')) {
        await db.execute('ALTER TABLE picklist_items ADD COLUMN undone_qty '
            'INTEGER NOT NULL DEFAULT 0 CHECK (undone_qty >= 0)');
      }
      final smCols = await db.rawQuery('PRAGMA table_info(salesman_sales)');
      if (!smCols.any((c) => c['name'] == 'give_undone_at')) {
        await db.execute('ALTER TABLE salesman_sales ADD COLUMN give_undone_at TEXT');
      }
      if (!smCols.any((c) => c['name'] == 'give_undone_by')) {
        await db.execute('ALTER TABLE salesman_sales ADD COLUMN give_undone_by TEXT');
      }
      // An older app could not store the scale of a pulled line: 1.5 kg
      // arrived as 1500 at scale 1. Fetch the lines again, and repair the
      // stored rows now so a Give made before the first sync is queued in the
      // right scale. Queued changes are kept: an old app's message has no
      // qty_scale and the server keeps its own scale for it.
      await db.delete(
        'settings',
        where: 'key IN (?, ?)',
        whereArgs: [
          CloudSyncPuller.cursorKeyFor('picklist_items'),
          CloudSyncPuller.cursorKeyFor('sale_pickups'),
        ],
      );
      await db.execute('''
        CREATE TABLE sale_pickups_new (
          id TEXT PRIMARY KEY,
          sale_id TEXT NOT NULL,
          sale_item_id TEXT NOT NULL,
          kind TEXT NOT NULL CHECK (kind IN ('PICKUP', 'UNDO_PICKUP', 'CANCEL')),
          quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits >= 0),
          refund_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (refund_minor_units >= 0),
          refund_method TEXT CHECK (refund_method IN ('CASH', 'BANK', 'LOAN')),
          bank_name TEXT,
          shift_id TEXT,
          created_by TEXT NOT NULL,
          created_at TEXT NOT NULL,
          note TEXT,
          FOREIGN KEY(sale_id) REFERENCES sales(id) ON DELETE CASCADE,
          FOREIGN KEY(sale_item_id) REFERENCES sale_items(id) ON DELETE CASCADE,
          FOREIGN KEY(shift_id) REFERENCES shifts(id),
          CHECK (quantity_milliunits > 0
            OR (kind = 'CANCEL' AND refund_minor_units > 0))
        )
      ''');
      await db.execute('PRAGMA legacy_alter_table = ON');
      const pickupColumns = 'id, sale_id, sale_item_id, kind, '
          'quantity_milliunits, refund_minor_units, refund_method, bank_name, '
          'shift_id, created_by, created_at, note';
      await db.execute('INSERT INTO sale_pickups_new ($pickupColumns) '
          'SELECT $pickupColumns FROM sale_pickups');
      await db.execute('DROP TABLE sale_pickups');
      await db.execute('ALTER TABLE sale_pickups_new RENAME TO sale_pickups');
      await db.execute('PRAGMA legacy_alter_table = OFF');
      await db.execute(
          'CREATE INDEX sale_pickups_sale_id ON sale_pickups(sale_id, created_at)');
      await db.execute(
          'CREATE INDEX sale_pickups_sale_item_id ON sale_pickups(sale_item_id, kind)');
      // The triggers went with the old table.
      for (final change in const ['update', 'delete']) {
        await db.execute('''
          CREATE TRIGGER sale_pickups_no_$change
            BEFORE ${change.toUpperCase()} ON sale_pickups
            BEGIN
              SELECT RAISE(ABORT, 'sale_pickups is append-only');
            END
        ''');
      }
      await db.execute('''
        UPDATE picklist_items SET qty_scale = 1000
        WHERE requested_qty = COALESCE(
          NULLIF(pickup_milliunits, 0),
          (SELECT (si.billing_quantity_milliunits
                   * COALESCE(si.unit_factor_milliunits, 1000) + 500) / 1000
             FROM sale_items si
            WHERE si.id = COALESCE(picklist_items.sale_item_id,
              CASE WHEN picklist_items.id LIKE 'auto:%'
                   THEN substr(picklist_items.id, 6) END)))
      ''');
      // Faktur refunds need their own append-only cancel ledger.
      await db.execute('''
        CREATE TABLE IF NOT EXISTS bulk_order_cancels (
          id TEXT PRIMARY KEY,
          order_id TEXT NOT NULL REFERENCES bulk_orders(id) ON DELETE CASCADE,
          line_id TEXT NOT NULL,
          group_id TEXT NOT NULL,
          quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
          was_pickup INTEGER NOT NULL CHECK (was_pickup IN (0, 1)),
          refund_method TEXT,
          created_by TEXT NOT NULL,
          created_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS bulk_order_cancels_order_id '
          'ON bulk_order_cancels(order_id)');
      // Salesman: how a cancel gave the money back, payments that were undone,
      // and goods that came back.
      for (final (table, column, type) in const [
        ('salesman_sales', 'refund_cash_minor_units',
            'INTEGER CHECK (refund_cash_minor_units >= 0)'),
        ('salesman_sales', 'refund_bank_minor_units',
            'INTEGER CHECK (refund_bank_minor_units >= 0)'),
        ('salesman_sales', 'refund_bank_name', 'TEXT'),
        ('salesman_payments', 'undone_at', 'TEXT'),
        ('salesman_payments', 'undone_by', 'TEXT'),
      ]) {
        final cols = await db.rawQuery('PRAGMA table_info($table)');
        if (cols.any((c) => c['name'] == column)) continue;
        await db.execute('ALTER TABLE $table ADD COLUMN $column $type');
      }
      await db.execute('''
        CREATE TABLE IF NOT EXISTS salesman_returns (
          id TEXT PRIMARY KEY,
          sale_id TEXT NOT NULL REFERENCES salesman_sales(id),
          quantity_milliunits INTEGER NOT NULL CHECK (quantity_milliunits > 0),
          cash_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (cash_minor_units >= 0),
          bank_minor_units INTEGER NOT NULL DEFAULT 0 CHECK (bank_minor_units >= 0),
          bank_name TEXT,
          reason TEXT NOT NULL CHECK (trim(reason) <> ''),
          created_by TEXT NOT NULL,
          created_at TEXT NOT NULL
        )
      ''');
      await db.execute('CREATE INDEX IF NOT EXISTS salesman_returns_sale_id '
          'ON salesman_returns(sale_id)');
      // The older app could not store these columns or the table: fetch again.
      await db.delete(
        'settings',
        where: 'key IN (?, ?, ?)',
        whereArgs: [
          CloudSyncPuller.cursorKeyFor('salesman_sales'),
          CloudSyncPuller.cursorKeyFor('salesman_payments'),
          CloudSyncPuller.cursorKeyFor('salesman_returns'),
        ],
      );
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS bulk_order_cancels_no_update
          BEFORE UPDATE ON bulk_order_cancels
          BEGIN
            SELECT RAISE(ABORT, 'bulk_order_cancels is append-only');
          END
      ''');
      await db.execute('''
        CREATE TRIGGER IF NOT EXISTS bulk_order_cancels_no_delete
          BEFORE DELETE ON bulk_order_cancels
          BEGIN
            SELECT RAISE(ABORT, 'bulk_order_cancels is append-only');
          END
      ''');
    }
    if (from < 4) {
      await db.execute('''
CREATE TABLE action_requests (
  id TEXT PRIMARY KEY,
  action TEXT NOT NULL,
  target_type TEXT NOT NULL,
  target_id TEXT NOT NULL,
  wanted TEXT,
  line TEXT NOT NULL,
  asked_by TEXT NOT NULL,
  asked_at TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'PENDING',
  decided_by TEXT,
  decided_at TEXT,
  note TEXT
)
''');
      await db.execute(
        'CREATE INDEX action_requests_target ON action_requests(target_id)',
      );
    }
  }

  static Future<void> _onCreate(Database db, int version) async {
    for (final sql in schema) {
      try {
        await db.execute(sql);
      } on DatabaseException catch (e) {
        // Old Androids (7 was tried) refuse LOWER in an index; NOCASE is the
        // same rule there.
        if (!'$e'.contains('non-deterministic')) rethrow;
        await db.execute(
          sql.replaceFirst(
            RegExp(r'LOWER\((TRIM\(name\)|name)\)', caseSensitive: false),
            'TRIM(name) COLLATE NOCASE',
          ),
        );
      }
    }
    await db.insert('settings', {
      'key': 'profit_tracking_started_at',
      'value': DateTime.now().toUtc().toIso8601String(),
    });
    await ensureBerari(db);
  }
}
