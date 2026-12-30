import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Fix 8: a later edit or void of a cash movement belongs to its own day, so
/// a day that was already closed keeps the numbers it closed with.
void main() {
  late Database db;
  late SqfliteShiftRepository shifts;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    shifts = SqfliteShiftRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner', 'username': 'owner', 'password_hash': 'x', 'salt': 'x',
      'role': 'OWNER', 'permissions': '[]', 'is_active': 1, 'created_at': now,
    });
    await db.insert('devices', {'id': 'd-1', 'name': 'PC', 'platform': 'Windows'});
  });

  tearDown(() async => db.close());

  /// Seeds a 500 Br cash sale and a 200 Br Cash in on day 1, then closes it.
  /// [day1] and [day2] are ISO timestamps; [z] adds a UTC suffix to rows.
  Future<void> seed({
    required String day1,
    required String day2,
    required String editAt,
    required String voidAt,
    bool z = false,
  }) async {
    String stamp(String s) => z ? '${s}Z' : s;
    await db.insert('shifts', {
      'id': 'sh-1', 'cashier_id': 'owner', 'opening_cash_minor_units': 0,
      'status': 'OPEN', 'opened_at': stamp('${day1.substring(0, 10)}T00:00:00'),
    });
    await db.insert('sales', {
      'id': 'sale-1', 'receipt_number': 'R-1', 'device_id': 'd-1',
      'cashier_id': 'owner', 'shift_id': 'sh-1', 'customer_id': 'c-1',
      'customer_name': 'Abebe', 'status': 'COMPLETED',
      'payment_method': 'CASH', 'subtotal_minor_units': 50000,
      'discount_minor_units': 0, 'total_minor_units': 50000,
      'amount_paid_minor_units': 50000, 'change_minor_units': 0,
      'created_at': stamp('${day1}T10:00:00'),
      'edit_count': 1,
    });
    await db.insert('sale_payments', {
      'id': 'pay-1', 'sale_id': 'sale-1', 'method': 'CASH',
      'amount_minor_units': 45000, 'created_at': stamp('${day1}T10:00:00'),
    });
    await db.insert('cash_movements', {
      'id': 'cm-1', 'shift_id': 'sh-1', 'user_id': 'owner', 'type': 'DEPOSIT',
      'amount_minor_units': 20000, 'reason': 'Cash in',
      'created_at': stamp('${day1}T12:00:00'),
      'void_status': 'APPROVED', 'voided_by': 'owner',
      'voided_at': stamp(voidAt),
    });
    await db.insert('sale_revisions', {
      'id': 'rev-1', 'sale_id': 'sale-1', 'revision_no': 1,
      'edited_by': 'owner', 'edited_at': stamp(editAt), 'kind': 'PAYMENTS',
      'before_json': '{}', 'after_json': '{}',
    });
    await db.insert('sale_payment_changes', {
      'id': 'chg-1', 'sale_id': 'sale-1', 'revision_id': 'rev-1',
      'method': 'CASH', 'delta_minor_units': -5000,
      'created_at': stamp(editAt), 'user_id': 'owner',
    });
  }

  Future<List<RegisterDay>> days() => shifts.listRegisterDays(
        DateRange(
          start: DateTime(2026, 12, 20),
          end: DateTime(2026, 12, 24),
        ),
      );

  for (final z in [false, true]) {
    test('${z ? 'UTC' : 'local'}: edit and void on day 2 leave day 1 closed', () async {
      await seed(
        day1: '2026-12-21', day2: '2026-12-22',
        editAt: '2026-12-22T10:00:00', voidAt: '2026-12-22T11:00:00', z: z,
      );
      final list = await days();
      final d1 = list.firstWhere((d) => d.day == DateTime(2026, 12, 21));
      final d2 = list.firstWhere((d) => d.day == DateTime(2026, 12, 22));
      expect(d1.cashSales, 50000);
      expect(d1.creditsIn, 20000);
      expect(d1.drawerEnd, 70000);
      expect(d1.cashPaymentChanges, 0);
      expect(d2.cashSales, 0);
      expect(d2.cashPaymentChanges, -25000);
      expect(d2.drawerEnd, 45000);
      expect(d2.reconciles, isTrue);
      expect(d2.editedSaleFrom, isNull); // The day also contains a Cash in void.
    });
  }

  test('a day with only an edit says the sale it was edited from', () async {
    await seed(
      day1: '2026-12-21', day2: '2026-12-22',
      editAt: '2026-12-22T10:00:00', voidAt: '2026-12-22T11:00:00',
    );
    await db.update('cash_movements', {'void_status': null, 'voided_at': null});
    final d2 = (await days()).firstWhere((d) => d.day == DateTime(2026, 12, 22));
    expect(d2.editedSaleFrom, '2026-12-21');
  });

  test('edit at 23:30 and at 00:30 Addis time land on the right day', () async {
    for (final (editAt, voidAt, expectedDay) in [
      ('2026-12-21T23:30:00', '2026-12-21T23:31:00', '2026-12-21'),
      ('2026-12-22T00:30:00', '2026-12-22T00:31:00', '2026-12-22'),
    ]) {
      await db.delete('sale_payment_changes');
      await db.delete('sale_revisions');
      await db.delete('cash_movements');
      await db.delete('sale_payments');
      await db.delete('sales');
      await db.delete('shifts');
      await seed(
        day1: '2026-12-21', day2: '2026-12-22',
        editAt: editAt, voidAt: voidAt,
      );
      final list = await days();
      final d1 = list.firstWhere((d) => d.day == DateTime(2026, 12, 21));
      if (expectedDay == '2026-12-21') {
        expect(d1.cashPaymentChanges, 0);
        expect(d1.cashSales, 45000);
        expect(d1.reconciles, isTrue);
      } else {
        final d2 = list.firstWhere((d) => d.day == DateTime(2026, 12, 22));
        expect(d1.cashSales, 50000);
        expect(d1.creditsIn, 20000);
        expect(d1.drawerEnd, 70000);
        expect(d2.cashPaymentChanges, -25000);
        expect(d2.reconciles, isTrue);
      }
      expect(d1.reconciles, isTrue);
    }
  });

  test('an edit on the same day changes that day as before', () async {
    await seed(
      day1: '2026-12-21', day2: '2026-12-22',
      editAt: '2026-12-21T14:00:00', voidAt: '2026-12-21T14:01:00',
    );
    final list = await days();
    final d1 = list.firstWhere((d) => d.day == DateTime(2026, 12, 21));
    // SALE tender subtracts the same-day revision delta, so the sale's day
    // becomes 450 and the deposit was voided the same day.
    expect(d1.cashSales, 45000);
    expect(d1.creditsIn, 0);
    expect(d1.cashPaymentChanges, 0);
    expect(d1.drawerEnd, 45000);
    expect(d1.reconciles, isTrue);
  });
}
