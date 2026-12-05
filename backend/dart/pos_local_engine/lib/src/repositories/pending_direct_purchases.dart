import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import 'package:pos_core/inventory.dart';

/// Thrown when the persisted pending-purchase record cannot be decoded or
/// validated. The raw `settings` value is NEVER overwritten on this path —
/// [PendingDirectPurchases.corruptRaw] exposes it for recovery — because
/// silently treating corruption as an empty queue would lose a purchase
/// intent that may still owe the database a transaction.
class PendingDirectPurchasesCorrupt implements Exception {
  final String reason;
  const PendingDirectPurchasesCorrupt(this.reason);
  @override
  String toString() => 'PendingDirectPurchasesCorrupt: $reason';
}

/// Durable queue of direct-purchase intents awaiting resolution.
///
/// Stored as a JSON list in the `settings` table — the same place session,
/// license and pending-owner-action state already lives — so it needs no
/// schema migration and is covered by the existing backup/restore paths.
///
/// [SqfliteDirectPurchaseRepository.createPurchase] writes the intent BEFORE
/// its transaction opens: a crash can therefore never produce a committed
/// purchase whose identity was lost, nor lose an intent for a transaction
/// that rolled back. The record is cleared by [discard] once the cashier
/// acknowledges the outcome, or resolved by the repository's recovery pass,
/// which drops intents whose purchase already committed.
class PendingDirectPurchases {
  PendingDirectPurchases._();

  static const String settingKey = 'pending_direct_purchases';

  /// The undecodable raw record, or null when the store is healthy/empty.
  /// Read-only: callers must not write it back.
  static Future<String?> corruptRaw(DatabaseExecutor db) async {
    final rows = await db.query(
      'settings',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: const [settingKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final raw = rows.first['value'];
    if (raw is! String || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return raw;
      for (final item in decoded) {
        if (item is! Map<String, dynamic> ||
            PendingDirectPurchase.fromJson(item) == null) {
          return raw;
        }
      }
      return null;
    } on FormatException {
      return raw;
    }
  }

  static Future<List<PendingDirectPurchase>> load(DatabaseExecutor db) async {
    final rows = await db.query(
      'settings',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: const [settingKey],
      limit: 1,
    );
    if (rows.isEmpty) return const [];
    final raw = rows.first['value'];
    if (raw is! String || raw.isEmpty) return const [];
    // A corrupt record is a recoverable ERROR, not an empty queue: throwing
    // here means upsert()/remove()/replaceAll() abort before _write() can
    // destroy the raw value.
    final List<dynamic> decoded;
    try {
      final d = jsonDecode(raw);
      if (d is! List) {
        throw const PendingDirectPurchasesCorrupt(
          'top-level value is not a list',
        );
      }
      decoded = d;
    } on FormatException {
      throw const PendingDirectPurchasesCorrupt('invalid JSON');
    }
    final intents = <PendingDirectPurchase>[];
    for (final item in decoded) {
      final intent = item is Map<String, dynamic>
          ? PendingDirectPurchase.fromJson(item)
          : null;
      if (intent == null) {
        throw const PendingDirectPurchasesCorrupt(
          'an entry failed validation',
        );
      }
      intents.add(intent);
    }
    return intents;
  }

  /// Records (or refreshes) [intent] before the purchase transaction runs.
  /// Re-recording the same purchaseId replaces the older entry instead of
  /// duplicating it, so a retried submission can never queue two intents.
  static Future<void> upsert(
    DatabaseExecutor db,
    PendingDirectPurchase intent,
  ) async {
    final existing = await load(db);
    await _write(db, [
      for (final i in existing)
        if (i.purchaseId != intent.purchaseId) i,
      intent,
    ]);
  }

  /// Drops the intent for [purchaseId]; unknown ids are ignored.
  static Future<void> remove(
    DatabaseExecutor db,
    String purchaseId,
  ) async {
    final existing = await load(db);
    await _write(db, [
      for (final i in existing)
        if (i.purchaseId != purchaseId) i,
    ]);
  }

  static Future<void> _write(
    DatabaseExecutor db,
    List<PendingDirectPurchase> intents,
  ) async {
    if (intents.isEmpty) {
      await db.delete(
        'settings',
        where: 'key = ?',
        whereArgs: const [settingKey],
      );
      return;
    }
    await db.insert('settings', {
      'key': settingKey,
      'value': jsonEncode([for (final i in intents) i.toJson()]),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
