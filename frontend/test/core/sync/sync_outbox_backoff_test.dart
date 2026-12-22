import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';
import 'package:wholesale_pos_app/core/sync/sync_status.dart';

/// Defers every sale it is sent and applies everything else, like a gateway
/// waiting on actor grants for a pile of old sales.
class _DeferSalesBackend implements SyncBackend {
  final List<List<String>> batches = [];

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async {
    batches.add(entries.map((e) => e.id).toList());
    return SyncPushOutcome(
      acked: {
        for (final e in entries)
          if (e.entityType != SyncEntities.sale) e.id,
      },
      deferred: entries.where((e) => e.entityType == SyncEntities.sale).length,
      deferredEntries: {
        for (final e in entries)
          if (e.entityType == SyncEntities.sale)
            e.id: 'the person who made it needs to sign in on this till',
      },
    );
  }

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async => const SyncPullResult.empty();
}

void main() {
  late Database db;
  var clock = DateTime.utc(2026, 1, 1, 12);

  Future<void> queue(String id, String type, int second) async {
    await db.insert('sync_outbox', {
      'id': id,
      'entity_type': type,
      'entity_id': '$type-$id',
      'operation': SyncOperations.upsert,
      'payload': jsonEncode({
        type: {'id': id},
      }),
      'created_at': DateTime.utc(2026, 1, 1, 0, 0, second).toIso8601String(),
    });
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    // Round 5 B1: a new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
    clock = DateTime.utc(2026, 1, 1, 12);
  });

  tearDown(() => db.close());

  test('backoff doubles per attempt and caps at an hour', () {
    expect(
      [for (var i = 1; i <= 8; i++) SqfliteSyncOutboxRepository.backoffFor(i)],
      const [
        Duration(minutes: 2),
        Duration(minutes: 4),
        Duration(minutes: 8),
        Duration(minutes: 16),
        Duration(minutes: 32),
        Duration(minutes: 60),
        Duration(minutes: 60),
        Duration(minutes: 60),
      ],
    );
  });

  test('250 deferred entries no longer block a newer one', () async {
    for (var i = 0; i < 250; i++) {
      await queue('s${i.toString().padLeft(3, '0')}', SyncEntities.sale, 0);
    }
    await queue('cash-new', SyncEntities.cashMovement, 30);
    final outbox = SqfliteSyncOutboxRepository(db, now: () => clock);
    final backend = _DeferSalesBackend();
    final service = SyncService(outbox, backend, now: () => clock);

    // Cycle 1: the first 200 sales are deferred and backed off.
    await service.syncNow();
    // Cycle 2: the remaining 50 sales and the new cash movement go up; the
    // cash movement lands even though older deferred sales still exist.
    await service.syncNow();

    final synced = await db.query(
      'sync_outbox',
      where: 'id = ? AND synced_at IS NOT NULL',
      whereArgs: ['cash-new'],
    );
    expect(synced, hasLength(1));
    expect(backend.batches[1], contains('cash-new'));
    expect(await outbox.pendingCount(), 250);
    expect(await outbox.pending(), isEmpty);

    final summary = await outbox.deferralSummary();
    expect(summary.count, 250);
    expect(
      summary.topReason,
      'the person who made it needs to sign in on this till',
    );
    expect(
      service.status.value.deferredLine,
      '250 waiting: the person who made it needs to sign in on this till',
    );

    // After the wait they are offered again.
    clock = clock.add(const Duration(minutes: 3));
    expect(await outbox.pending(limit: 500), hasLength(250));
  });

  test('a deferred entry waits, then comes back with a longer wait', () async {
    await queue('s1', SyncEntities.sale, 0);
    final outbox = SqfliteSyncOutboxRepository(db, now: () => clock);
    await outbox.markDeferred({'s1': 'waiting'});
    expect(await outbox.pending(), isEmpty);
    clock = clock.add(const Duration(minutes: 2));
    expect(await outbox.pending(), hasLength(1));
    await outbox.markDeferred({'s1': 'waiting'});
    clock = clock.add(const Duration(minutes: 3));
    expect(await outbox.pending(), isEmpty);
    clock = clock.add(const Duration(minutes: 1));
    expect(await outbox.pending(), hasLength(1));
    final row = (await db.query('sync_outbox')).single;
    expect(row['attempt_count'], 2);
  });

  test('pending order breaks created_at ties by id (SYNC-08)', () async {
    await queue('b', SyncEntities.sale, 0);
    await queue('a', SyncEntities.sale, 0);
    final outbox = SqfliteSyncOutboxRepository(db);
    expect((await outbox.pending()).map((e) => e.id), ['a', 'b']);
  });

  test('status line is empty when nothing is deferred', () {
    expect(const SyncStatus(configured: true).deferredLine, isNull);
  });
}
