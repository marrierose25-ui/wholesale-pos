import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SaleRepository sales;
  late CreditRepository credit;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    credit = SqfliteCreditRepository(db);

    await db.insert('users', {
      'id': 'user-1',
      'username': 'abebe',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': DateTime.now().toIso8601String(),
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
      'opened_at': DateTime.now().toIso8601String(),
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
  });

  tearDown(() async {
    await db.close();
  });

  Future<PosCustomer> addCustomer(String id, String name) async {
    final customer = PosCustomer(
      id: id,
      name: name,
      phone: '0911',
      createdAt: DateTime.now(),
    );
    await credit.saveCustomer(customer);
    return customer;
  }

  Future<void> postSale({
    required String id,
    required String receipt,
    required String? customerId,
    required String method,
    required int amountPaid,
    int total = 5000,
    List<SalePayment> payments = const [],
  }) async {
    await sales.saveSale(
      Sale(
        id: id,
        receiptNumber: receipt,
        cashierId: 'user-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: customerId,
        paymentMethod: method,
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        amountPaidMinorUnits: amountPaid,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          sellableSaleItem(
            id: 'item-$id',
            saleId: id,
            unitPriceMinorUnits: total,
          ),
        ],
        payments: payments,
      ),
    );
  }

  SalePayment loan(String saleId, int amount) => SalePayment(
    id: 'pay-$saleId-LOAN',
    saleId: saleId,
    method: 'LOAN',
    amountMinorUnits: amount,
    createdAt: DateTime.now(),
  );

  SalePayment cash(String saleId, int amount) => SalePayment(
    id: 'pay-$saleId-CASH',
    saleId: saleId,
    method: 'CASH',
    amountMinorUnits: amount,
    createdAt: DateTime.now(),
  );

  test('customer directory lists active customers alphabetically',
      () async {
    await addCustomer('c-2', 'Biniam');
    await addCustomer('c-1', 'Almaz');
    final list = await credit.listCustomers();
    expect(list.map((c) => c.name), ['Almaz', 'Biniam']);
    expect(list.first.phone, '0911');
  });

  test('loan sale books debt against its credit customer', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-loan',
      receipt: 'R1',
      customerId: 'c-1',
      method: 'LOAN',
      amountPaid: 5000,
      payments: [loan('s-loan', 5000)],
    );

    expect(await credit.customerDebtMinorUnits('c-1'), 5000);
    expect(await credit.customerOutstandingMinorUnits('c-1'), 5000);

    final credits = await credit.listCustomerCredits();
    expect(credits.single.customer.id, 'c-1');
    expect(credits.single.outstandingMinorUnits, 5000);
  });

  test('mixed sale counts only the LOAN tender as debt', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-mix',
      receipt: 'R2',
      customerId: 'c-1',
      method: 'MIXED',
      amountPaid: 3000,
      payments: [
        cash('s-mix', 3000),
        loan('s-mix', 2000),
      ],
    );
    expect(await credit.customerDebtMinorUnits('c-1'), 2000);
  });

  test('sale without customer_id creates no debt', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-cash',
      receipt: 'R3',
      customerId: null,
      method: 'CASH',
      amountPaid: 5000,
    );
    expect(await credit.customerDebtMinorUnits('c-1'), 0);
  });

  test('repayment splits cash/bank and reduces outstanding', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-loan',
      receipt: 'R4',
      customerId: 'c-1',
      method: 'LOAN',
      amountPaid: 5000,
      payments: [loan('s-loan', 5000)],
    );
    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'c-1',
      cashMinorUnits: 3000,
      bankMinorUnits: 2000,
      note: 'first payment',
      shiftId: 'shift-1',
      createdBy: 'user-1',
      createdAt: DateTime.now(),
    );

    expect(await credit.customerRepaidMinorUnits('c-1'), 5000);
    expect(await credit.customerOutstandingMinorUnits('c-1'), 0);

    final repayments = await credit.listRepayments(customerId: 'c-1');
    expect(repayments.single.totalMinorUnits, 5000);
    expect(repayments.single.note, 'first payment');
    expect(repayments.single.shiftId, 'shift-1');
  });

  test('repayment cannot exceed the outstanding balance', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-loan',
      receipt: 'R5',
      customerId: 'c-1',
      method: 'LOAN',
      amountPaid: 5000,
      payments: [loan('s-loan', 5000)],
    );
    await expectLater(
      credit.recordRepayment(
        id: 'rep-big',
        customerId: 'c-1',
        cashMinorUnits: 6000,
        bankMinorUnits: 0,
        createdBy: 'user-1',
        createdAt: DateTime.now(),
      ),
      throwsException,
    );
    expect(await db.query('credit_repayments'), isEmpty);
  });

  test('repayment rejects zero amounts and unknown customers', () async {
    await addCustomer('c-1', 'Almaz');
    await expectLater(
      credit.recordRepayment(
        id: 'rep-zero',
        customerId: 'c-1',
        cashMinorUnits: 0,
        bankMinorUnits: 0,
        createdBy: 'user-1',
        createdAt: DateTime.now(),
      ),
      throwsException,
    );
    await expectLater(
      credit.recordRepayment(
        id: 'rep-ghost',
        customerId: 'no-such',
        cashMinorUnits: 100,
        bankMinorUnits: 0,
        createdBy: 'user-1',
        createdAt: DateTime.now(),
      ),
      throwsException,
    );
  });

  test('voided sale drops out of the debt', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-void',
      receipt: 'R6',
      customerId: 'c-1',
      method: 'LOAN',
      amountPaid: 5000,
      payments: [loan('s-void', 5000)],
    );
    expect(await credit.customerOutstandingMinorUnits('c-1'), 5000);

    // Simulate the void the sale repository performs.
    await db.update(
      'sales',
      {'status': 'VOIDED'},
      where: 'id = ?',
      whereArgs: ['s-void'],
    );
    expect(await credit.customerOutstandingMinorUnits('c-1'), 0);
  });

  test('deleteCustomer hides the record but keeps history', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-loan',
      receipt: 'R7',
      customerId: 'c-1',
      method: 'LOAN',
      amountPaid: 5000,
      payments: [loan('s-loan', 5000)],
    );
    await credit.deleteCustomer('c-1');

    expect(await credit.listCustomers(), isEmpty);
    // Debt queries still resolve — history is preserved.
    expect(await credit.customerDebtMinorUnits('c-1'), 5000);
    // And a repayment against the deleted customer is refused.
    await expectLater(
      credit.recordRepayment(
        id: 'rep-late',
        customerId: 'c-1',
        cashMinorUnits: 100,
        bankMinorUnits: 0,
        createdBy: 'user-1',
        createdAt: DateTime.now(),
      ),
      throwsException,
    );
  });

  test('customer and repayment writes stage sync outbox entries',
      () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(
      id: 's-loan',
      receipt: 'R8',
      customerId: 'c-1',
      method: 'LOAN',
      amountPaid: 5000,
      payments: [loan('s-loan', 5000)],
    );
    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'c-1',
      cashMinorUnits: 1000,
      bankMinorUnits: 0,
      createdBy: 'user-1',
      createdAt: DateTime.now(),
    );

    final outbox = await db.query('sync_outbox');
    final types = outbox.map((r) => r['entity_type'] as String).toSet();
    expect(types, contains('pos_customer'));
    expect(types, contains('credit_repayment'));
    expect(types, contains('sale'));
  });
}
