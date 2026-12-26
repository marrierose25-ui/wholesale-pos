import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/local_database.dart';

class DataExporter {
  static Future<String> exportToJson(
    Database db, {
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
      throw Exception('Only an active owner can export data.');
    }

    final directory = await getApplicationDocumentsDirectory();
    final timestamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .split('.')[0];
    final filePath = p.join(
      directory.path,
      'wholesale_pos_backup_$timestamp.json',
    );

    // From a copy: everything in the file is of the same moment, and people go
    // on selling on the real database while the file is written.
    if (db.path == inMemoryDatabasePath) {
      await _write(filePath, db);
    } else {
      final copyPath = '$filePath.db';
      try {
        // Inside a transaction nobody can be halfway through a sale.
        await db.transaction((_) async {
          await File(db.path).copy(copyPath);
          // Some Android versions keep the newest rows in this second file.
          final wal = File('${db.path}-wal');
          if (await wal.exists()) await wal.copy('$copyPath-wal');
        });
        final copy = await openDatabase(copyPath, singleInstance: false);
        try {
          await _write(filePath, copy);
        } finally {
          await copy.close();
        }
      } catch (_) {
        final half = File(filePath);
        if (await half.exists()) await half.delete();
        rethrow;
      } finally {
        await deleteDatabase(copyPath);
      }
    }

    await db.insert('audit_logs', {
      'id': const Uuid().v4(),
      'user_id': requestingUserId,
      'action': 'BACKUP_EXPORTED',
      'details': 'Backup written to $filePath',
      'created_at': DateTime.now().toIso8601String(),
    });

    return filePath;
  }

  /// Every table of the backup, a few hundred rows at a time: three years of
  /// sales in memory at once are over a gigabyte, more than a phone gives.
  static Future<void> _write(String path, Database db) async {
    final existing = {
      for (final r in await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      ))
        r['name'],
    };
    final out = File(path).openWrite();
    try {
      out.write(
        '{"exported_at":${jsonEncode(DateTime.now().toIso8601String())},'
        '"version":${LocalDatabase.schemaVersion}',
      );
      for (final table in _tables) {
        out.write(',"$table":[');
        var first = true;
        // Photos are big: fewer rows at a time.
        final size = table == 'product_images' || table == 'cash_movements'
            ? 50
            : 500;
        var last = -1;
        while (existing.contains(table)) {
          final rows = await db.rawQuery(
            'SELECT $table.rowid AS row_no, ${_from[table] ?? '* FROM $table'} '
            'WHERE $table.rowid > ? ORDER BY $table.rowid LIMIT $size',
            [last],
          );
          // One write per page: one per row goes to the disk half a million
          // times.
          final page = StringBuffer();
          for (final row in rows) {
            if (table == 'settings' && _isSecret(row['key'] as String)) {
              continue;
            }
            if (!first) page.write(',');
            first = false;
            page.write(jsonEncode(_encodable(row)));
          }
          out.write(page);
          await out.flush();
          if (rows.length < size) break;
          last = rows.last['row_no'] as int;
        }
        out.write(']');
      }
      out.write('}');
    } finally {
      await out.close();
    }
  }

  // Credentials are NEVER written to the plaintext backup: `users` is
  // exported without password_hash / salt, and the licensing / session /
  // device-identity secrets are stripped from `settings` below. This is an
  // operational snapshot, not a full-fidelity credential restore (audit #7).
  // DataImporter tolerates the omitted hashes by preserving the restoring
  // owner's live password and re-seeding every other account with an unusable
  // hash, so a leaked backup can never be replayed into logins. The
  // non-secret `permissions` list IS carried so a restored staff account
  // keeps its feature ticks. Deleted accounts travel with the backup (still
  // flagged), because their sales reference them.
  static const _from = {
    'users':
        'id, username, role, is_active, permissions, deleted_at, '
        'created_at FROM users',
    // Schema 16 keeps proof photos in their own table. They travel on the
    // movement they belong to, where the importer looks for them.
    'cash_movements':
        'cash_movements.*, cash_movement_photos.jpeg_bytes AS new_photo '
        'FROM cash_movements LEFT JOIN cash_movement_photos '
        'ON cash_movement_photos.movement_id = cash_movements.id',
  };

  /// Photos are BLOBs; JSON carries them as base64.
  static Map<String, Object?> _encodable(Map<String, Object?> row) {
    final photo = row['new_photo'];
    return {
      for (final MapEntry(:key, :value) in row.entries)
        if (key != 'new_photo' && key != 'row_no')
          key: key == 'photo' && photo is List<int> && photo.isNotEmpty
              ? base64Encode(photo)
              : value is List<int>
              ? base64Encode(value)
              : value,
    };
  }

  /// Settings that hold licensing / session / device-identity secrets: the
  /// signed license, the activation code, the per-install + hardware UUIDs,
  /// the cached auth session and the Drive connection. None of these are
  /// needed to restore the business data (they are re-derived on next
  /// activation / login), and all of them are directly exploitable if a
  /// backup leaks. Everything else (theme, shop prefs, etc.) is safe to carry.
  static bool _isSecret(String key) =>
      const {
        'auth_session',
        'license_code',
        'activation_code',
        'device_hw_uuid',
        'device_install_uuid',
        'drive_backup',
      }.contains(key) ||
      // The server-issued sign-in grants, one per person.
      key.startsWith('actor_grant:');

  /// Not in it on purpose: `sync_outbox` (a restored till starts with an empty
  /// queue).
  static const _tables = [
    'users',
    'products',
    'sales',
    'sale_items',
    'sale_payments',
    'sale_revisions',
    'sale_payment_changes',
    'sale_pickups',
    'bulk_orders',
    'bulk_order_lines',
    'bulk_order_takes',
    'bulk_order_payments',
    'shop_profile',
    'void_requests',
    'shifts',
    'cash_movements',
    'audit_logs',
    'devices',
    'counters',
    'settings',
    'picklists',
    'picklist_items',
    'picklist_customers',
    'stores',
    'store_inventory',
    // The append-only ledger travels with the balances it produced, so
    // restoring never replays a sale into stock.
    'stock_movements',
    'inventory_sync_conflicts',
    'inventory_stock_adjustments',
    'stock_operations',
    'stocktake_lines',
    'direct_purchases',
    'direct_purchase_lines',
    'purchase_revisions',
    'workers_pay_entries',
    'bulk_customers',
    'bulk_customer_prices',
    'faktur_cities',
    ...LocalDatabase.salesmanTables,
    'product_images',
    'product_categories',
    'pos_customers',
    'credit_repayments',
    'suppliers',
    'purchase_orders',
    'purchase_order_lines',
    'purchase_receipts',
    'purchase_receipt_lines',
  ];
}
