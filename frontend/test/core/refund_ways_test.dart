import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/sale_fixtures.dart';

/// Every refund can go back in cash, by bank or both. Cash leaves the Register
/// on the day it is given; the bank part is only written down.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteShiftRepository shifts;
  const owner = 'owner-1';
  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);
  final yesterday = today.subtract(const Duration(days: 1));

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    shifts = SqfliteShiftRepository(db);
    final stamp = yesterday.toIso8601String();
    await db.insert('users', {
      'id': owner,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': stamp,
    });
    await db.insert('devices', {'id': 'd', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': owner,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': stamp,
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': stamp,
    });
  });
  tearDown(() => db.close());

  /// Ten pieces of 100.00, sold yesterday and paid as given.
  Future<void> sell({
    int cash = 0,
    int bank = 0,
    int loan = 0,
    bool later = false,
  }) => sales.saveSale(
    Sale(
      id: 's',
      receiptNumber: 'R-1',
      cashierId: owner,
      deviceId: 'd',
      shiftId: 'shift-1',
      customerId: 'c-1',
      customerName: 'Almaz',
      collectLater: later,
      paymentMethod: loan == 100000
          ? 'LOAN'
          : bank == 100000
          ? 'BANK'
          : cash == 100000
          ? 'CASH'
          : 'MIXED',
      subtotalMinorUnits: 100000,
      discountMinorUnits: 0,
      totalMinorUnits: 100000,
      amountPaidMinorUnits: loan == 100000 ? 100000 : cash + bank,
      changeMinorUnits: 0,
      createdAt: yesterday.add(const Duration(hours: 10)),
      items: [
        for (final id in ['a', 'b'])
          SaleItem(
            id: id,
            saleId: 's',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Test Product',
            unitPriceSnapshotMinorUnits: 10000,
            quantityText: '5',
            billingQuantityMilliunits: 5000,
            unitFactorMilliunits: 1000,
            lineTotalMinorUnits: 50000,
            takeNowBillingMilliunits: later ? 0 : null,
          ),
      ],
      payments: [
        for (final (method, amount) in [
          ('CASH', cash),
          ('BANK', bank),
          ('LOAN', loan),
        ])
          if (amount > 0)
            SalePayment(
              id: 'p-$method',
              saleId: 's',
              method: method,
              amountMinorUnits: amount,
              bankName: method == 'BANK' ? 'CBE' : null,
              createdAt: yesterday,
            ),
      ],
    ),
  );

  /// Three of the ten pieces come back: 300.00.
  Future<void> giveBack3(RefundWay way) => sales.editSale(
    SaleEdit(
      saleId: 's',
      expectedRevision: 0,
      kind: 'RETURN',
      newLines: const [
        SaleEditLine(
          productId: 'prod-1',
          unitIndex: 0,
          quantityMilliunits: 7000,
          unitPriceMinorUnits: 10000,
        ),
      ],
      newPayments: const SalePaymentSplit(cash: 0, bank: 0, loan: 0),
      refund: way,
    ),
    userId: owner,
  );

  Future<int> owes() =>
      SqfliteSaleRepository.customerOutstandingMinorUnits(db, 'c-1');

  /// Yesterday must stay as it was; returns what today took out.
  Future<({int voids, int others, int bank, int drawer})> register({
    required int soldCash,
    required int soldBank,
    int cashIn = 0,
  }) async {
    final old = await shifts.getRegisterDay(yesterday);
    expect(old.cashSales, soldCash);
    expect(old.bankSales, soldBank);
    expect(old.drawerEnd, soldCash);
    final day = await shifts.getRegisterDay(today);
    expect(day.reconciles, isTrue);
    expect(day.drawerStart, soldCash);
    final shift = (await shifts.getActiveShift())!;
    final summary = await shifts.getShiftSummary(shift);
    expect(summary['expected_cash'], day.drawerEnd);
    expect(summary['cash_refunds'], day.voidRefundsCash + day.cashRefunds);
    expect(summary['bank_refunds'], day.bankRefunds);
    return (
      voids: day.voidRefundsCash,
      others: day.cashRefunds,
      bank: day.bankRefunds,
      drawer: day.drawerEnd - cashIn,
    );
  }

  Future<void> addCashIn([int amount = 100000]) async {
    final shift = (await shifts.getActiveShift())!;
    await db.insert('cash_movements', {
      'id': 'cash-in-item3',
      'shift_id': shift.id,
      'user_id': owner,
      'type': 'DEPOSIT',
      'amount_minor_units': amount,
      'reason': 'Cash in',
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  group('a voided cash sale', () {
    for (final (way, cash) in [
      (RefundWay.cash, 100000),
      (const RefundWay('BANK', bankName: 'Awash'), 0),
      (const RefundWay('BOTH', cashMinor: 40000, bankName: 'Awash'), 40000),
    ]) {
      test('goes back by ${way.method}', () async {
        await sell(cash: 100000);
        expect(await sales.voidRefundAmount('s'), 100000);
        await sales.voidSale('s', owner, 'wrong', refund: way);
        expect(await register(soldCash: 100000, soldBank: 0), (
          voids: cash,
          others: 0,
          bank: 100000 - cash,
          drawer: 100000 - cash,
        ));
        final sale = (await sales.getSales()).single;
        expect(sale.refundCashMinorUnits, cash);
        expect(sale.refundBankMinorUnits, 100000 - cash);
        expect(sale.refundBankName, way.bankName);
      });
    }
  });

  test('a voided sale nobody asked about goes back as it was paid', () async {
    await sell(cash: 30000, bank: 70000);
    await sales.voidSale('s', owner, 'wrong');
    expect(await register(soldCash: 30000, soldBank: 70000), (
      voids: 30000,
      others: 0,
      bank: 70000,
      drawer: 0,
    ));
    expect((await sales.getSales()).single.refundBankName, 'CBE');
  });

  test('returned items of a bank sale can be paid in cash', () async {
    await addCashIn();
    await sell(cash: 10000, bank: 90000);
    await giveBack3(RefundWay.cash);
    expect(await register(soldCash: 10000, soldBank: 90000, cashIn: 100000), (
      voids: 30000,
      others: 0,
      bank: 0,
      drawer: -20000,
    ));
    // The rest of the sale: 700.00 by bank. Voided, that is what goes back.
    expect(await owes(), 0);
    expect(await sales.voidRefundAmount('s'), 70000);
    await sales.voidSale('s', owner, 'wrong');
    expect(await register(soldCash: 10000, soldBank: 90000, cashIn: 100000), (
      voids: 30000,
      others: 0,
      bank: 70000,
      drawer: -20000,
    ));
  });

  test('returned items of a loan sale paid out: the loan stays', () async {
    await addCashIn();
    await sell(loan: 100000);
    await giveBack3(
      const RefundWay('BOTH', cashMinor: 10000, bankName: 'Awash'),
    );
    expect(await owes(), 100000);
    expect(await register(soldCash: 0, soldBank: 0, cashIn: 100000), (
      voids: 10000,
      others: 0,
      bank: 20000,
      drawer: -10000,
    ));
    // Voiding the rest gives nothing more, and the 300.00 stay owed.
    expect(await sales.voidRefundAmount('s'), 0);
    await sales.voidSale('s', owner, 'wrong');
    expect(await owes(), 30000);
  });

  test('returned items of a loan sale come off the loan', () async {
    await sell(loan: 100000);
    await giveBack3(RefundWay.offLoan);
    expect(await owes(), 70000);
    expect((await register(soldCash: 0, soldBank: 0)).drawer, 0);
  });

  test('off the loan is refused when the loan is smaller', () async {
    await sell(cash: 80000, loan: 20000);
    await expectLater(giveBack3(RefundWay.offLoan), throwsException);
    expect((await sales.getSales()).single.totalMinorUnits, 100000);
  });

  test('ቀሪ እቃ goes back part in cash, part by bank', () async {
    await sell(cash: 100000, later: true);
    await SqflitePickupRepository(db).cancelRemainder(
      saleId: 's',
      cancelMilliunits: {'a': 3000, 'b': 2000},
      refundMethod: 'BOTH',
      refundCashMinor: 40000,
      bankName: 'Awash',
      userId: owner,
    );
    expect(await register(soldCash: 100000, soldBank: 0), (
      voids: 0,
      others: 40000,
      bank: 10000,
      drawer: 60000,
    ));
    final rows = await db.rawQuery(
      'SELECT refund_method, bank_name, SUM(quantity_milliunits) AS q, '
      'SUM(refund_minor_units) AS m FROM sale_pickups GROUP BY refund_method '
      'ORDER BY refund_method',
    );
    expect(rows, [
      {'refund_method': 'BANK', 'bank_name': 'Awash', 'q': 0, 'm': 10000},
      {'refund_method': 'CASH', 'bank_name': null, 'q': 5000, 'm': 40000},
    ]);
    // The void gives back only what is left, and the drawer keeps the rest.
    await sales.voidSale('s', owner, 'wrong', refund: RefundWay.cash);
    expect((await register(soldCash: 100000, soldBank: 0)).drawer, 10000);
  });

  test('a faktur: cash leaves the Register, the bank part does not', () async {
    await addCashIn();
    final bulk = SqfliteBulkOrderRepository(db);
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'c-1',
      'added_by': owner,
      'created_at': yesterday.toIso8601String(),
      'updated_at': yesterday.toIso8601String(),
    });
    await bulk.save(
      order: BulkOrder(
        id: 'f',
        orderNo: 0,
        customerId: 'c-1',
        customerName: 'Almaz',
        storeId: 'store-1',
        status: 'OPEN',
        createdBy: owner,
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'f-1',
            orderId: 'f',
            lineNo: 1,
            productId: 'prod-1',
            productNameSnapshot: 'Test Product',
            unitLabel: 'piece',
            unitFactorMilliunits: 1000,
            quantityMilliunits: 5000,
            unitPriceMinorUnits: 10000,
            listPriceMinorUnits: 10000,
            workersPriceMinorUnits: 0,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: owner,
    );
    await bulk.payFaktur(
      orderId: 'f',
      cashMinor: 50000,
      bankMinor: 0,
      full: true,
      userId: owner,
    );
    expect((await shifts.getRegisterDay(today)).drawerEnd, 100000);
    await bulk.cancelLines(
      orderId: 'f',
      refundMethod: 'BOTH',
      refundCashMinor: 20000,
      bankName: 'Awash',
      userId: owner,
    );
    expect(await register(soldCash: 0, soldBank: 0, cashIn: 100000), (
      voids: 0,
      others: 20000,
      bank: 30000,
      drawer: -20000,
    ));
  });
}
