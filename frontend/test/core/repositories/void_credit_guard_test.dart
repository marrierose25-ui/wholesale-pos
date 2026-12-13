import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

/// Owner decision 2026-12-13 (replaces CR-08 / assumption A2): a void that
/// would leave the customer with a negative balance needs the owner to
/// confirm a refund. Unconfirmed, nothing changes; confirmed, the excess is
/// paid out of the open shift as a negative collection and the balance returns
/// to zero. The same sale voids normally when nothing was repaid, and when
/// another live loan keeps the balance non-negative.
void main() {
  late Database db;
  late SaleRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteSaleRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'user-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': now,
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
  });

  tearDown(() async {
    await db.close();
  });

  Sale loanSale({
    required String id,
    required int amount,
    String? customerId = 'cust-1',
  }) => Sale(
    id: id,
    receiptNumber: 'REC-$id',
    cashierId: 'user-1',
    deviceId: 'device-1',
    shiftId: 'shift-1',
    customerId: customerId,
    paymentMethod: 'LOAN',
    subtotalMinorUnits: amount,
    discountMinorUnits: 0,
    totalMinorUnits: amount,
    amountPaidMinorUnits: amount,
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      sellableSaleItem(
        id: 'item-$id',
        saleId: id,
        unitPriceMinorUnits: amount,
      ),
    ],
    payments: [
      SalePayment(
        id: 'pay-$id',
        saleId: id,
        method: 'LOAN',
        amountMinorUnits: amount,
        createdAt: DateTime.now(),
      ),
    ],
  );

  Future<void> repay(int amount) async {
    await db.insert('credit_repayments', {
      'id': 'repay-$amount',
      'customer_id': 'cust-1',
      'cash_minor_units': amount,
      'bank_minor_units': 0,
      'shift_id': 'shift-1',
      'created_by': 'user-1',
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  Future<int> outstanding() async {
    final debt = await db.rawQuery(
      "SELECT COALESCE(SUM(p.amount_minor_units), 0) AS v FROM sale_payments p "
      "JOIN sales s ON s.id = p.sale_id WHERE s.customer_id = 'cust-1' "
      "AND s.status = 'COMPLETED' AND p.method = 'LOAN'",
    );
    final repaid = await db.rawQuery(
      'SELECT COALESCE(SUM(cash_minor_units + bank_minor_units), 0) AS v '
      "FROM credit_repayments WHERE customer_id = 'cust-1'",
    );
    return (debt.single['v'] as int) - (repaid.single['v'] as int);
  }

  test('a partly repaid credit sale asks for a refund before voiding', () async {
    await repository.saveSale(loanSale(id: 'sale-1', amount: 5000));
    await repay(3000);

    await expectLater(
      repository.voidSale('sale-1', 'user-1', 'Mistake'),
      throwsA(
        isA<VoidRefundRequiredException>().having(
          (e) => e.refundMinorUnits,
          'refund',
          3000,
        ),
      ),
    );
    final sale = (await db.query('sales', where: "id = 'sale-1'")).single;
    expect(sale['status'], 'COMPLETED');
    expect(
      await db.query('credit_repayments', where: "id LIKE 'refund:%'"),
      isEmpty,
    );
  });

  test('a confirmed refund voids the sale and pays the excess back', () async {
    await repository.saveSale(loanSale(id: 'sale-1', amount: 5000));
    await repay(3000);

    await repository.voidSale(
      'sale-1',
      'user-1',
      'Mistake',
      refundConfirmed: true,
    );

    final sale = (await db.query('sales', where: "id = 'sale-1'")).single;
    expect(sale['status'], 'VOIDED');
    final refund = (await db.query(
      'credit_repayments',
      where: "id = 'refund:sale-1'",
    )).single;
    expect(refund['cash_minor_units'], -3000);
    expect(refund['shift_id'], 'shift-1');
    expect(await outstanding(), 0);
    // The refund is the cloud's to write when it applies the void.
    expect(
      await db.query(
        'sync_outbox',
        where: "entity_id = 'refund:sale-1'",
      ),
      isEmpty,
    );
  });

  test('a confirmed refund needs an open shift to pay from', () async {
    await repository.saveSale(loanSale(id: 'sale-1', amount: 5000));
    await repay(3000);
    await db.update('shifts', {'status': 'CLOSED'});

    await expectLater(
      repository.voidSale('sale-1', 'user-1', 'Mistake', refundConfirmed: true),
      throwsA(predicate((e) => e.toString().contains('Open a shift'))),
    );
    final sale = (await db.query('sales', where: "id = 'sale-1'")).single;
    expect(sale['status'], 'COMPLETED');
  });

  test('an unrepaid credit sale voids normally', () async {
    await repository.saveSale(loanSale(id: 'sale-2', amount: 5000));
    await repository.voidSale('sale-2', 'user-1', 'Mistake');
    final sale = (await db.query('sales', where: "id = 'sale-2'")).single;
    expect(sale['status'], 'VOIDED');
  });

  test('a second live loan keeps the balance non-negative, so the void passes',
      () async {
    await repository.saveSale(loanSale(id: 'sale-3', amount: 5000));
    await repay(3000);
    await repository.saveSale(loanSale(id: 'sale-4', amount: 4000));

    // 5000 + 4000 - 3000 = 6000 outstanding; voiding the 5000 sale leaves
    // 1000, which is not negative.
    await repository.voidSale('sale-3', 'user-1', 'Mistake');
    final sale = (await db.query('sales', where: "id = 'sale-3'")).single;
    expect(sale['status'], 'VOIDED');
  });

  test('approving a void request for a repaid credit sale asks, then refunds',
      () async {
    await repository.saveSale(loanSale(id: 'sale-5', amount: 5000));
    await repay(3000);
    final now = DateTime.now().toIso8601String();
    await db.insert('void_requests', {
      'id': 'req-1',
      'sale_id': 'sale-5',
      'requested_by': 'user-1',
      'reason': 'Customer changed their mind',
      'status': 'PENDING',
      'created_at': now,
    });

    await expectLater(
      repository.approveVoidRequest('req-1', 'user-1'),
      throwsA(isA<VoidRefundRequiredException>()),
    );
    var sale = (await db.query('sales', where: "id = 'sale-5'")).single;
    expect(sale['status'], 'COMPLETED');
    expect((await db.query('void_requests')).single['status'], 'PENDING');

    await repository.approveVoidRequest(
      'req-1',
      'user-1',
      refundConfirmed: true,
    );
    sale = (await db.query('sales', where: "id = 'sale-5'")).single;
    expect(sale['status'], 'VOIDED');
    expect((await db.query('void_requests')).single['status'], 'APPROVED');
    expect(await outstanding(), 0);
  });
}
