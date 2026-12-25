import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_store.dart';

/// Request 3 P0 regression: a queued row must never borrow another user's
/// grant. A creates a sale offline; B signs in later; only B holds a grant.
/// The sale's primary actor must resolve to NOTHING (deferred server-side),
/// never to B.
void main() {
  late Database db;
  late ActorGrantStore store;

  SyncOutboxEntry entry(
    String type,
    String id,
    Map<String, dynamic> payload,
  ) => SyncOutboxEntry(
    id: 'out-$id',
    entityType: type,
    entityId: id,
    operation: 'UPSERT',
    payloadJson: jsonEncode(payload),
    createdAt: DateTime(2026),
  );

  setUp(() async {
    sqfliteFfiInit();
    db = await LocalDatabase.openInMemory();
    store = ActorGrantStore(db);
  });

  tearDown(() async => db.close());

  test('sale by A defers when only B has a grant', () async {
    await store.save('user-a', grant: 'grant-a');
    await store.clear('user-a'); // A never signed in on this device
    await store.save('user-b', grant: 'grant-b');
    store.currentUserId = 'user-b';

    final sale = entry(SyncEntities.sale, 'sale-1', {
      'sale': {'id': 'sale-1', 'cashier_id': 'user-a'},
      'items': [],
    });
    final grants = await store.grantsForEntry(sale);
    expect(grants, isNotNull);
    expect(
      grants!.primary,
      isNull,
      reason: 'B\'s grant must never stand in as A\'s primary actor',
    );
    expect(grants.byActor.containsKey('user-a'), isFalse);
  });

  test('cash movement by A defers when only B has a grant', () async {
    await store.save('user-b', grant: 'grant-b');
    store.currentUserId = 'user-b';

    final movement = entry(SyncEntities.cashMovement, 'cm-1', {
      'cash_movement': {'id': 'cm-1', 'user_id': 'user-a', 'type': 'DEPOSIT'},
    });
    final grants = await store.grantsForEntry(movement);
    expect(grants, isNotNull);
    expect(grants!.primary, isNull);
  });

  test('sale resolves its own actor grant when present', () async {
    await store.save('user-a', grant: 'grant-a');
    await store.save('user-b', grant: 'grant-b');
    store.currentUserId = 'user-b';

    final sale = entry(SyncEntities.sale, 'sale-2', {
      'sale': {'id': 'sale-2', 'cashier_id': 'user-a'},
      'items': [],
    });
    final grants = await store.grantsForEntry(sale);
    expect(grants!.primary, 'grant-a');
  });

  test('an item changed by the owner goes out as the owner later on', () async {
    addTearDown(() => store.currentUserId = null);
    await store.save('owner', grant: 'grant-owner');
    await store.save('cashier', grant: 'grant-cashier');
    store.currentUserId = 'owner';
    await db.transaction(
      (txn) => SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.posCustomer,
        entityId: 'c1',
        row: {'id': 'c1', 'name': 'Aymen'},
      ),
    );
    store.currentUserId = 'cashier';
    final queued = (await SqfliteSyncOutboxRepository(db).pending())
        .singleWhere((e) => e.entityId == 'c1');
    expect((await store.grantsForEntry(queued))!.primary, 'grant-owner');
  });

  test('faktur payment selects the writer grant while a cashier is signed in', () async {
    await store.save('owner', grant: 'grant-owner');
    await store.save('cashier', grant: 'grant-cashier');
    store.currentUserId = 'cashier';
    final payment = entry(SyncEntities.bulkOrderPayment, 'payment', {
      'actor_id': 'owner',
      'bulk_order_payment': {'id': 'payment', 'created_by': 'owner'},
    });
    final grants = await store.grantsForEntry(payment);
    expect(grants!.primary, 'grant-owner');
    expect(grants.byActor.keys, contains('owner'));
  });


}
