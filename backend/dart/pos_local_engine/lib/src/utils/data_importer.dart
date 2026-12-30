import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/local_database.dart';
import '../sync/sync_pull_applier.dart' show CloudSyncPuller;
import 'data_exporter.dart';
import 'package:pos_contracts/pos_contracts.dart' show SyncBackend, SyncPullResult, SyncOutboxEntry, SyncPushOutcome;

class DataImporter {
  static Future<void> importFromJson(
    Database db,
    String filePath, {
    required String requestingUserId,
  }) async {
    final user = await db.query(
      'users',
      columns: ['role', 'is_active'],
      where: 'id = ?',
      whereArgs: [requestingUserId],
      limit: 1,
    );
    if (user.isEmpty ||
        user.first['role'] != 'OWNER' ||
        user.first['is_active'] != 1) {
      throw Exception('Only an active owner can restore a backup.');
    }
    final file = File(filePath);
    if (!await file.exists()) throw Exception('Backup file not found.');

    final bytes = await file.readAsBytes();
    // The Google Drive backup is the same file, compressed.
    final zipped = bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
    final jsonString = utf8.decode(zipped ? gzip.decode(bytes) : bytes);
    final Map<String, dynamic> data = jsonDecode(jsonString);

    if (data['kind'] == 'cloud') {
      await _importFromCloud(db, data, requestingUserId);
      return;
    }

    final version = data['version'];
    if (version is! int ||
        version < 1 ||
        version > LocalDatabase.schemaVersion) {
      throw Exception(
        'This backup was made by another version of the app and can not be '
        'restored here.',
      );
    }
    for (final table in DataExporter.tables) {
      if (data[table] is! List) {
        throw Exception('Backup is missing the $table table.');
      }
      // A photo that can not be read is left out; the goods still come back.
      if (table == 'product_images') continue;
      // Every column that may not be empty has to be in every row. The backup
      // never carries passwords; they are filled in below.
      final required = [
        for (final c in await db.rawQuery('PRAGMA table_info($table)'))
          if ((c['notnull'] == 1 || c['pk'] != 0) &&
              c['dflt_value'] == null &&
              c['name'] != 'password_hash' &&
              c['name'] != 'salt')
            c['name'],
      ];
      for (final row in data[table] as List) {
        if (row is! Map || required.any((c) => row[c] == null)) {
          throw Exception('Backup has an invalid $table record.');
        }
      }
    }

    final users = data['users'] as List;
    // The actor must be an active owner — enforced against the live database
    // at the top of this function. When the backup also contains that owner,
    // their row keeps their live credentials. A backup that does NOT contain
    // the actor (for example a fresh-install demo seed created on another
    // machine, or a backup migrating to a new device) is still restorable:
    // their live credentials are transferred onto the backup's first active
    // owner row instead, so the person who performed the restore can sign in
    // with the password they just set.
    final backupHasRequester = users.any(
      (row) =>
          row is Map &&
          row['id'] == requestingUserId &&
          row['role'] == 'OWNER' &&
          row['is_active'] == 1,
    );
    String? credentialTargetId;
    if (!backupHasRequester) {
      for (final row in users) {
        if (row is Map &&
            row['role'] == 'OWNER' &&
            row['is_active'] == 1 &&
            row['deleted_at'] == null) {
          credentialTargetId = row['id'] as String?;
          break;
        }
      }
      if (credentialTargetId == null) {
        throw Exception(
          'Backup must retain an active owner account to restore onto.',
        );
      }
    }

    // Capture the restoring owner's live credentials before the table replace
    // so a hash-free backup cannot lock the owner out of their own machine.
    final ownerCred = await db.query(
      'users',
      columns: ['password_hash', 'salt'],
      where: 'id = ?',
      whereArgs: [requestingUserId],
      limit: 1,
    );
    var lockedCount = 0;

    // Persist a recoverable snapshot before the replacement transaction starts.
    final recoveryPath = await DataExporter.exportToJson(
      db,
      requestingUserId: requestingUserId,
    );

    await db.transaction((txn) async {
      // Many rows per call: three years of sales took minutes one by one.
      Future<void> insertAll(String table, Iterable<dynamic> rows) async {
        var batch = txn.batch();
        for (final row in rows) {
          batch.insert(table, Map<String, dynamic>.from(row as Map));
          if (batch.length < 500) continue;
          await batch.commit(noResult: true);
          batch = txn.batch();
        }
        await batch.commit(noResult: true);
      }

      // Clear existing data. Handovers and payments refuse every DELETE; those
      // guards stand aside until their tables are empty.
      final guards = await txn.rawQuery(
        "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' "
        r"AND name LIKE '%\_no\_delete' ESCAPE '\'",
      );
      for (final guard in guards) {
        await txn.execute('DROP TRIGGER ${guard['name']}');
      }
      // Rows point at each other: the check waits for the last one.
      await txn.execute('PRAGMA defer_foreign_keys = ON');
      await txn.delete('cash_movement_photos');
      for (final table in DataExporter.tables.reversed) {
        await txn.delete(table);
      }
      for (final guard in guards) {
        await txn.execute(guard['sql'] as String);
      }

      for (final table in DataExporter.tables) {
        await insertAll(table, switch (table) {
          'users' => (data['users'] as List).map((row) {
            // The restoring owner keeps their password. Everyone else gets one
            // that nothing matches, until the owner sets a new one.
            final id = (row as Map)['id'];
            if ((id == requestingUserId || id == credentialTargetId) &&
                ownerCred.isNotEmpty) {
              return {...row, ...ownerCred.first};
            }
            lockedCount++;
            return {
              ...row,
              'password_hash': _unusableHash(),
              'salt': _randomSalt(),
            };
          }),
          'product_images' => _readableImages(data),
          _ => data[table] as List,
        });
      }
      // Berari has a fixed name and always exists, whatever the backup holds.
      await LocalDatabase.ensureBerari(txn);
      // A restored till starts with an empty queue, Berari's row included.
      await txn.delete('sync_outbox');
      // Restoring brings back the backup's sync cursors, which would point the
      // next pull at stale positions and risk missing rows. Drop them so the
      // restored till re-syncs from scratch on the next drain.
      await txn.delete(
        'settings',
        where: 'key LIKE ?',
        whereArgs: ['sync_cursor.%'],
      );
      final fkErrors = await txn.rawQuery('PRAGMA foreign_key_check');
      if (fkErrors.isNotEmpty) {
        throw Exception('Backup contains broken foreign-key relationships.');
      }
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': requestingUserId,
        'action': 'BACKUP_RESTORED',
        'details':
            'Restored validated schema $version backup; '
            'recovery copy saved at $recoveryPath'
            '${lockedCount > 0 ? '; $lockedCount account(s) password '
                      'reset required (backup carries no credentials)' : ''}',
        'created_at': DateTime.now().toIso8601String(),
      });
    });
  }

  static Iterable<Map> _readableImages(Map<String, dynamic> data) sync* {
    final products = {for (final row in data['products']) row['id']};
    for (final row in data['product_images'] as List) {
      if (row is! Map || !products.contains(row['product_id'])) continue;
      try {
        yield {...row, 'jpeg_bytes': base64Decode('${row['jpeg_bytes']}')};
      } on FormatException {
        continue;
      }
    }
  }

  /// 16 random bytes, base64url — matches UserRepository's salt shape.
  static String _randomSalt() {
    final rnd = Random.secure();
    return base64Url.encode(List<int>.generate(16, (_) => rnd.nextInt(256)));
  }

  /// A well-formed pbkdf2 digest whose tail is random, so no password can ever
  /// reproduce it — the account is effectively locked until a password reset.
  static String _unusableHash() {
    final rnd = Random.secure();
    final derived = base64.encode(
      List<int>.generate(32, (_) => rnd.nextInt(256)),
    );
    return 'pbkdf2-sha256\$v=1\$i=210000\$$derived';
  }
  static Future<void> _importFromCloud(
    Database db,
    Map<String, dynamic> data,
    String requestingUserId,
  ) async {
    final format = data['format'];
    if (format != 1) {
      throw Exception(
        'This backup was made by another version of the app and can not be '
        'restored here.',
      );
    }
    final tables = data['tables'] as Map<String, dynamic>? ?? {};
    String? ownerId;
    final users = (tables['users'] as List? ?? const []);
    for (final u in users) {
      if (u is Map && u['role'] == 'OWNER' && u['is_active'] == 1) {
        ownerId = u['id']?.toString();
        break;
      }
    }
    if (ownerId == null) {
      throw Exception('Backup must retain an active owner account to restore onto.');
    }

    final dir = Directory.systemTemp;
    final tempDbPath = '${dir.path}/wp_cloud_${DateTime.now().millisecondsSinceEpoch}.db';
    final tempJsonPath = '${dir.path}/wp_cloud_${DateTime.now().millisecondsSinceEpoch}.json';
    try {
      final tempDb = await LocalDatabase.openAt(tempDbPath);

      final fileData = data;
      final backend = _FileSyncBackend(fileData);

      final puller = CloudSyncPuller(
        backend: backend,
        db: tempDb,
        currentUserId: () => ownerId,
      );

      var runs = 0;
      var lastApplied = -1;
      while (runs < 200) {
        runs++;
        final report = await puller.pullNow();
        final applied = report.inserted;
        if (runs >= 2 && applied == 0 && lastApplied == 0) break;
        lastApplied = applied;
        if (runs < 2) continue;
        if (applied == 0) break;
      }

      Future<int> count(String t) async {
        final r = await tempDb.rawQuery('SELECT COUNT(*) AS c FROM $t');
        return (r.first['c'] as int?) ?? 0;
      }
      final expected = {
        'sales': (tables['sales'] as List? ?? const []).length,
        'sale_items': (tables['sale_items'] as List? ?? const []).length,
        'sale_payments': (tables['sale_payments'] as List? ?? const []).length,
        'cash_movements': (tables['cash_movements'] as List? ?? const []).length,
        'stock_movements': (tables['stock_movements'] as List? ?? const []).length,
        'salesman_item_costs':
            (tables['salesman_item_costs'] as List? ?? const []).length,
      };
      final actual = {
        'sales': await count('sales'),
        'sale_items': await count('sale_items'),
        'sale_payments': await count('sale_payments'),
        'cash_movements': await count('cash_movements'),
        'stock_movements': await count('stock_movements'),
        'salesman_item_costs': await count('salesman_item_costs'),
      };
      for (final k in expected.keys) {
        if (expected[k] != actual[k]) {
          throw Exception('This backup can not be read completely. Nothing was changed.');
        }
      }

      final auditLogs = (data['audit_logs'] as List? ?? const []);
      for (final a in auditLogs) {
        if (a is Map) {
          await tempDb.insert('audit_logs', Map<String, dynamic>.from(a));
        }
      }

      await tempDb.close();
      await DataExporter.writeTo(tempJsonPath, await LocalDatabase.openAt(tempDbPath));

      await importFromJson(db, tempJsonPath, requestingUserId: requestingUserId);
    } finally {
      try { File(tempDbPath).deleteSync(); } catch (_) {}
      try { File(tempJsonPath).deleteSync(); } catch (_) {}
    }
  }

}
class _FileSyncBackend implements SyncBackend {
  final Map<String, dynamic> fileData;
  _FileSyncBackend(this.fileData);

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async {
    throw Exception('push not supported');
  }

