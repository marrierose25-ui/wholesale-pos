import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SqfliteShiftRepository repo;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repo = SqfliteShiftRepository(db);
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
    await db.insert('users', {
      'id': 'cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'permissions': '["register"]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'dev1',
      'name': 'Till',
      'platform': 'android',
    });
    await db.insert('shifts', {
      'id': 'sh1',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('cash_movements', {
      'id': 'cm1',
      'shift_id': 'sh1',
      'user_id': 'cashier',
      'type': 'DEPOSIT',
      'amount_minor_units': 5000,
      'reason': 'Float',
      'created_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  test('a cashier request stays PENDING until the owner decides', () async {
    await repo.requestCashMovementVoid('cm1', 'Wrong float', userId: 'cashier');

    final row = await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: ['cm1'],
    );
    expect(row.first['void_status'], 'PENDING');
    expect(row.first['void_reason'], 'Wrong float');

    final pending = await repo.getPendingCashMovementVoids();
    expect(pending.map((m) => m.id), contains('cm1'));

    await expectLater(
      repo.approveCashMovementVoid('cm1', userId: 'cashier'),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('You may not do this: Say yes or no to requests.'),
        ),
      ),
    );

    await repo.approveCashMovementVoid('cm1', userId: 'owner');
    final after = await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: ['cm1'],
    );
    expect(after.first['void_status'], 'APPROVED');
    expect(after.first['voided_by'], 'owner');
  });

  test('a rejected void keeps the movement in the drawer', () async {
    await repo.requestCashMovementVoid('cm1', 'Wrong float', userId: 'cashier');
    await repo.rejectCashMovementVoid('cm1', userId: 'owner');

    final row = await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: ['cm1'],
    );
    expect(row.first['void_status'], 'REJECTED');

    final summary = await repo.getShiftSummary(
      (await repo.getActiveShift())!,
      userId: 'owner',
    );
    expect(summary['deposits'], 5000);
  });

  test('an approved void leaves the drawer balance', () async {
    await repo.requestCashMovementVoid('cm1', 'Wrong float', userId: 'owner');
    final summary = await repo.getShiftSummary(
      (await repo.getActiveShift())!,
      userId: 'owner',
    );
    expect(summary['deposits'], 0);
    expect(summary['expected_cash'], 0);
  });
}
