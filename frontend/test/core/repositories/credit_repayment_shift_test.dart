import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

/// CR-07 / CR-09: a cash collection is money in a drawer, so it needs a
/// register that is actually open — and practice money from the demo account
/// must never reach the real drawer or the real customer's balance.
void main() {
  late Database db;
  late SaleRepository sales;
  late CreditRepository credit;
  late ShiftRepository shifts;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    credit = SqfliteCreditRepository(db);
    shifts = SqfliteShiftRepository(db);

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

  Future<void> addCustomer(String id, String name) async {
    await credit.saveCustomer(
      PosCustomer(id: id, name: name, createdAt: DateTime.now()),
    );
  }

  /// Books 5000 of debt so there is something to collect.
  Future<void> postLoan(String customerId) async {
    const saleId = 's-loan';
    await sales.saveSale(
      Sale(
        id: saleId,
        receiptNumber: 'R1',
        cashierId: 'user-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: customerId,
        paymentMethod: 'LOAN',
        subtotalMinorUnits: 5000,
        discountMinorUnits: 0,
        totalMinorUnits: 5000,
        amountPaidMinorUnits: 5000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          sellableSaleItem(
            id: 'item-$saleId',
            saleId: saleId,
            unitPriceMinorUnits: 5000,
          ),
        ],
        payments: [
          SalePayment(
            id: 'pay-$saleId-LOAN',
            saleId: saleId,
            method: 'LOAN',
            amountMinorUnits: 5000,
            createdAt: DateTime.now(),
          ),
        ],
      ),
    );
  }

  Future<void> repay({
    required String id,
    required String customerId,
    required int cash,
    required int bank,
    String? shiftId,
    String createdBy = 'user-1',
  }) {
    return credit.recordRepayment(
      id: id,
      customerId: customerId,
      cashMinorUnits: cash,
      bankMinorUnits: bank,
      shiftId: shiftId,
      createdBy: createdBy,
      createdAt: DateTime.now(),
    );
  }

  group('cash repayments need an open register', () {
    test('a cash repayment with no shift is refused', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');

      await expectLater(
        repay(id: 'rep-1', customerId: 'c-1', cash: 1000, bank: 0),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('Open the register before taking cash'),
            'message names the register',
          ),
        ),
      );
      expect(await credit.customerOutstandingMinorUnits('c-1'), 5000);
    });

    test('a cash repayment against a closed shift is refused', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');
      await db.update(
        'shifts',
        {'status': 'CLOSED', 'closed_at': DateTime.now().toIso8601String()},
        where: 'id = ?',
        whereArgs: ['shift-1'],
      );

      await expectLater(
        repay(
          id: 'rep-2',
          customerId: 'c-1',
          cash: 1000,
          bank: 0,
          shiftId: 'shift-1',
        ),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('Open the register before taking cash'),
            'message names the register',
          ),
        ),
      );
      expect(await credit.customerOutstandingMinorUnits('c-1'), 5000);
    });

    test('a cash repayment against an open shift is recorded', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');

      await repay(
        id: 'rep-3',
        customerId: 'c-1',
        cash: 1000,
        bank: 0,
        shiftId: 'shift-1',
      );

      expect(await credit.customerOutstandingMinorUnits('c-1'), 4000);
      final row = (await db.query(
        'credit_repayments',
        where: 'id = ?',
        whereArgs: ['rep-3'],
      )).single;
      expect(row['shift_id'], 'shift-1');
    });

    test('a bank-only repayment needs no shift at all', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');

      await repay(id: 'rep-4', customerId: 'c-1', cash: 0, bank: 1500);

      expect(await credit.customerOutstandingMinorUnits('c-1'), 3500);
      final row = (await db.query(
        'credit_repayments',
        where: 'id = ?',
        whereArgs: ['rep-4'],
      )).single;
      expect(row['shift_id'], isNull);
    });

    test('a mixed repayment needs the open shift for its cash leg', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');

      await expectLater(
        repay(id: 'rep-5', customerId: 'c-1', cash: 500, bank: 500),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('Open the register before taking cash'),
            'message names the register',
          ),
        ),
      );

      await repay(
        id: 'rep-5b',
        customerId: 'c-1',
        cash: 500,
        bank: 500,
        shiftId: 'shift-1',
      );
      expect(await credit.customerOutstandingMinorUnits('c-1'), 4000);
    });
  });

  group('practice money stays out of the real books', () {
    setUp(() async {
      await db.insert('users', {
        'id': 'demo-1',
        'username': 'training',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'CASHIER',
        'created_at': DateTime.now().toIso8601String(),
        'is_demo': 1,
      });
    });

    test('a demo collection is not in the drawer', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');

      // Real collection first, then a practice one on the same shift.
      await repay(
        id: 'rep-real',
        customerId: 'c-1',
        cash: 1000,
        bank: 0,
        shiftId: 'shift-1',
      );
      await repay(
        id: 'rep-demo',
        customerId: 'c-1',
        cash: 2000,
        bank: 0,
        shiftId: 'shift-1',
        createdBy: 'demo-1',
      );

      final shift = (await shifts.getActiveShift())!;
      final summary = await shifts.getShiftSummary(shift, userId: 'user-1');

      // Only the 1000 real collection belongs in the drawer.
      expect(
        summary['expected_cash'],
        1000,
        reason: 'expected cash must hold the real collection only',
      );
      expect(
        summary['cash_sales'],
        1000,
        reason: 'the practice collection is not a sale and not a tender',
      );
    });

    test('a demo collection does not reduce the real balance', () async {
      await addCustomer('c-1', 'Almaz');
      await postLoan('c-1');

      await repay(
        id: 'rep-demo',
        customerId: 'c-1',
        cash: 2000,
        bank: 0,
        shiftId: 'shift-1',
        createdBy: 'demo-1',
      );

      expect(
        await credit.customerOutstandingMinorUnits('c-1'),
        5000,
        reason: 'practice money never pays down a real debt',
      );
      final credits = await credit.listCustomerCredits();
      // Round 5 B1: Berari is always listed and never owes.
      final debt = {
        for (final c in credits) c.customer.id: c.outstandingMinorUnits,
      };
      expect(debt, {'c-1': 5000, 'walk-in': 0});
    });

    test(
      'a demo collection is not in the day snapshot or the closing cash',
      () async {
        await addCustomer('c-1', 'Almaz');
        await postLoan('c-1');
        await repay(
          id: 'rep-real',
          customerId: 'c-1',
          cash: 1000,
          bank: 0,
          shiftId: 'shift-1',
        );
        await repay(
          id: 'rep-demo',
          customerId: 'c-1',
          cash: 2000,
          bank: 700,
          shiftId: 'shift-1',
          createdBy: 'demo-1',
        );

        final now = DateTime.now();
        final day = DateRange(
          start: DateTime(
            now.year,
            now.month,
            now.day,
          ).subtract(const Duration(days: 1)),
          end: DateTime(
            now.year,
            now.month,
            now.day,
          ).add(const Duration(days: 2)),
        );
        final snap = await shifts.getRegisterSnapshot(day, userId: 'user-1');
        expect(snap['today_cash_sales'], 1000);
        expect(snap['today_bank_sales'], 0);

        final shift = (await shifts.getActiveShift())!;
        await shifts.closeShift(shift, 1000, userId: 'user-1');
        final closed = (await db.query(
          'shifts',
          where: 'id = ?',
          whereArgs: ['shift-1'],
        )).single;
        expect(
          closed['expected_cash_minor_units'],
          1000,
          reason: 'closing cash must hold the real collection only',
        );
      },
    );
  });
}
