import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/register.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// The workers' pay ledger. Real SQLite end to end: a purchase
/// earns, a bulk-order load earns, a purchase edit adjusts, an owner payout
/// pays from the drawer (and shows in the register day, excluded from the
/// debits) and voiding the payout gives the money back.
void main() {
  test('detects duplicate payouts only while both count', () {
    final start = DateTime(2026, 12, 30);
    WorkersPayEntry entry(String id, String kind, int amount, int minute, [String? source]) =>
        WorkersPayEntry(id: id, kind: kind, amountMinorUnits: amount, sourceId: source,
            createdBy: 'owner', createdAt: start.add(Duration(minutes: minute)));
    final earned = entry('earn', 'PURCHASE', 10000, 0);
    final first = entry('pay-a', 'PAYOUT', -10000, 1, 'a');
    final second = entry('pay-b', 'PAYOUT', -10000, 2, 'b');
    final pair = possibleWorkersDoublePayment([second, earned, first]);
    expect((pair?.first.id, pair?.second.id), ('pay-a', 'pay-b'));
    expect(possibleWorkersDoublePayment([earned, first, second,
      entry('void', 'PAYOUT_VOID', 10000, 3, 'a')]), isNull);
    expect(possibleWorkersDoublePayment([earned, first,
      entry('edit', 'PURCHASE_EDIT', -10000, 2)]), isNull);
  });
  late Database db;
  late SqfliteDirectPurchaseRepository purchases;
  late SqfliteBulkOrderRepository bulkOrders;
  late SqfliteWorkersPayRepository workersPay;
  late SqfliteShiftRepository shifts;

  const ownerId = 'owner';

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    purchases = SqfliteDirectPurchaseRepository(db);
    bulkOrders = SqfliteBulkOrderRepository(db);
    workersPay = SqfliteWorkersPayRepository(db);
    shifts = SqfliteShiftRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('devices', {'id': 'dev1', 'name': 'Till', 'platform': 'w'});
    await db.insert('shifts', {
      'id': 'sh1',
      'cashier_id': ownerId,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'st1',
      'name': 'Main',
      'code': 'MAIN',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'p1',
      'name': 'Sugar',
      'code': 'SUG',
      'unit': 'Karton',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 5000,
      'workers_price_minor_units': 5000,
      'avg_cost_mm': null,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si1',
      'store_id': 'st1',
      'product_id': 'p1',
      'on_hand_milliunits': 0,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe Kebede',
      'phone': '+251 911 111 111',
      'created_at': now,
    });
    // Cash in the drawer so a 400.00 payout is affordable.
    await db.insert('cash_movements', {
      'id': 'dep-1',
      'shift_id': 'sh1',
      'user_id': ownerId,
      'type': 'DEPOSIT',
      'amount_minor_units': 100000,
      'reason': 'Change float',
      'created_at': now,
    });
  });

  tearDown(() async => db.close());

  /// Purchase 10 Karton: the product's workers' price 50.00 per Karton
  /// snapshots onto the line and the ledger earns 500.00.
  Future<void> buyTen() => purchases.createPurchase(
        storeId: 'st1',
        paymentMethod: 'CASH',
        purchaseId: 'dp-1',
        userId: ownerId,
        lines: const [
          DirectPurchaseLineInput(
            productId: 'p1',
            quantityMilliunits: 10000,
            unitCostMinorUnits: 10000,
            unitFactorMilliunits: 1000,
          ),
        ],
      );

  /// A released bulk order line, 60.00 workers' price per Karton.
  Future<void> seedBulkOrder() async {
    final now = DateTime.now().toIso8601String();
    await db.insert('bulk_orders', {
      'id': 'bo-1',
      'order_no': 1,
      'customer_id': 'cust-1',
      'store_id': 'st1',
      'status': 'OPEN',
      'created_by': ownerId,
      'created_at': now,
      'updated_at': now,
      'checked_at': now,
      'checked_by': ownerId,
      'paid_step_at': now,
      'paid_step_by': ownerId,
    });
    await db.insert('bulk_order_lines', {
      'id': 'bol-1',
      'order_id': 'bo-1',
      'line_no': 1,
      'product_id': 'p1',
      'product_name_snapshot': 'Sugar',
      'unit_label': 'Karton',
      'unit_factor_milliunits': 1000,
      'quantity_milliunits': 10000,
      'list_price_minor_units': 10000,
      'unit_price_minor_units': 10000,
      'workers_price_minor_units': 6000,
      'cancelled_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await bulkOrders.release('bo-1', userId: ownerId);
  }

  test('purchase 500, bulk load 240, edit to 8, pay 400, void: the ledger '
      'and the register day agree', () async {
    // 1. Purchase 10 carton @ 50/carton -> balance 500.00.
    await buyTen();
    expect(await workersPay.balance(), 50000);
    var ledger = await db.query('workers_pay_entries');
    expect(ledger.single['id'], 'wp:purchase:dp-1');
    expect(ledger.single['kind'], 'PURCHASE');
    expect(ledger.single['amount_minor_units'], 50000);
    // The line snapshot is stored for the edit's old-sum side.
    final lines = await db.query('direct_purchase_lines');
    expect(lines.single['workers_price_minor_units'], 5000);
    // The earned entry travels in the outbox.
    final outbox = await db.query(
      'sync_outbox',
      where: "entity_type = 'workers_pay_entry'",
    );
    expect(outbox, hasLength(1));

    // 2. Bulk take of 4 carton @ 60/carton -> balance 740.00.
    await seedBulkOrder();
    await bulkOrders.take(
      lineId: 'bol-1',
      quantityMilliunits: 4000,
      userId: ownerId,
    );
    expect(await workersPay.balance(), 74000);
    ledger = await db.query(
      'workers_pay_entries',
      where: "kind = 'BULK_LOAD'",
    );
    expect(ledger.single['amount_minor_units'], 24000);
    expect(ledger.single['source_id'], isNotNull);
    final takeId = ledger.single['source_id'];
    expect(ledger.single['id'], 'wp:load:$takeId');

    // 3. Edit the purchase to 8 -> (8-10) x 50 = -100.00, balance 640.00.
    final edited = await purchases.editPurchase(
      purchaseId: 'dp-1',
      expectedEditCount: 0,
      userId: ownerId,
      lines: [
        DirectPurchaseLineInput(
          productId: 'p1',
          quantityMilliunits: 8000,
          unitCostMinorUnits: 10000,
          unitFactorMilliunits: 1000,
        ),
      ],
    );
    expect(edited.editCount, 1);
    expect(await workersPay.balance(), 64000);
    final edits = await db.query(
      'workers_pay_entries',
      where: "kind = 'PURCHASE_EDIT'",
    );
    expect(edits.single['amount_minor_units'], -10000);

    // 4. Pay 400.00 from the register -> balance 240.00, the drawer loses
    // exactly 400.00, the register day shows workers_paid 400.00 with the
    // debits untouched, and the payout shows in the audit log.
    final drawerBefore = await shifts.drawerBalanceAt(
      DateTime.now(),
      'sh1',
    );
    expect(drawerBefore, 100000);
    final movementId = await workersPay.payWorkers(
      amountMinor: 40000,
      userId: ownerId,
    );
    expect(await workersPay.balance(), 24000);
    final drawerAfter = await shifts.drawerBalanceAt(DateTime.now(), 'sh1');
    expect(drawerAfter, drawerBefore - 40000);

    final payoutRows = await db.query(
      'workers_pay_entries',
      where: "kind = 'PAYOUT'",
    );
    expect(payoutRows.single['id'], 'wp:pay:$movementId');
    expect(payoutRows.single['amount_minor_units'], -40000);

    final day = await shifts.getRegisterDay(DateTime.now(), userId: ownerId);
    expect(day.workersPaid, 40000);
    expect(day.debitsOut, 0);

    final audit = await db.query(
      'audit_logs',
      where: "action = 'WORKERS_PAID'",
    );
    expect(audit.single['details'], contains('400'));

    // Paying more than the workers earned is refused (240.00 left).
    await expectLater(
      workersPay.payWorkers(amountMinor: 24001, userId: ownerId),
      throwsA(
        predicate(
          (e) => e.toString().contains('more than the workers have earned'),
        ),
      ),
    );
    // And so is paying more cash than the drawer holds: 240 left in the
    // ledger but only 600.00 in the drawer -> 600.01 refuses on the drawer.
    await db.insert('workers_pay_entries', {
      'id': 'wp:gift-1',
      'kind': 'PURCHASE',
      'source_id': 'gift',
      'amount_minor_units': 900000,
      'created_by': ownerId,
      'created_at': DateTime.now().toIso8601String(),
    });
    await expectLater(
      workersPay.payWorkers(amountMinor: 60001, userId: ownerId),
      throwsA(
        predicate((e) => e.toString().contains('Not enough cash in the Register. It holds 600 Br. Do Cash in first, or use the bank.')),
      ),
    );
    await db.delete(
      'workers_pay_entries',
      where: "id = 'wp:gift-1'",
    );
    // A non-owner cannot pay, even with a positive balance.
    final now2 = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'permissions': '["register"]',
      'is_demo': 0,
      'is_active': 1,
      'created_at': now2,
    });
    await expectLater(
      workersPay.payWorkers(amountMinor: 100, userId: 'cashier'),
      throwsA(
        predicate((e) => e.toString().contains('You may not do this: Pay the workers.')),
      ),
    );

    // 5. Void the payout -> the money returns, balance 640.00 again, and
    // the register day's workers_paid drops to 0.
    await shifts.requestCashMovementVoid(
      movementId,
      'Wrong amount',
      userId: ownerId,
    );
    expect(await workersPay.balance(), 64000);
    final voidRows = await db.query(
      'workers_pay_entries',
      where: "kind = 'PAYOUT_VOID'",
    );
    expect(voidRows.single['id'], 'wp:payvoid:$movementId');
    expect(voidRows.single['amount_minor_units'], 40000);
    final voidAudit = await db.query(
      'audit_logs',
      where: "action = 'WORKERS_PAY_VOIDED'",
    );
    expect(voidAudit, hasLength(1));
    final dayAfterVoid = await shifts.getRegisterDay(
      DateTime.now(),
      userId: ownerId,
    );
    expect(dayAfterVoid.workersPaid, 0);
  });

  test('a fresh shop with no ledger reports balance 0 and no entries',
      () async {
    expect(await workersPay.balance(), 0);
    expect(await workersPay.entries(), isEmpty);
  });

  test('entries() hydrates actor names, newest first, and honours a window',
      () async {
    await buyTen();
    await seedBulkOrder();
    await bulkOrders.take(
      lineId: 'bol-1',
      quantityMilliunits: 4000,
      userId: ownerId,
    );

    final all = await workersPay.entries();
    expect(all.map((e) => e.kind), ['BULK_LOAD', 'PURCHASE']);
    expect(all.every((e) => e.actorName == 'owner'), isTrue);

    // Purchases are stored in UTC and loads in local time. Order and window
    // follow the real moment, whatever zone the PC is in.
    final now = DateTime.now();
    Future<void> setTime(String kind, String iso) => db.update(
      'workers_pay_entries',
      {'created_at': iso},
      where: 'kind = ?',
      whereArgs: [kind],
    );
    final loadTime = now.subtract(const Duration(minutes: 60));
    await setTime('BULK_LOAD', loadTime.toIso8601String());
    for (final (minutes, order) in [
      (30, ['PURCHASE', 'BULK_LOAD']),
      (90, ['BULK_LOAD', 'PURCHASE']),
    ]) {
      final purchaseTime = now.subtract(Duration(minutes: minutes));
      await setTime('PURCHASE', purchaseTime.toUtc().toIso8601String());
      final ordered = await workersPay.entries();
      expect(ordered.map((e) => e.kind), order);
      final windowed = await workersPay.entries(
        from: purchaseTime,
        to: purchaseTime.add(const Duration(minutes: 1)),
      );
      expect(windowed.map((e) => e.kind), ['PURCHASE']);
    }
  });
}