  Map<String, dynamic>? _cursorForRow(String table, Map<String, dynamic> row) {
    if (table == 'stock_movements') {
      final seq = row['cloud_seq'];
      return seq == null ? null : {'seq': '$seq'};
    }
    final receivedAt = row['received_at'];
    if (receivedAt == null) return null;
    const multiKey = {
      'product_images': ['product_id', 'image_id'],
      'stocktake_lines': ['operation_id', 'product_id'],
    };
    final keys = multiKey[table] ?? const ['id'];
    if (keys.length == 1) {
      final id = row[keys[0]];
      return id == null ? null : {'received_at': '$receivedAt', 'id': '$id'};
    }
    final k = <String, dynamic>{};
    for (final key in keys) {
      final value = row[key];
      if (value == null) return null;
      k[key] = '$value';
    }
    return {'received_at': '$receivedAt', 'k': k};
  }

  int _cmpCursor(String table, Map<String, dynamic> row, Map<String, dynamic> cursor) {
    if (table == 'stock_movements') {
      final a = int.tryParse('${row['cloud_seq']}') ?? 0;
      final b = int.tryParse('${cursor['seq']}') ?? 0;
      return a.compareTo(b);
    }
    final ra = row['received_at']?.toString() ?? '';
    final rb = cursor['received_at']?.toString() ?? '';
    if (ra != rb) return ra.compareTo(rb);
    const multiKey = {
      'product_images': ['product_id', 'image_id'],
      'stocktake_lines': ['operation_id', 'product_id'],
    };
    final keys = multiKey[table] ?? const ['id'];
    if (keys.length == 1) {
      final ida = row[keys[0]]?.toString() ?? '';
      final idb = (cursor['id'] ?? cursor['k']?[keys[0]])?.toString() ?? '';
      return ida.compareTo(idb);
    }
    for (final key in keys) {
      final ida = row[key]?.toString() ?? '';
      final idb = (cursor['k']?[key])?.toString() ?? '';
      final c = ida.compareTo(idb);
      if (c != 0) return c;
    }
    return 0;
  }

