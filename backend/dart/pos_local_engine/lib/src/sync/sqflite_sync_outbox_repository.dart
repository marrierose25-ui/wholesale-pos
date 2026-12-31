import 'package:sqflite/sqflite.dart';

import 'package:pos_contracts/pos_contracts.dart';

import '../repositories/feature_gate.dart';
import 'discard_refused.dart';
import 'stock_projection.dart';
import 'sync_pull_applier.dart';

/// Local SQLite implementation of [SyncOutboxRepository].
class SqfliteSyncOutboxRepository implements SyncOutboxRepository {
  final Database _db;
  final DateTime Function() _now;

  SqfliteSyncOutboxRepository(this._db, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  /// Oldest unsynced entries first, so the cloud sees events in order.
  /// Quarantined rows are excluded: they already got their verdict and only an
  /// explicit operator retry may re-queue them.
  @override
  Future<List<SyncOutboxEntry>> pending({int limit = 200}) async {
    final rows = await _db.query(
      'sync_outbox',
      where:
          "synced_at IS NULL AND COALESCE(status, 'pending') = 'pending' "
          'AND (next_attempt_at IS NULL OR next_attempt_at <= ?)',
      whereArgs: [outboxInstant(_now())],
      // id breaks ties so two rows written in the same instant keep a stable
      // order (SYNC-08).
      orderBy: 'created_at ASC, id ASC',
      limit: limit,
    );
    return rows.map(SyncOutboxEntry.fromMap).toList();
  }

  /// The longest a deferred entry waits before it is offered again.
  static const Duration maxBackoff = Duration(minutes: 60);

  /// Delay after the [attempts]-th deferral: 2^attempts minutes, capped.
  static Duration backoffFor(int attempts) {
    if (attempts >= 6) return maxBackoff;
    final minutes = 1 << attempts;
    return minutes >= maxBackoff.inMinutes
        ? maxBackoff
        : Duration(minutes: minutes);
  }

  /// UTC to the second, so string comparison in SQL orders instants.
  static String outboxInstant(DateTime t) {
    final u = t.toUtc();
    return DateTime.utc(
      u.year,
      u.month,
      u.day,
      u.hour,
      u.minute,
      u.second,
    ).toIso8601String();
  }

  @override
  Future<void> markDeferred(Map<String, String> reasons) async {
    if (reasons.isEmpty) return;
    final now = _now();
    await _db.transaction((txn) async {
      for (final entry in reasons.entries) {
        final rows = await txn.query(
          'sync_outbox',
          columns: ['attempt_count'],
          where: "id = ? AND synced_at IS NULL AND COALESCE(status, 'pending') = 'pending'",
          whereArgs: [entry.key],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        final attempts = ((rows.first['attempt_count'] as int?) ?? 0) + 1;
        await txn.update(
          'sync_outbox',
          {
            'attempt_count': attempts,
            'next_attempt_at': outboxInstant(now.add(backoffFor(attempts))),
            'last_error': entry.value,
          },
          where: 'id = ?',
          whereArgs: [entry.key],
        );
      }
    });
  }

  @override
  Future<SyncDeferralSummary> deferralSummary() async {
    final rows = await _db.rawQuery(
      'SELECT last_error AS reason, COUNT(*) AS n FROM sync_outbox '
      "WHERE synced_at IS NULL AND COALESCE(status, 'pending') = 'pending' "
      'AND attempt_count > 0 '
      'GROUP BY last_error ORDER BY n DESC, last_error ASC',
    );
    if (rows.isEmpty) return SyncDeferralSummary.none;
    final total = rows.fold<int>(0, (sum, r) => sum + (r['n'] as int));
    return SyncDeferralSummary(
      count: total,
      topReason: rows.first['reason'] as String?,
    );
  }

  @override
  Future<int> pendingCount() async {
    final rows = await _db.rawQuery(
      "SELECT COUNT(*) AS count FROM sync_outbox "
      "WHERE synced_at IS NULL AND COALESCE(status, 'pending') = 'pending'",
    );
    return rows.first['count'] as int;
  }

  /// Marks entries as pushed. Done only after the backend confirmed the
  /// server applied them.
  @override
  Future<void> markSynced(List<String> ids) async {
    if (ids.isEmpty) return;
    // A quarantined stock operation that an operator recovery got applied:
    // its movements go back to PENDING so the cloud's sequenced copies
    // arriving in the pull reconcile with them instead of conflicting.
    final quarantined = await _db.query(
      'sync_outbox',
      columns: ['id'],
      where:
          "status = 'quarantined' AND entity_type = ? "
          'AND id IN (${List.filled(ids.length, '?').join(',')})',
      whereArgs: [SyncEntities.stockOperation, ...ids],
    );
    if (quarantined.isNotEmpty) {
      await _db.transaction((txn) async {
        for (final r in quarantined) {
          await _setStockOperationStatus(
            txn,
            r['id'] as String,
            from: 'REJECTED',
            to: 'PENDING',
          );
        }
      });
    }
    final placeholders = List.filled(ids.length, '?').join(',');
    // Remembered after the entry is pruned (see discard_refused.dart).
    await _db.rawInsert(
      "INSERT OR IGNORE INTO settings (key, value) "
      "SELECT 'sent:' || entity_type || ':' || entity_id, '1' "
      'FROM sync_outbox WHERE id IN ($placeholders)',
      ids,
    );
    await _db.update(
      'sync_outbox',
      {'synced_at': DateTime.now().toIso8601String()},
      where: 'id IN ($placeholders)',
      whereArgs: ids,
    );
  }

  /// Moves permanently refused entries into durable quarantine. The payload,
  /// entity identity and created_at are untouched; only the status, the
  /// server's reason and the quarantine timestamp are added. These rows are
  /// never auto-retried and never pruned — only [retryQuarantined] or
  /// [discardQuarantined] (both deliberate operator actions) touch them.
  @override
  Future<void> markQuarantined(Map<String, String> rejections) async {
    if (rejections.isEmpty) return;
    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      for (final entry in rejections.entries) {
        final changed = await txn.update(
          'sync_outbox',
          {
            'status': 'quarantined',
            'last_error': entry.value,
            'quarantined_at': now,
          },
          where: "id = ? AND synced_at IS NULL",
          whereArgs: [entry.key],
        );
        // INV-04: a stock operation the cloud refused (for example
        // "Insufficient stock") must stop counting against this till's
        // projection, or the till shows less stock than the cloud forever.
        // The operation stays visible in quarantine for the operator.
        if (changed > 0) {
          await _setStockOperationStatus(
            txn,
            entry.key,
            from: 'PENDING',
            to: 'REJECTED',
          );
          final refused = (await txn.query(
            'sync_outbox',
            columns: ['entity_type', 'entity_id', 'payload'],
            where: 'id = ?',
            whereArgs: [entry.key],
          )).single;
          await SyncPullApplier(_db).undoRefused(
            txn,
            refused['entity_type'] as String,
            refused['entity_id'] as String,
            refused['payload'] as String,
          );
        }
      }
    });
  }

