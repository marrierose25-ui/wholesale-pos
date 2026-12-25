import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';

/// A gateway that refuses any request whose entries add up to more than
/// [limitBytes] with 413, and applies everything else.
class _CappedBackend implements SyncBackend {
  _CappedBackend(this.limitBytes);

  final int limitBytes;
  final List<int> batchSizes = [];
  int refusals = 0;

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async {
    final bytes = entries.fold<int>(
      0,
      (sum, e) => sum + utf8.encode(jsonEncode(e.payload)).length,
    );
    if (bytes > limitBytes) {
      refusals++;
      throw const SyncPayloadTooLargeException();
    }
    batchSizes.add(entries.length);
    return SyncPushOutcome(acked: entries.map((e) => e.id).toSet());
  }

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async => const SyncPullResult.empty();
}

/// Applies only the entries whose id is in [applied]; the rest come back with
/// no verdict (a failed store), exactly like a partial server answer.
class _PartialBackend implements SyncBackend {
  _PartialBackend(this.applied);

  final Set<String> applied;

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome(
        acked: entries.map((e) => e.id).where(applied.contains).toSet(),
      );

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async => const SyncPullResult.empty();
}

void main() {
  late Database db;
  late SqfliteSyncOutboxRepository outbox;
  final savedBatch = SyncService.maxBatchBytes;
  final savedEntry = SyncService.maxEntryBytes;

  Future<void> queue(String id, int payloadChars, {int order = 0}) async {
    await db.insert('sync_outbox', {
      'id': id,
      'entity_type': SyncEntities.sale,
      'entity_id': 'sale-$id',
      'operation': SyncOperations.upsert,
      'payload': jsonEncode({
        'sale': {'id': 'sale-$id', 'notes': 'x' * payloadChars},
      }),
      'created_at': DateTime.utc(2026, 1, 1, 0, 0, order).toIso8601String(),
      'synced_at': null,
    });
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    // Round 5 B1: a new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
    outbox = SqfliteSyncOutboxRepository(db);
  });

  tearDown(() async {
    SyncService.maxBatchBytes = savedBatch;
    SyncService.maxEntryBytes = savedEntry;
    await db.close();
  });

  test('batches stay under the byte cap and all drain in one cycle', () async {
    SyncService.maxBatchBytes = 3000;
    for (var i = 0; i < 10; i++) {
      await queue('e$i', 1000, order: i);
    }
    final backend = _CappedBackend(1 << 30);
    final result = await SyncService(outbox, backend).syncNow();

    expect(result.pushed, 10);
    expect(await outbox.pendingCount(), 0);
    // ~1 KB each and a 3 KB cap: never more than two per request.
    expect(backend.batchSizes.every((n) => n <= 2), isTrue);
  });

  test('a 413 halves the batch until the queue drains', () async {
    for (var i = 0; i < 8; i++) {
      await queue('e$i', 1000, order: i);
    }
    // The client cap allows everything, but the gateway refuses more than
    // about 2.5 KB per request.
    final backend = _CappedBackend(2500);
    final result = await SyncService(outbox, backend).syncNow();

    expect(result.pushed, 8);
    expect(await outbox.pendingCount(), 0);
    expect(backend.refusals, greaterThan(0));
    expect(await outbox.quarantinedCount(), 0);
  });

  test('an entry that can never fit is quarantined, the rest go up', () async {
    SyncService.maxEntryBytes = 5000;
    await queue('big', 6000, order: 0);
    await queue('small', 100, order: 1);
    final backend = _CappedBackend(1 << 30);
    final result = await SyncService(outbox, backend).syncNow();

    expect(result.pushed, 1);
    expect(await outbox.pendingCount(), 0);
    final quarantined = await outbox.quarantined();
    expect(quarantined.single.id, 'big');
  });

  test('a single entry refused with 413 is quarantined', () async {
    await queue('huge', 4000, order: 0);
    await queue('ok', 100, order: 1);
    final backend = _CappedBackend(3000);
    await SyncService(outbox, backend).syncNow();

    expect((await outbox.quarantined()).single.id, 'huge');
    expect(await outbox.pendingCount(), 0);
  });

  test('a partial answer acks the applied rows and keeps the rest', () async {
    await queue('a', 10, order: 0);
    await queue('b', 10, order: 1);
    final result = await SyncService(outbox, _PartialBackend({'a'})).syncNow();

    expect(result.pushed, 1);
    final left = await outbox.pending();
    expect(left.map((e) => e.id), ['b']);
    expect(await outbox.quarantinedCount(), 0);
  });
  test('different writers of one faktur are sent in separate batches', () async {
    for (final (i, actor) in ['owner', 'cashier'].indexed) {
      await db.insert('sync_outbox', {
        'id': 'edit-$i',
        'entity_type': SyncEntities.bulkOrder,
        'entity_id': 'faktur',
        'operation': SyncOperations.upsert,
        'payload': jsonEncode({'actor_id': actor, 'bulk_order': {'id': 'faktur'}}),
        'created_at': DateTime.utc(2026, 1, 1, 0, 0, i).toIso8601String(),
      });
    }
    final backend = _CappedBackend(1 << 30);
    final result = await SyncService(outbox, backend).syncNow();
    expect(result.pushed, 2);
    expect(backend.batchSizes, [1, 1]);
  });

}