  @override
  Future<SyncPullResult> pull({Map<String, dynamic>? cursor, int limit = 1000, List<String>? tables}) async {
    final table = tables!.first;
    final allRows = (fileData['tables']?[table] as List? ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
    allRows.sort((a, b) {
      if (table == 'stock_movements') {
        final sa = int.tryParse('${a['cloud_seq']}') ?? 0;
        final sb = int.tryParse('${b['cloud_seq']}') ?? 0;
        return sa.compareTo(sb);
      }
      final ra = a['received_at']?.toString() ?? '';
      final rb = b['received_at']?.toString() ?? '';
      if (ra != rb) return ra.compareTo(rb);
      const multiKey = {
        'product_images': ['product_id', 'image_id'],
        'stocktake_lines': ['operation_id', 'product_id'],
      };
      final keys = multiKey[table] ?? const ['id'];
      for (final key in keys) {
        final c = (a[key]?.toString() ?? '').compareTo(b[key]?.toString() ?? '');
        if (c != 0) return c;
      }
      return 0;
    });

    final filtered = cursor == null
        ? allRows
        : allRows.where((r) => _cmpCursor(table, r, cursor) > 0).toList();

    final page = filtered.take(limit).toList();
    final hasMore = filtered.length > limit;
    Map<String, dynamic>? nextCursor;
    if (page.isNotEmpty) {
      nextCursor = _cursorForRow(table, page.last);
    } else {
      nextCursor = cursor;
    }
    return SyncPullResult(
      changes: {table: page},
      nextCursor: nextCursor,
      hasMore: hasMore,
    );
  }
}
