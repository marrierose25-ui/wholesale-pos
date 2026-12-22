import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

/// Direct Purchase: atomic buy-and-stock posting, idempotency, validation,
/// unit/name snapshots and sole-outbox-owner sync semantics.
void main() {
  late Database db;
  late DirectPurchaseRepository purchases;

  const ownerId = 'u-owner';

  Future<void> seed() async {
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId, 'username': 'o', 'password_hash': 'x', 'salt': 'y',
      'role': 'OWNER', 'created_at': now,
    });
    for (final s in [('store-a', 'Main'), ('store-b', 'Branch')]) {
      await db.insert('stores', {
        'id': s.$1, 'name': s.$2, 'pos_direct_deduction': 1,
        'created_at': now, 'updated_at': now, 'deleted_at': null,
      });
    }
    for (final p in [('prod-1', 'Flour', 'F-1'), ('prod-2', 'Sugar', 'S-1')]) {
      await db.insert('products', {
        'id': p.$1, 'name': p.$2, 'code': p.$3, 'category': null, 'unit': 'Kg',
        'selling_price_minor_units': 100, 'bought_price_minor_units': 60,
        'is_active': 1, 'created_at': now, 'updated_at': now,
      });
    }
    await db.insert('store_inventory', {
      'id': 'si-1', 'store_id': 'store-a', 'product_id': 'prod-1',
      'on_hand_milliunits': 0, 'cloud_on_hand_milliunits': 0,
      'reorder_milliunits': 0, 'movement_sync_seq': 0,
      'created_at': now, 'updated_at': now, 'deleted_at': null,
    });
  }

  Future<int> onHand(String store, String product) async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [store, product],
    );
    return rows.isEmpty ? -1 : (rows.first['on_hand_milliunits'] as num).toInt();
  }

  List<DirectPurchaseLineInput> twoLines() => const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 10000,
          unitCostMinorUnits: 500,
        ),
        DirectPurchaseLineInput(
          productId: 'prod-2',
          quantityMilliunits: 2000,
          unitCostMinorUnits: 300,
        ),
      ];

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    // Round 5 B1: a new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
    await seed();
    purchases = SqfliteDirectPurchaseRepository(db);
  });

  tearDown(() => db.close());

  test('posts purchase + lines + stock atomically with snapshots', () async {
    final p = await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'cash',
      lines: twoLines(),
      userId: ownerId,
    );
    expect(p.status, 'POSTED');
    expect(p.paymentMethod, 'CASH');
    expect(p.purchasedBy, ownerId);
    expect(p.lines, hasLength(2));
    // 10kg*500 + 2kg*300 = 5000+600 minor units, exact integer math.
    expect(p.totalMinorUnits, 5600);
    // Snapshots: name + unit preserved per line.
    expect(p.lines.first.productName, 'Flour');
    expect(p.lines.first.unit, 'Kg');
    expect(p.lines.first.lineTotalMinorUnits, 5000);
    // Stock: prod-1 existed at store-a (0 -> 10000); prod-2 had no row and
    // was created inbound-only.
    expect(await onHand('store-a', 'prod-1'), 10000);
    expect(await onHand('store-a', 'prod-2'), 2000);
    // Other store untouched.
    expect(await onHand('store-b', 'prod-1'), -1);
    expect(await onHand('store-b', 'prod-2'), -1);
    // One POSTED PURCHASE_RECEIPT operation + two movements.
    final ops = await db.query(
      'stock_operations',
      where: "id = ? AND kind = 'PURCHASE_RECEIPT' AND status = 'POSTED'",
      whereArgs: ['dp-${p.id}'],
    );
    expect(ops, hasLength(1));
    final movements = await db.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: ['dp-${p.id}'],
    );
    expect(movements, hasLength(2));
    // Sole outbox owner: one direct_purchase entry, no stock_operation echo.
    final outbox = await db.query(
      'sync_outbox',
      where: 'entity_id = ?',
      whereArgs: [p.id],
    );
    expect(outbox.single['entity_type'], 'direct_purchase');
    final echo = await db.query(
      'sync_outbox',
      where: "entity_type = 'stock_operation' AND entity_id = ?",
      whereArgs: ['dp-${p.id}'],
    );
    expect(echo, isEmpty);
  });

  test('idempotent replay returns the same purchase, no double stock',
      () async {
    const id = 'dp-fixed-1';
    final p1 = await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'BANK',
      lines: [
        const DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 1000,
          unitCostMinorUnits: 100,
        ),
      ],
      purchaseId: id,
      userId: ownerId,
    );
    final p2 = await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'BANK',
      lines: [
        const DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 1000,
          unitCostMinorUnits: 100,
        ),
      ],
      purchaseId: id,
      userId: ownerId,
    );
    expect(p2.id, p1.id);
    expect(await onHand('store-a', 'prod-1'), 1000);
    expect(await purchases.getPurchases(), hasLength(1));
    // Same id with a different store is an idempotency conflict.
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-b',
        paymentMethod: 'BANK',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 100,
          ),
        ],
        purchaseId: id,
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('invalid input rejected atomically — no partial purchase', () async {
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [],
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 0,
            unitCostMinorUnits: 100,
          ),
        ],
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 1000,
            unitCostMinorUnits: -5,
          ),
        ],
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-missing',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 100,
          ),
        ],
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'VISA',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 100,
          ),
        ],
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    // Nothing persisted anywhere.
    expect(await purchases.getPurchases(), isEmpty);
    expect(await onHand('store-a', 'prod-1'), 0);
    expect(await db.query('stock_movements'), isEmpty);
    expect(await db.query('sync_outbox'), isEmpty);
  });

  test('unit snapshot survives a later catalogue rename', () async {
    final p = await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'LOAN',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 500,
          unitCostMinorUnits: 50,
        ),
      ],
      userId: ownerId,
    );
    await db.update(
      'products',
      {'name': 'Bread Flour', 'unit': 'Bag'},
      where: 'id = ?',
      whereArgs: ['prod-1'],
    );
    final fetched = await purchases.getPurchase(p.id);
    expect(fetched!.lines.single.productName, 'Flour');
    expect(fetched.lines.single.unit, 'Kg');
    expect(fetched.lines.single.lineTotalMinorUnits, 25);
  });

  test('getPurchases filters by store and orders newest first', () async {
    await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 100,
          unitCostMinorUnits: 10,
        ),
      ],
      userId: ownerId,
    );
    await purchases.createPurchase(
      storeId: 'store-b',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-2',
          quantityMilliunits: 100,
          unitCostMinorUnits: 10,
        ),
      ],
      userId: ownerId,
    );
    expect(await purchases.getPurchases(), hasLength(2));
    expect(await purchases.getPurchases(storeId: 'store-a'), hasLength(1));
    expect(
      (await purchases.getPurchases(storeId: 'store-a')).single.storeId,
      'store-a',
    );
  });

  test(
      'restart after commit-but-before-ack: recovery recognizes the '
      'purchase and retry never doubles stock', () async {
    const id = 'dp-crash-commit';
    final posted = await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 4000,
          unitCostMinorUnits: 250,
        ),
      ],
      purchaseId: id,
      userId: ownerId,
    );
    expect(posted.id, id);
    expect(await onHand('store-a', 'prod-1'), 4000);

    // Simulate the crash: the transaction committed but the UI never
    // acknowledged, so discardPendingPurchase was never called. A fresh
    // repository instance over the same database is the restarted app.
    final restarted = SqfliteDirectPurchaseRepository(db);
    final recovery = await restarted.recoverPendingPurchases();
    expect(recovery.pending, isEmpty);
    expect(recovery.committed.map((p) => p.id), [id]);
    expect(recovery.committed.single.storeId, 'store-a');
    expect(recovery.committed.single.lines.single.unit, 'Kg');

    // Recovery is READ-ONLY: the committed intent keeps being reported
    // until the caller acknowledges the outcome — it is never deleted
    // before the user has been told.
    final again = await restarted.recoverPendingPurchases();
    expect(again.committed.map((p) => p.id), [id]);
    expect(again.pending, isEmpty);
    final again2 = await restarted.recoverPendingPurchases();
    expect(again2.committed.map((p) => p.id), [id]);

    // Only an explicit discard after acknowledgment drops the record;
    // then recovery is clean.
    await restarted.discardPendingPurchase(id);
    final resolved = await restarted.recoverPendingPurchases();
    expect(resolved.committed, isEmpty);
    expect(resolved.pending, isEmpty);

    // An identical retry under the original id returns the existing
    // transaction; stock is never increased twice.
    final retry = await restarted.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 4000,
          unitCostMinorUnits: 250,
        ),
      ],
      purchaseId: id,
      userId: ownerId,
    );
    expect(retry.id, id);
    expect(await restarted.getPurchases(), hasLength(1));
    expect(await onHand('store-a', 'prod-1'), 4000);
    // A conflicting retry under the same id is still rejected.
    await expectLater(
      restarted.createPurchase(
        storeId: 'store-b',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 4000,
            unitCostMinorUnits: 250,
          ),
        ],
        purchaseId: id,
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
  });

  test(
      'failure before commit leaves a recoverable intent; retry under the '
      'original id posts exactly once', () async {
    // The transaction rolls back (unknown product) but the durable intent
    // written before it survives — this is the pre-commit crash window.
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'BANK',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-missing',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 100,
          ),
        ],
        purchaseId: 'dp-lost',
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    expect(await purchases.getPurchases(), isEmpty);
    expect(await onHand('store-a', 'prod-1'), 0);

    // After a restart the intent is pending — recoverable, not committed.
    final restarted = SqfliteDirectPurchaseRepository(db);
    final recovery = await restarted.recoverPendingPurchases();
    expect(recovery.committed, isEmpty);
    expect(recovery.pending, hasLength(1));
    final intent = recovery.pending.single;
    expect(intent.purchaseId, 'dp-lost');
    expect(intent.storeId, 'store-a');
    expect(intent.paymentMethod, 'BANK');
    expect(intent.userId, ownerId);

    // The cashier corrects the line and reposts under the ORIGINAL id —
    // same store and method, so it is the same transaction identity.
    final posted = await restarted.createPurchase(
      storeId: intent.storeId,
      paymentMethod: intent.paymentMethod,
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 7000,
          unitCostMinorUnits: 400,
        ),
      ],
      purchaseId: intent.purchaseId,
      userId: intent.userId,
    );
    expect(posted.id, 'dp-lost');
    expect(await onHand('store-a', 'prod-1'), 7000);

    // Recovery now recognizes it as committed; exactly one purchase and
    // one inventory increase exist.
    final after = await restarted.recoverPendingPurchases();
    expect(after.committed.map((p) => p.id), ['dp-lost']);
    expect(after.pending, isEmpty);
    expect(await restarted.getPurchases(), hasLength(1));
    expect(
      await db.query(
        'stock_movements',
        where: "operation_id = 'dp-dp-lost'",
      ),
      hasLength(1),
    );
  });

  test('discardPendingPurchase drops an unresolved intent', () async {
    await expectLater(
      purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-missing',
            quantityMilliunits: 1000,
            unitCostMinorUnits: 100,
          ),
        ],
        purchaseId: 'dp-abandoned',
        userId: ownerId,
      ),
      throwsA(isA<Exception>()),
    );
    await purchases.discardPendingPurchase('dp-abandoned');
    final recovery = await purchases.recoverPendingPurchases();
    expect(recovery.pending, isEmpty);
    expect(recovery.committed, isEmpty);
    // Unknown ids are ignored.
    await purchases.discardPendingPurchase('dp-never-existed');
  });

  test('purchased_at and created_at are stored as UTC instants', () async {
    await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 1000,
          unitCostMinorUnits: 100,
        ),
      ],
      purchaseId: 'dp-utc',
      userId: ownerId,
    );
    final row = (await db.query(
      'direct_purchases',
      where: 'id = ?',
      whereArgs: ['dp-utc'],
    ))
        .single;
    final purchasedAt = DateTime.parse(row['purchased_at'] as String);
    final createdAt = DateTime.parse(row['created_at'] as String);
    // Explicit UTC: the stored string carries a Z/zero-offset instant, so
    // the cloud timestamptz column stores the same absolute moment.
    expect(purchasedAt.isUtc, isTrue);
    expect(createdAt.isUtc, isTrue);
    expect(row['purchased_at'] as String, endsWith('Z'));
    // purchased_at and created_at name the same stored instant.
    expect(row['created_at'], row['purchased_at']);
    // A non-UTC representation of the same instant (e.g. a device in
    // UTC+5:30) parses to the identical epoch — no local-offset drift:
    // the +05:30 wall time is the UTC instant plus the offset.
    final plus530 = purchasedAt.add(const Duration(hours: 5, minutes: 30));
    final asOffset = DateTime.parse(
      plus530.toIso8601String().replaceFirst('Z', '+05:30'),
    );
    expect(
      asOffset.millisecondsSinceEpoch,
      purchasedAt.millisecondsSinceEpoch,
    );
  });

  group('complete purchase identity on replay', () {
    const pid = 'dp-identity';
    const owner2 = 'u-owner2';

    List<DirectPurchaseLineInput> baseLines() => const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 4000,
            unitCostMinorUnits: 250,
          ),
          DirectPurchaseLineInput(
            productId: 'prod-2',
            quantityMilliunits: 2000,
            unitCostMinorUnits: 300,
          ),
        ];

    Future<void> postBase() => purchases.createPurchase(
          storeId: 'store-a',
          paymentMethod: 'CASH',
          notes: '  restock  ',
          lines: baseLines(),
          purchaseId: pid,
          userId: ownerId,
        );

    /// Every rejected replay must leave the committed purchase, its stock
    /// operation, its movements and the balances completely untouched.
    Future<void> expectConflict(Future<DirectPurchase> attempt) async {
      await expectLater(
        attempt,
        throwsA(
          predicate(
            (e) => e.toString().contains('different transaction'),
          ),
        ),
      );
      expect(await purchases.getPurchases(), hasLength(1));
      expect(await db.query('direct_purchases'), hasLength(1));
      expect(
        await db.query(
          'direct_purchase_lines',
          where: 'purchase_id = ?',
          whereArgs: [pid],
        ),
        hasLength(2),
      );
      expect(
        await db.query(
          'stock_operations',
          where: 'id = ?',
          whereArgs: ['dp-$pid'],
        ),
        hasLength(1),
      );
      expect(
        await db.query(
          'stock_movements',
          where: 'operation_id = ?',
          whereArgs: ['dp-$pid'],
        ),
        hasLength(2),
      );
      expect(await onHand('store-a', 'prod-1'), 4000);
      expect(await onHand('store-a', 'prod-2'), 2000);
    }

    Future<DirectPurchase> replay({
      String storeId = 'store-a',
      String paymentMethod = 'CASH',
      String? notes = 'restock',
      String userId = ownerId,
      List<DirectPurchaseLineInput>? lines,
    }) =>
        purchases.createPurchase(
          storeId: storeId,
          paymentMethod: paymentMethod,
          notes: notes,
          lines: lines ?? baseLines(),
          purchaseId: pid,
          userId: userId,
        );

    setUp(() async {
      await db.insert('users', {
        'id': owner2,
        'username': 'o2',
        'password_hash': 'x',
        'salt': 'y',
        'role': 'OWNER',
        'created_at': DateTime.now().toIso8601String(),
      });
      await postBase();
    });

    test('identical replay — including whitespace-normalized notes — '
        'returns the existing purchase', () async {
      // Stored notes were '  restock  ' -> trimmed to 'restock'; a retry
      // sending 'restock' or '  restock  ' again is the same identity.
      final again = await replay();
      expect(again.id, pid);
      expect(await purchases.getPurchases(), hasLength(1));
      expect(await onHand('store-a', 'prod-1'), 4000);
      final again2 = await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        notes: '  restock  ',
        lines: baseLines(),
        purchaseId: pid,
        userId: ownerId,
      );
      expect(again2.id, pid);
      expect(await purchases.getPurchases(), hasLength(1));
      expect(await onHand('store-a', 'prod-1'), 4000);
    });

    test('every materially different field is rejected', () async {
      await expectConflict(replay(storeId: 'store-b'));
      await expectConflict(replay(paymentMethod: 'BANK'));
      await expectConflict(replay(notes: 'different'));
      await expectConflict(replay(notes: null));
      await expectConflict(replay(userId: owner2));
      await expectConflict(
        replay(
          lines: const [
            DirectPurchaseLineInput(
              productId: 'prod-2', // different product
              quantityMilliunits: 4000,
              unitCostMinorUnits: 250,
            ),
            DirectPurchaseLineInput(
              productId: 'prod-2',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 300,
            ),
          ],
        ),
      );
      await expectConflict(
        replay(
          lines: const [
            DirectPurchaseLineInput(
              productId: 'prod-1',
              quantityMilliunits: 4001, // different quantity
              unitCostMinorUnits: 250,
            ),
            DirectPurchaseLineInput(
              productId: 'prod-2',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 300,
            ),
          ],
        ),
      );
      await expectConflict(
        replay(
          lines: const [
            DirectPurchaseLineInput(
              productId: 'prod-1',
              quantityMilliunits: 4000,
              unitCostMinorUnits: 251, // different unit price
            ),
            DirectPurchaseLineInput(
              productId: 'prod-2',
              quantityMilliunits: 2000,
              unitCostMinorUnits: 300,
            ),
          ],
        ),
      );
      // Missing line.
      await expectConflict(
        replay(
          lines: const [
            DirectPurchaseLineInput(
              productId: 'prod-1',
              quantityMilliunits: 4000,
              unitCostMinorUnits: 250,
            ),
          ],
        ),
      );
      // Additional line.
      await expectConflict(
        replay(
          lines: [
            ...baseLines(),
            const DirectPurchaseLineInput(
              productId: 'prod-1',
              quantityMilliunits: 100,
              unitCostMinorUnits: 100,
            ),
          ],
        ),
      );
      // Reordered lines conflict: line order is persisted identity.
      await expectConflict(
        replay(lines: [baseLines()[1], baseLines()[0]]),
      );
    });

    test('duplicate-line masking is rejected in both directions',
        () async {
      // Direction 1: stored [A, A], replay [A, B] — count matches, the
      // second position differs.
      const dupId = 'dp-dup-aa';
      const lineA = DirectPurchaseLineInput(
        productId: 'prod-1',
        quantityMilliunits: 1000,
        unitCostMinorUnits: 100,
      );
      const lineB = DirectPurchaseLineInput(
        productId: 'prod-2',
        quantityMilliunits: 1000,
        unitCostMinorUnits: 100,
      );
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [lineA, lineA],
        purchaseId: dupId,
        userId: ownerId,
      );
      await expectLater(
        purchases.createPurchase(
          storeId: 'store-a',
          paymentMethod: 'CASH',
          lines: const [lineA, lineB],
          purchaseId: dupId,
          userId: ownerId,
        ),
        throwsA(
          predicate(
            (e) => e.toString().contains('different transaction'),
          ),
        ),
      );
      expect(
        await db.query(
          'direct_purchase_lines',
          where: 'purchase_id = ?',
          whereArgs: [dupId],
        ),
        hasLength(2),
      );

      // Direction 2: stored [A, B], replay [A, A] — the case a naive
      // per-line membership check accepts silently.
      const dupId2 = 'dp-dup-ab';
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [lineA, lineB],
        purchaseId: dupId2,
        userId: ownerId,
      );
      await expectLater(
        purchases.createPurchase(
          storeId: 'store-a',
          paymentMethod: 'CASH',
          lines: const [lineA, lineA],
          purchaseId: dupId2,
          userId: ownerId,
        ),
        throwsA(
          predicate(
            (e) => e.toString().contains('different transaction'),
          ),
        ),
      );
      // Neither masking attempt moved stock a second time: prod-1 got
      // 4000 (base) + 2000 (dup-aa) + 1000 (dup-ab) = 7000, prod-2 got
      // 2000 + 1000 = 3000.
      expect(await onHand('store-a', 'prod-1'), 7000);
      expect(await onHand('store-a', 'prod-2'), 3000);
      expect(await purchases.getPurchases(), hasLength(3));
    });
  });

  test('pack-unit products post stock in smallest units', () async {
    // prod-3: 1 Bag = 25 Kg (smallest unit). Buying 2 Bags must land
    // 50 Kg = 50000 smallest-unit milliunits, while the purchase line
    // keeps the biggest-unit quantity and per-unit cost.
    final now = DateTime.now().toIso8601String();
    await db.insert('products', {
      'id': 'prod-3', 'name': 'Rice', 'code': 'R-1', 'category': null,
      'unit': 'Bag',
      'pack_units_json':
          '[{"unit":"Kg","factor_milliunits":25000}]',
      'selling_price_minor_units': 100, 'bought_price_minor_units': 60,
      'is_active': 1, 'created_at': now, 'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si-3', 'store_id': 'store-a', 'product_id': 'prod-3',
      'on_hand_milliunits': 0, 'cloud_on_hand_milliunits': 0,
      'reorder_milliunits': 0, 'movement_sync_seq': 0,
      'created_at': now, 'updated_at': now, 'deleted_at': null,
    });

    await purchases.createPurchase(
      storeId: 'store-a',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-3',
          quantityMilliunits: 2000, // 2 Bags
          unitCostMinorUnits: 5000, // per Bag
        ),
      ],
      purchaseId: 'dp-bags',
      userId: ownerId,
    );

    expect(await onHand('store-a', 'prod-3'), 50000);
    final lines = await db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: ['dp-bags'],
    );
    expect(lines.single['quantity_milliunits'], 2000);
    expect(lines.single['unit'], 'Bag');
    expect(lines.single['unit_cost_minor_units'], 5000);
  });

  group('lastUnitCostPerSmallestUnitMm', () {
    /// prod-carton: 1 Carton = 24 Pieces. factorAt(0) = 24000,
    /// factorAt(1) = 1000.
    Future<void> seedCarton() async {
      final now = DateTime.now().toIso8601String();
      await db.insert('products', {
        'id': 'prod-carton', 'name': 'Flour Carton', 'code': 'FC-1',
        'category': null, 'unit': 'Carton',
        'pack_units_json':
            '[{"unit":"Piece","factor_milliunits":24000}]',
        'selling_price_minor_units': 300000,
        'bought_price_minor_units': 240000,
        'is_active': 1, 'created_at': now, 'updated_at': now,
      });
    }

    /// A posted goods receipt for prod-carton at [costMinor] per biggest
    /// unit (Carton), timestamped [receivedAt]/[createdAt]. Receipt lines
    /// always carry the biggest-unit cost, like the order line they copy.
    Future<void> seedReceipt({
      required String id,
      required String productId,
      required int costMinor,
      required String receivedAt,
    }) async {
      final now = DateTime.now().toIso8601String();
      await db.insert('suppliers', {
        'id': 'sup-$id', 'name': 'Supplier $id', 'created_by': ownerId,
        'created_at': now, 'updated_at': now,
      });
      await db.insert('purchase_orders', {
        'id': 'po-$id', 'supplier_id': 'sup-$id', 'store_id': 'store-a',
        'status': 'ORDERED', 'created_by': ownerId,
        'created_at': now, 'updated_at': now,
      });
      await db.insert('purchase_order_lines', {
        'id': 'pol-$id', 'order_id': 'po-$id', 'product_id': productId,
        'line_no': 1, 'ordered_milliunits': 24000, 'received_milliunits': 0,
        'unit_cost_minor_units': costMinor,
      });
      await db.insert('purchase_receipts', {
        'id': 'rcpt-$id', 'order_id': 'po-$id', 'store_id': 'store-a',
        'received_by': ownerId, 'received_at': receivedAt,
        'created_at': receivedAt,
      });
      await db.insert('purchase_receipt_lines', {
        'id': 'rl-$id', 'receipt_id': 'rcpt-$id', 'order_line_id': 'pol-$id',
        'product_id': productId, 'quantity_milliunits': 1000,
        'unit_cost_minor_units': costMinor,
      });
    }

    test('converts the newest billed-unit cost to cost_mm per smallest unit',
        () async {
      await seedCarton();
      // Older purchase through the repository: 24 Cartons at 2400.00 ->
      // 100.00 per Piece (cost_mm 10,000,000).
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-carton',
            quantityMilliunits: 24000, // 24 Cartons
            unitCostMinorUnits: 240000, // per Carton
          ),
        ],
        purchaseId: 'dp-carton-old',
        userId: ownerId,
      );
      // Newer purchase billed per Piece at 120.00, inserted directly so
      // its business timestamp is unambiguously later -> 12,000,000 cost_mm.
      final later = DateTime.now().toUtc().add(const Duration(days: 1));
      final laterIso = later.toIso8601String();
      await db.insert('direct_purchases', {
        'id': 'dp-carton-new', 'store_id': 'store-a',
        'payment_method': 'CASH', 'notes': null, 'status': 'POSTED',
        'purchased_by': ownerId, 'purchased_at': laterIso,
        'created_at': laterIso,
      });
      await db.insert('direct_purchase_lines', {
        'id': 'dl-carton-new', 'purchase_id': 'dp-carton-new', 'line_no': 1,
        'product_id': 'prod-carton', 'product_name': 'Flour Carton',
        'unit': 'Piece', 'quantity_milliunits': 1000,
        'unit_cost_minor_units': 12000, 'unit_factor_milliunits': 1000,
      });
      // cost_mm is per ONE smallest unit: 120.00 minor * 1e6 / 1000.
      expect(
        await purchases.lastUnitCostPerSmallestUnitMm('prod-carton'),
        12000000,
      );
    });

    test('a newer posted receipt beats an older direct purchase', () async {
      await seedCarton();
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-carton',
            quantityMilliunits: 24000,
            unitCostMinorUnits: 240000,
          ),
        ],
        purchaseId: 'dp-before-receipt',
        userId: ownerId,
      );
      // Receipt dated tomorrow: 1300.00 per Carton -> cost_mm
      // 130000 * 1e6 / 24000 = 5,416,666.67 -> 5416667.
      final tomorrow = DateTime.now()
          .toUtc()
          .add(const Duration(days: 1))
          .toIso8601String();
      await seedReceipt(
        id: 'newer',
        productId: 'prod-carton',
        costMinor: 130000,
        receivedAt: tomorrow,
      );
      expect(
        await purchases.lastUnitCostPerSmallestUnitMm('prod-carton'),
        5416667,
      );
    });

    test('an older receipt loses to a newer direct purchase', () async {
      await seedCarton();
      await seedReceipt(
        id: 'older',
        productId: 'prod-carton',
        costMinor: 130000,
        receivedAt: '2020-01-01T00:00:00.000Z',
      );
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-carton',
            quantityMilliunits: 24000,
            unitCostMinorUnits: 240000,
          ),
        ],
        purchaseId: 'dp-after-receipt',
        userId: ownerId,
      );
      // 240000 * 1e6 / 24000 = 10,000,000.
      expect(
        await purchases.lastUnitCostPerSmallestUnitMm('prod-carton'),
        10000000,
      );
    });

    test('legacy NULL-factor lines resolve to the biggest unit', () async {
      await seedCarton();
      final now = DateTime.now().toUtc().toIso8601String();
      // Pre-multi-unit row: unit_factor_milliunits NULL meant "biggest
      // unit" — 48.00 per Carton -> 2.00 per Piece -> 200,000 cost_mm.
      await db.insert('direct_purchases', {
        'id': 'dp-legacy', 'store_id': 'store-a', 'payment_method': 'CASH',
        'notes': null, 'status': 'POSTED', 'purchased_by': ownerId,
        'purchased_at': now, 'created_at': now,
      });
      await db.insert('direct_purchase_lines', {
        'id': 'dl-legacy', 'purchase_id': 'dp-legacy', 'line_no': 1,
        'product_id': 'prod-carton', 'product_name': 'Flour Carton',
        'unit': 'Carton', 'quantity_milliunits': 1000,
        'unit_cost_minor_units': 4800, 'unit_factor_milliunits': null,
      });
      expect(
        await purchases.lastUnitCostPerSmallestUnitMm('prod-carton'),
        200000,
      );
    });

    test('returns null when the product has no purchase history', () async {
      expect(
        await purchases.lastUnitCostPerSmallestUnitMm('prod-1'),
        isNull,
      );
      expect(
        await purchases.lastUnitCostPerSmallestUnitMm('prod-missing'),
        isNull,
      );
    });
  });
}
