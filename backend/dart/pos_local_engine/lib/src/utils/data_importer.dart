import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:pos_contracts/pos_contracts.dart'
    show SyncBackend, SyncOutboxEntry, SyncPullResult, SyncPushOutcome;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/local_database.dart';
import '../sync/sync_pull_applier.dart' show CloudSyncPuller;
import 'data_exporter.dart';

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
    // Version 3 had no requests table.
    if (version < 4) data.putIfAbsent('action_requests', () => <dynamic>[]);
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

  /// A backup saved in a browser holds the rows of the server. The sync code
  /// reads them into an empty database, and that one is restored as usual.
  static Future<void> _importFromCloud(
    Database db,
    Map<String, dynamic> data,
    String requestingUserId,
  ) async {
    if (data['format'] != 1) {
      throw Exception(
        'This backup was made by another version of the app and can not be '
        'restored here.',
      );
    }
    final tables = data['tables'] as Map<String, dynamic>;
    // The Salesman bought prices are read for an owner of this file only.
    String? ownerId;
    for (final user in tables['users'] as List) {
      if (user['role'] == 'OWNER' &&
          user['active'] == true &&
          user['deleted_at'] == null) {
        ownerId = user['id'] as String;
        break;
      }
    }
    if (ownerId == null) {
      throw Exception(
        'Backup must retain an active owner account to restore onto.',
      );
    }

    final dir = await Directory.systemTemp.createTemp('web_backup');
    try {
      final copy = await LocalDatabase.openAt('${dir.path}/copy.db');
      final jsonPath = '${dir.path}/copy.json';
      try {
        final file = _FileSyncBackend(tables);
        final puller = CloudSyncPuller(
          backend: file,
          db: copy,
          currentUserId: () => ownerId,
        );
        // One run stops after some pages, or at a row that waits for another.
        for (var run = 0; run < 200 && !file.finished; run++) {
          await puller.pullNow();
        }
        var complete = file.finished;
        for (final table in const [
          'sales',
          'sale_items',
          'sale_payments',
          'cash_movements',
          'stock_movements',
          'salesman_item_costs',
        ]) {
          final count = await copy.rawQuery('SELECT COUNT(*) AS n FROM $table');
          complete &= count.single['n'] == (tables[table] as List).length;
        }
        if (!complete) {
          throw Exception(
            'This backup can not be read completely. Nothing was changed.',
          );
        }
        final batch = copy.batch();
        for (final row in data['audit_logs'] as List) {
          batch.insert('audit_logs', {
            for (final column in const [
              'id',
              'user_id',
              'action',
              'details',
              'created_at',
            ])
              column: row[column],
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
        await DataExporter.writeTo(jsonPath, copy);
      } finally {
        await copy.close();
      }
      await importFromJson(db, jsonPath, requestingUserId: requestingUserId);
    } finally {
      await dir.delete(recursive: true);
    }
  }
}

/// The tables of a browser's backup, read like the server's.
class _FileSyncBackend implements SyncBackend {
  final Map<String, dynamic> _tables;

  /// Per table: where the row with this cursor is.
  final _places = <String, Map<String, int>>{};
  final _unread = <String>{};

  _FileSyncBackend(this._tables) {
    for (final MapEntry(key: table, value: rows) in _tables.entries) {
      if ((rows as List).isNotEmpty) _unread.add(table);
    }
  }

  /// Every table was read to its last row.
  bool get finished => _unread.isEmpty;

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) =>
      throw UnsupportedError('A backup file takes no changes.');

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    final table = tables!.single;
    final rows = (_tables[table] as List).cast<Map<String, dynamic>>();
    final places = _places[table] ??= {
      for (final (i, row) in rows.indexed)
        jsonEncode(CloudSyncPuller.cursorForRow(table, row)): i,
    };
    final start = cursor == null ? 0 : places[jsonEncode(cursor)]! + 1;
    final page = rows.skip(start).take(limit).toList();
    if (page.isEmpty) _unread.remove(table);
    return SyncPullResult(
      changes: {table: page},
      nextCursor: page.isEmpty
          ? null
          : CloudSyncPuller.cursorForRow(table, page.last),
      hasMore: start + page.length < rows.length,
    );
  }
}
