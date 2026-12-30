
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/sale_fixtures.dart';

/// Fix 2: the device never takes the open Register below zero, with the
/// server's exact message. A Register already below zero can be put right,
/// and a synced cash out is accepted.
void main() {
  late Database db;
  late SqfliteShiftRepository shifts;
  late SqfliteSaleRepository sales;
  late SqflitePickupRepository pickups;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteWorkersPayRepository workers;
  final now = DateTime.now();
  final iso = now.toIso8601String();
  const message =
      'Not enough cash in the Register. It holds 100 Br. Do Cash in first, or use the bank.';

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    shifts = SqfliteShiftRepository(db);
    sales = SqfliteSaleRepository(db);
    pickups = SqflitePickupRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    workers = SqfliteWorkersPayRepository(db);
    await db.insert('users', {
      'id': 'owner', 'username': 'owner', 'password_hash': 'x', 'salt': 'x',
      'role': 'OWNER', 'permissions': '[]', 'is_active': 1, 'created_at': iso,
    });
    await db.insert('devices', {'id': 'd-1', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 'sh-1', 'cashier_id': 'owner',
      'opening_cash_minor_units': 10000, 'status': 'OPEN', 'opened_at': iso,
    });
    await db.insert('pos_customers', {
      'id': 'c-1', 'name': 'Abebe', 'created_at': iso, 'updated_at': iso,
    });
    await db.insert('bulk_customers', {
      'id': 'bc-1', 'customer_id': 'c-1', 'added_by': 'owner',
      'created_at': iso, 'updated_at': iso,
    });
    await seedSellableStock(db, storeId: 'st-1', productId: 'p-1', onHandMilliunits: 10000);
    await db.update('products', {'avg_cost_mm': 4000}, where: "id = 'p-1'");
  });

  tearDown(() async => db.close());

  Future<int> drawer() async =>
      (await shifts.getRegisterSnapshot(DateRange.today()))['balance']!;

  Future<void> addCashIn(int amount) => shifts.addCashMovement(
        'sh-1', 'DEPOSIT', amount, 'Cash in', userId: 'owner');

  Future<void> bankSale({String id = 's-1', int cash = 0, int bank = 0,
      bool collectLater = false, int qty = 1000}) async {
    final total = 10000 * qty ~/ 1000;
    await sales.saveSale(Sale(
      id: id, receiptNumber: 'R-$id', cashierId: 'owner', deviceId: 'd-1',
      shiftId: 'sh-1', customerId: 'c-1', customerName: 'Abebe',
      collectLater: collectLater, subtotalMinorUnits: total,
      discountMinorUnits: 0, totalMinorUnits: total,
      paymentMethod: bank > 0 && cash == 0 ? 'BANK' : (cash > 0 && bank == 0 ? 'CASH' : 'MIXED'),
      amountPaidMinorUnits: cash + bank, changeMinorUnits: 0,
      createdAt: now,
      items: [SaleItem(
        id: 'i-$id', saleId: id, productId: 'p-1', stockStoreId: 'st-1',
        productNameSnapshot: 'Sugar', unitPriceSnapshotMinorUnits: 10000,
        quantityText: '1', billingQuantityMilliunits: qty,
        lineTotalMinorUnits: total, unitCostMm: 4000,
        takeNowBillingMilliunits: collectLater ? 0 : qty,
      )],
      payments: [
        if (cash > 0) SalePayment(id: 'pay-c-$id', saleId: id, method: 'CASH',
            amountMinorUnits: cash, createdAt: now),
        if (bank > 0) SalePayment(id: 'pay-b-$id', saleId: id, method: 'BANK',
            amountMinorUnits: bank, createdAt: now),
      ],
    ));
  }

  test('a cash withdrawal over the drawer is refused with the exact message', () async {
    await expectLater(
      shifts.addCashMovement('sh-1', 'WITHDRAWAL', 15000, 'Too much', userId: 'owner'),
      throwsA(predicate((e) => '$e'.contains(message))),
    );
    expect(await drawer(), 10000);
    expect(await db.query('cash_movements'), isEmpty);
    expect(await db.query('sync_outbox', where: "entity_type = 'cash_movement'"), isEmpty);
    await addCashIn(5000);
    await shifts.addCashMovement('sh-1', 'WITHDRAWAL', 15000, 'OK now', userId: 'owner');
    expect(await drawer(), 0);
  });

  test('a collect-later cash refund over the drawer is refused and stock stays', () async {
    await bankSale(id: 'cl', bank: 20000, qty: 2000, collectLater: true);
    await addCashIn(5000); // 150 Br in the drawer, still short of 200 Br.
    await expectLater(
      pickups.cancelRemainder(
        saleId: 'cl', cancelMilliunits: {'i-cl': 2000},
        refundMethod: 'CASH', userId: 'owner',
      ),
      throwsA(predicate((e) => '$e'.contains('It holds 150 Br.'))),
    );
    expect(await drawer(), 15000);
    expect((await db.query('sale_pickups')), isEmpty);
    expect((await db.query('store_inventory')).single['on_hand_milliunits'], 8000);
    // By bank it goes through.
    await pickups.cancelRemainder(
      saleId: 'cl', cancelMilliunits: {'i-cl': 2000},
      refundMethod: 'BANK', userId: 'owner',
    );
    expect(await drawer(), 15000);
  });

  test('a faktur cash refund over the drawer is refused, bank goes through', () async {
    await bulk.save(order: BulkOrder(
      id: 'bo-1', customerId: 'c-1', storeId: 'st-1', createdBy: 'owner',
      createdAt: now, updatedAt: now,
      lines: [BulkOrderLine(
        id: 'bl-1', orderId: 'bo-1', lineNo: 1, productId: 'p-1',
        productNameSnapshot: 'Sugar', unitFactorMilliunits: 1000,
        quantityMilliunits: 2000, listPriceMinorUnits: 20000,
        unitPriceMinorUnits: 20000, workersPriceMinorUnits: 0,
        createdAt: now, updatedAt: now,
      )],
    ), userId: 'owner');
    final bo = await bulk.get('bo-1');
    await bulk.payFaktur(orderId: 'bo-1', cashMinor: bo.balance, bankMinor: 0,
        full: false, userId: 'owner');
    await addCashIn(5000);
    await expectLater(
      bulk.cancelLines(orderId: 'bo-1', refundMethod: 'CASH', userId: 'owner'),
      throwsA(predicate((e) => '$e'.contains('It holds 150 Br.'))),
    );
    expect((await db.query('bulk_order_cancels')), isEmpty);
    expect((await db.query('bulk_order_payments', where: "kind = 'REFUND'")), isEmpty);
    await bulk.cancelLines(orderId: 'bo-1', refundMethod: 'BANK', userId: 'owner');
    expect(await drawer(), 15000);
  });

  test('a void cash refund over the drawer is refused', () async {
    await bankSale(id: 'cs', cash: 10000);
    await db.insert('cash_movements', {
      'id': 'sync-out', 'shift_id': 'sh-1', 'user_id': 'owner',
      'type': 'WITHDRAWAL', 'amount_minor_units': 20000,
      'reason': 'Offline', 'created_at': iso,
    });
    await expectLater(
      sales.voidSale('cs', 'owner', 'wrong'),
      throwsA(predicate((e) => '$e'.contains('It holds 0 Br.'))),
    );
    expect((await db.query('sales')).single['status'], 'COMPLETED');
    expect(await drawer(), 0);
  });

  test('an edit, a swap, a void request and a Cash in void are refused too', () async {
    await bankSale(id: 'cs', cash: 10000);
    await bankSale(id: 'cl', bank: 10000, collectLater: true);
    await bankSale(id: 'cv', cash: 10000);
    await addCashIn(5000);
    await sales.requestVoid('cv', 'owner', 'wrong');
    // A cash out made without internet empties the drawer.
    await db.insert('cash_movements', {
      'id': 'sync-out', 'shift_id': 'sh-1', 'user_id': 'owner',
      'type': 'WITHDRAWAL', 'amount_minor_units': await drawer(),
      'reason': 'Offline', 'created_at': iso,
    });
    Future<List<Object>> state() async => [
      await drawer(),
      (await db.query('store_inventory')).single['on_hand_milliunits']!,
      await db.query('sales', columns: ['id', 'status', 'total_minor_units']),
      (await db.query('sale_pickups')).length,
    ];
    final before = await state();
    final request = (await db.query('void_requests')).single['id'] as String;
    final cashIn = (await db.query('cash_movements', where: "type = 'DEPOSIT'"))
        .single['id'] as String;
    final smaller = Sale(
      id: 'new', receiptNumber: 'R-new', cashierId: 'owner', deviceId: 'd-1',
      shiftId: 'sh-1', customerId: 'c-1', customerName: 'Abebe',
      collectLater: true, subtotalMinorUnits: 5000, discountMinorUnits: 0,
      totalMinorUnits: 5000, paymentMethod: 'CASH', amountPaidMinorUnits: 5000,
      changeMinorUnits: 0, createdAt: now,
      items: [SaleItem(
        id: 'i-new', saleId: 'new', productId: 'p-1', stockStoreId: 'st-1',
        productNameSnapshot: 'Sugar', unitPriceSnapshotMinorUnits: 10000,
        quantityText: '0.5', billingQuantityMilliunits: 500,
        lineTotalMinorUnits: 5000, takeNowBillingMilliunits: 0,
      )],
    );
    for (final action in <Future<void> Function()>[
      () => sales.editSale(const SaleEdit(
        saleId: 'cs', expectedRevision: 0, kind: 'ITEMS',
        newLines: [SaleEditLine(productId: 'p-1', unitIndex: 0,
            quantityMilliunits: 500, unitPriceMinorUnits: 10000)],
        newPayments: SalePaymentSplit(cash: 5000, bank: 0, loan: 0),
      ), userId: 'owner'),
      () => pickups.swap(saleId: 'cl', cancelMilliunits: {'i-cl': 1000},
          newSale: smaller, userId: 'owner'),
      () => sales.approveVoidRequest(request, 'owner'),
      () => shifts.requestCashMovementVoid(cashIn, 'wrong', userId: 'owner'),
    ]) {
      await expectLater(action(),
          throwsA(predicate((e) => '$e'.contains('It holds 0 Br.'))));
      expect(await state(), before);
    }
  });

  test('saving a faktur that gives a refund needs the cash', () async {
    BulkOrder order(int qty) => BulkOrder(
      id: 'bo-1', customerId: 'c-1', storeId: 'st-1', createdBy: 'owner',
      createdAt: now, updatedAt: now,
      lines: [BulkOrderLine(
        id: 'bl-1', orderId: 'bo-1', lineNo: 1, productId: 'p-1',
        productNameSnapshot: 'Sugar', unitFactorMilliunits: 1000,
        quantityMilliunits: qty, listPriceMinorUnits: 20000,
        unitPriceMinorUnits: 20000, workersPriceMinorUnits: 0,
        createdAt: now, updatedAt: now,
      )],
    );
    await bulk.save(order: order(2000), userId: 'owner');
    await bulk.payFaktur(orderId: 'bo-1', cashMinor: (await bulk.get('bo-1')).balance,
        bankMinor: 0, full: false, userId: 'owner');
    await db.insert('cash_movements', {
      'id': 'sync-out', 'shift_id': 'sh-1', 'user_id': 'owner',
      'type': 'WITHDRAWAL', 'amount_minor_units': await drawer(),
      'reason': 'Offline', 'created_at': iso,
    });
    await expectLater(
      bulk.save(order: order(500), userId: 'owner', refundMethod: 'CASH'),
      throwsA(predicate((e) => '$e'.contains('It holds 0 Br.'))),
    );
    expect((await db.query('bulk_order_lines')).single['quantity_milliunits'], 2000);
    expect((await db.query('bulk_order_payments', where: "kind = 'REFUND'")), isEmpty);
  });

  test("workers' pay over the drawer is refused with the same message", () async {
    await db.insert('workers_pay_entries', {
      'id': 'wp:p-1', 'kind': 'PURCHASE', 'source_id': 'dp-1',
      'amount_minor_units': 20000, 'created_by': 'owner', 'created_at': iso,
    });
    await expectLater(
      workers.payWorkers(amountMinor: 15000, userId: 'owner'),
      throwsA(predicate((e) => '$e'.contains(message))),
    );
    expect(await db.query('cash_movements'), isEmpty);
    expect(await drawer(), 10000);
  });

  test('workers cannot be paid without an open shift and cash', () async {
    await db.update('shifts', {'status': 'CLOSED'}, where: "id = 'sh-1'");
    await db.insert('workers_pay_entries', {
      'id': 'wp:p-1', 'kind': 'PURCHASE', 'source_id': 'dp-1',
      'amount_minor_units': 20000, 'created_by': 'owner', 'created_at': iso,
    });
    await expectLater(workers.payWorkers(amountMinor: 15000, userId: 'owner'),
        throwsA(predicate((e) => '$e'.contains('It holds 0 Br.'))));
    expect(await db.query('cash_movements'), isEmpty);
    expect(await db.query('shifts', where: "status = 'OPEN'"), isEmpty);
    expect(await db.query('workers_pay_entries', where: "kind = 'PAYMENT'"), isEmpty);
  });

  test('a synced cash out below zero is accepted, and Cash in can put it right', () async {
    await db.insert('cash_movements', {
      'id': 'sync-out', 'shift_id': 'sh-1', 'user_id': 'owner',
      'type': 'WITHDRAWAL', 'amount_minor_units': 15000,
      'reason': 'Offline', 'created_at': iso,
    });
    expect(await drawer(), -5000);
    await addCashIn(2000);
    expect(await drawer(), -3000);
  });
}
