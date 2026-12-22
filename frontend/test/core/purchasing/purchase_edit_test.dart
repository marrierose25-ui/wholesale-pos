import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Round 4 G1: editing a purchase that was entered wrong. Real SQLite: the
/// edit replaces the lines, moves stock exactly by the delta, recomputes the
/// average cost explicitly, writes the revision and the outbox entries and
/// adjusts the workers' pay ledger. An edit that would make stock negative
/// is refused, a stale edit count is refused, and a pulled revision replays
/// as a no-op.
void main() {
  late Database db;
  late SqfliteDirectPurchaseRepository purchases;
  late SqfliteSaleRepository sales;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    purchases = SqfliteDirectPurchaseRepository(db);
    sales = SqfliteSaleRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('devices', {'id': 'dev1', 'name': 'Till', 'platform': 'w'});
    await db.insert('shifts', {
      'id': 'sh1',
      'cashier_id': 'owner',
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
  });

  tearDown(() async => db.close());

  /// Sell 4 Karton (take-now, stock leaves the shelf).
  Future<void> sellFour() => sales.saveSale(Sale(
        id: 'sale-1',
        receiptNumber: 'R-1',
        cashierId: 'owner',
        deviceId: 'dev1',
        shiftId: 'sh1',
        subtotalMinorUnits: 40000,
        discountMinorUnits: 0,
        totalMinorUnits: 40000,
        amountPaidMinorUnits: 40000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'si-1',
            saleId: 'sale-1',
            productId: 'p1',
            stockStoreId: 'st1',
            productNameSnapshot: 'Sugar',
            unitPriceSnapshotMinorUnits: 10000,
            quantityText: '4 Karton',
            billingQuantityMilliunits: 4000,
            lineTotalMinorUnits: 40000,
            takeNowBillingMilliunits: 4000,
          ),
        ],
        payments: [
          SalePayment(
            id: 'pay-1',
            saleId: 'sale-1',
            method: 'CASH',
            amountMinorUnits: 40000,
            createdAt: DateTime.now(),
          ),
        ],
      ));

  /// Edit the purchase to [qty] Karton at [cost] minor units.
  Future<DirectPurchase> editTo(int qty, int cost, {int expected = 0}) =>
      purchases.editPurchase(
        purchaseId: 'dp-1',
        expectedEditCount: expected,
        userId: 'owner',
        lines: [
          DirectPurchaseLineInput(
            productId: 'p1',
            quantityMilliunits: qty * 1000,
            unitCostMinorUnits: cost,
            unitFactorMilliunits: 1000,
          ),
        ],
      );

  Future<void> createEditablePurchase(String id) => purchases.createPurchase(
        storeId: 'st1',
        paymentMethod: 'CASH',
        purchaseId: id,
        userId: 'owner',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'p1',
            quantityMilliunits: 10000,
            unitCostMinorUnits: 10000,
            unitFactorMilliunits: 1000,
          ),
        ],
      );

  test('buy 10, sell 4, edit to 8 @ 120: stock 4, avg 140, revision, '
      'outbox, workers pay 500 purchase then -100 edit', () async {
    await createEditablePurchase('dp-1');
    await sellFour();

    final edited = await editTo(8, 12000);

    // Stock: 10 bought - 4 sold - 10 removed + 8 added = 4.
    final stock = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['st1', 'p1'],
    );
    expect(stock.single['on_hand_milliunits'], 4000);

    // Explicit average: (A*H - oldC*oldQ + newC*newQ) / H2 with
    // A=10000000mm (100.00 Br/piece), H=6000mi, old 10x10000000mm,
    // new 8x12000000mm (120.00 Br/piece), H2=4000mi = 14000000mm
    // = 140.00 Br per Karton.
    final product = await db.query(
      'products',
      where: 'id = ?',
      whereArgs: ['p1'],
    );
    expect(product.single['avg_cost_mm'], 14000000);

    // The lines are replaced with NEW ids and the edit bookkeeping lands.
    final lines = await db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: ['dp-1'],
    );
    expect(lines.single['quantity_milliunits'], 8000);
    expect(lines.single['unit_cost_minor_units'], 12000);
    expect(lines.single['workers_price_minor_units'], 5000);
    expect(edited.editCount, 1);
    expect(edited.editedAt, isNotNull);

    // One revision with the old -> new JSON.
    final revisions = await db.query('purchase_revisions');
    expect(revisions.single['revision_no'], 1);
    expect(revisions.single['old_lines_json'], contains('10000'));
    expect(revisions.single['new_lines_json'], contains('8000'));
    final listed = await purchases.getPurchaseRevisions('dp-1');
    expect(listed.single.revisionNo, 1);

    // The edit's stock movements: one ADJUSTMENT_OUT per touched pair,
    // stamped with the average before the edit.
    final operations = await db.query(
      'stock_operations',
      where: "source_kind = 'PURCHASE_EDIT'",
    );
    expect(operations.single['source_id'], revisions.single['id']);
    final movements = await db.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [operations.single['id']],
    );
    expect(movements.single['kind'], 'ADJUSTMENT_OUT');
    expect(movements.single['quantity_milliunits'], 2000);
    expect(movements.single['unit_cost_mm'], 10000000);

    // Outbox: the purchase_edit revision (and the workers' pay entries).
    final outbox = await db.query(
      'sync_outbox',
      where: "entity_type = 'purchase_edit'",
    );
    expect(outbox, hasLength(1));

    // Workers' pay (Round 4: H1). The purchase itself earned 500.00
    // (10 x 50.00 snapshot), so the edit adjusts -(100.00) instead of the
    // pre-H1 +400.00: new 8 x 50 - old 10 x 50.
    final pay = await db.query('workers_pay_entries');
    expect(pay, hasLength(2));
    final purchaseEntry = pay.singleWhere((e) => e['kind'] == 'PURCHASE');
    expect(purchaseEntry['id'], 'wp:purchase:dp-1');
    expect(purchaseEntry['amount_minor_units'], 50000);
    final editEntry = pay.singleWhere((e) => e['kind'] == 'PURCHASE_EDIT');
    expect(editEntry['amount_minor_units'], -10000);
    expect(editEntry['id'], 'wp:pedit:${revisions.single['id']}');
    final payOutbox = await db.query(
      'sync_outbox',
      where: "entity_type = 'workers_pay_entry'",
    );
    expect(payOutbox, hasLength(2));

    // The edit shows in the audit log (H-f).
    final audit = await db.query(
      'audit_logs',
      where: "action = 'PURCHASE_EDITED'",
    );
    expect(audit.single['details'], contains('960.00'));
  });

  test('edit to 3 is refused: only 4 left, stock cannot go negative', () async {
    await createEditablePurchase('dp-1');
    await sellFour();
    await editTo(8, 12000, expected: 0);

    await expectLater(
      editTo(3, 12000, expected: 1),
      throwsA(
        predicate(
          (e) => e.toString().contains(
            'This change would make Sugar negative in Main.',
          ),
        ),
      ),
    );
    // Nothing changed: the refused edit leaves the state of the last edit.
    final stock = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['st1', 'p1'],
    );
    expect(stock.single['on_hand_milliunits'], 4000);
    final revisions = await db.query('purchase_revisions');
    expect(revisions, hasLength(1));
  });

  test('stale expectedEditCount is refused', () async {
    await createEditablePurchase('dp-1');
    await editTo(8, 12000, expected: 0);

    await expectLater(
      editTo(9, 12000, expected: 0),
      throwsA(
        predicate(
          (e) => e.toString().contains('changed on another device'),
        ),
      ),
    );
  });

  test('a pulled revision replays as a no-op', () async {
    await createEditablePurchase('dp-1');
    await editTo(8, 12000, expected: 0);
    final revisions = await db.query('purchase_revisions');
    final rev = revisions.single;
    final linesBefore = await db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: ['dp-1'],
    );

    // The production applier receives the same revision page twice; the
    // INSERT OR IGNORE by id makes the second pass a no-op.
    final page = SyncPullResult(changes: {
      'purchase_revisions': [
        {
          'id': rev['id'],
          'purchase_id': rev['purchase_id'],
          'revision_no': rev['revision_no'],
          'old_lines_json': rev['old_lines_json'],
          'new_lines_json': rev['new_lines_json'],
          'old_store_id': rev['old_store_id'],
          'new_store_id': rev['new_store_id'],
          'edited_by': rev['edited_by'],
          'created_at': rev['created_at'],
        },
      ],
    });
    final applier = SyncPullApplier(db);
    await applier.apply(page);
    await applier.apply(page);

    final after = await db.query('purchase_revisions');
    expect(after, hasLength(1));
    final linesAfter = await db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: ['dp-1'],
    );
    expect(linesAfter.map((l) => l['id']), linesBefore.map((l) => l['id']));
  });
}