  @override
  Future<List<SyncOutboxEntry>> quarantined({int limit = 200}) async {
    final rows = await _db.query(
      'sync_outbox',
      where: "status = 'quarantined' AND synced_at IS NULL",
      orderBy: 'quarantined_at ASC, created_at ASC',
      limit: limit,
    );
    return rows.map(SyncOutboxEntry.fromMap).toList();
  }

  @override
  Future<int> quarantinedCount() async {
    final rows = await _db.rawQuery(
      "SELECT COUNT(*) AS count FROM sync_outbox "
      "WHERE status = 'quarantined' AND synced_at IS NULL",
    );
    return rows.first['count'] as int;
  }

  /// For a stock_operation outbox row, moves its local movements between
  /// PENDING and REJECTED (INV-04).
  Future<void> _setStockOperationStatus(
    DatabaseExecutor txn,
    String outboxId, {
    required String from,
    required String to,
  }) async {
    final rows = await txn.query(
      'sync_outbox',
      columns: ['entity_type', 'entity_id'],
      where: 'id = ?',
      whereArgs: [outboxId],
      limit: 1,
    );
    if (rows.isEmpty ||
        rows.first['entity_type'] != SyncEntities.stockOperation) {
      return;
    }
    await setStockOperationMovementsStatus(
      txn,
      rows.first['entity_id'] as String,
      from: from,
      to: to,
    );
  }

  @override
  Future<void> retryQuarantined(List<String> ids) async {
    if (ids.isEmpty) return;
    // A retried stock operation counts again until the cloud answers.
    await _db.transaction((txn) async {
      for (final id in ids) {
        final rows = await txn.query(
          'sync_outbox',
          columns: ['id'],
          where: "id = ? AND status = 'quarantined'",
          whereArgs: [id],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        await _setStockOperationStatus(
          txn,
          id,
          from: 'REJECTED',
          to: 'PENDING',
        );
      }
    });
    final placeholders = List.filled(ids.length, '?').join(',');
    await _db.update(
      'sync_outbox',
      {
        'status': 'pending',
        'last_error': null,
        'quarantined_at': null,
        'attempt_count': 0,
        'next_attempt_at': null,
      },
      where: "id IN ($placeholders) AND status = 'quarantined'",
      whereArgs: ids,
    );
  }

  @override
  Future<DiscardPreview> previewDiscard(String id) async {
    final rows = await _db.query(
      'sync_outbox',
      where: "id = ? AND status = 'quarantined'",
      whereArgs: [id],
    );
    if (rows.isEmpty) return const DiscardPreview.refused('Already gone.');
    return previewRefused(_db, rows.single);
  }

  @override
  Future<int> discardQuarantined(
    List<String> ids, {
    required String userId,
  }) => _db.transaction((txn) async {
    await requireAction(txn, userId, 'refused_drop');
    var thrown = 0;
    for (final id in ids) {
      // Read one at a time: a sale takes its own entries with it.
      final rows = await txn.query(
        'sync_outbox',
        where: "id = ? AND status = 'quarantined'",
        whereArgs: [id],
      );
      if (rows.isEmpty) continue;
      final preview = await previewRefused(txn, rows.single);
      if (!preview.canDiscard) throw Exception(preview.message);
      await discardRefused(txn, rows.single, userId);
      thrown++;
    }
    return thrown;
  });

  /// Removes already-synced rows to keep the queue from growing forever.
  /// Only ever deletes rows with a non-null synced_at — quarantined business
  /// records are durable and survive every prune.
  @override
  Future<int> pruneSynced() async {
    return _db.delete('sync_outbox', where: 'synced_at IS NOT NULL');
  }
}
