import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late ShiftRepository repository;

  final now = DateTime.now();
  final todayOpen = DateTime(now.year, now.month, now.day, 9);
  final yesterdayOpen = DateTime(now.year, now.month, now.day - 1, 9);
  final twoDaysAgoOpen = DateTime(now.year, now.month, now.day - 2, 9);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteShiftRepository(db);
    final stamp = DateTime.now().toIso8601String();

    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': stamp,
    });
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'meron',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'is_active': 1,
      'created_at': stamp,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });

    await _insertShift(
      db,
      id: 'two-days-ago',
      status: 'CLOSED',
      openedAt: twoDaysAgoOpen,
      closedAt: twoDaysAgoOpen.add(const Duration(hours: 10)),
      expected: 10000,
      closing: 9500, // short by 500
      cashierId: 'owner-1',
    );
    await _insertShift(
      db,
      id: 'yesterday',
      status: 'CLOSED',
      openedAt: yesterdayOpen,
      closedAt: yesterdayOpen.add(const Duration(hours: 10)),
      expected: 5000,
      closing: 5000, // balanced
      cashierId: 'cashier-1',
    );
    await _insertShift(
      db,
      id: 'today',
      status: 'OPEN',
      openedAt: todayOpen,
      cashierId: 'owner-1',
    );
  });

  tearDown(() async {
    await db.close();
  });

  // A worker with only POS ticked filled in a sale and was refused at Save;
  // one with only Register ticked was refused on the Register page itself.
  test('one tick is enough for its own page', () async {
    Future<void> tick(String feature) => db.update(
      'users',
      {'permissions': '["$feature"]'},
      where: "id = 'cashier-1'",
    );
    final today = DateRange(start: todayOpen, end: todayOpen.add(const Duration(days: 1)));
    final whole = DateRange(start: yesterdayOpen, end: today.end);
    await tick('pos');
    final shift = await repository.ensureActiveShift(
      'cashier-1',
      userId: 'cashier-1',
    );
    expect(shift.id, 'today');
    expect(
      repository.getCashMovements(userId: 'cashier-1', period: today),
      throwsException,
    );
    await tick('register');
    await repository.getCashMovements(userId: 'cashier-1', period: today);
    await repository.listRegisterDays(
      DateRange(start: DateTime(now.year, now.month, now.day), end: today.end),
      userId: 'cashier-1',
    );
    await expectLater(
      repository.listRegisterDays(whole, userId: 'cashier-1'),
      throwsException,
    );
    // Reports is made of the sales and the cash out, Dashboard of the sales.
    final sales = SqfliteSaleRepository(db);
    await tick('reports');
    await repository.getCashMovements(userId: 'cashier-1', period: whole);
    await sales.getSales(userId: 'cashier-1', period: whole);
    await tick('dashboard');
    await sales.getSales(userId: 'cashier-1', period: whole);
    await SqfliteReportingRepository(db).getProductSalesSummary(
      userId: 'cashier-1',
      period: whole,
    );
    await tick('warehouse');
    await expectLater(sales.getSales(userId: 'cashier-1'), throwsException);
  });

  test('returns all shifts newest-first with the cashier name', () async {
    final shifts = await repository.getShiftHistory();

    expect(shifts.map((s) => s.id).toList(), [
      'today',
      'yesterday',
      'two-days-ago',
    ]);
    final yesterday = shifts.firstWhere((s) => s.id == 'yesterday');
    expect(yesterday.cashierName, 'meron');
  });

  test('filters by a single day (today) by opened date', () async {
    final shifts = await repository.getShiftHistory(period: DateRange.today());
    expect(shifts.map((s) => s.id).toList(), ['today']);
  });

  test('filters by yesterday', () async {
    final shifts = await repository.getShiftHistory(
      period: DateRange.yesterday(),
    );
    expect(shifts.map((s) => s.id).toList(), ['yesterday']);
  });

  test('status filter separates open and closed shifts', () async {
    final open = await repository.getShiftHistory(status: 'OPEN');
    expect(open.map((s) => s.id).toList(), ['today']);

    final closed = await repository.getShiftHistory(status: 'CLOSED');
    expect(closed.map((s) => s.id).toSet(), {'yesterday', 'two-days-ago'});
  });

  test('combined date + status filter', () async {
    // Yesterday restricted to CLOSED shifts is exactly one row.
    final shifts = await repository.getShiftHistory(
      period: DateRange.yesterday(),
      status: 'CLOSED',
    );
    expect(shifts.single.id, 'yesterday');
  });

  test('exposes the counted-minus-expected discrepancy', () async {
    final shifts = await repository.getShiftHistory(status: 'CLOSED');
    final yesterday = shifts.firstWhere((s) => s.id == 'yesterday');
    final short = shifts.firstWhere((s) => s.id == 'two-days-ago');
    final open = await repository.getShiftHistory(status: 'OPEN');

    expect(yesterday.discrepancy, 0);
    expect(short.discrepancy, -500);
    // An open shift has no closing figure yet.
    expect(open.single.discrepancy, isNull);
  });

  // F-002: shift repository reads enforce feature-tick authorization.
  test(
    'getShiftHistory requires the register_history tick for staff',
    () async {
      await expectLater(
        repository.getShiftHistory(userId: 'cashier-1'),
        throwsException,
      );
      expect(
        (await repository.getShiftHistory(userId: 'owner-1')).isNotEmpty,
        isTrue,
      );
    },
  );

  test(
    'getCashMovements requires the register_history tick for staff',
    () async {
      await expectLater(
        repository.getCashMovements(userId: 'cashier-1'),
        throwsException,
      );
      expect(
        (await repository.getCashMovements(userId: 'owner-1')).isEmpty,
        isTrue,
      );
    },
  );

  test('getRegisterSnapshot requires the register tick', () async {
    await expectLater(
      repository.getRegisterSnapshot(DateRange.today(), userId: 'cashier-1'),
      throwsException,
    );
    expect(
      (await repository.getRegisterSnapshot(
        DateRange.today(),
        userId: 'owner-1',
      )).isNotEmpty,
      isTrue,
    );
  });

  test('getShiftSummary requires the register tick', () async {
    final open = await repository.getActiveShift(userId: 'owner-1');
    expect(open, isNotNull);
    if (open == null) return;
    await expectLater(
      repository.getShiftSummary(open, userId: 'cashier-1'),
      throwsException,
    );
    expect(
      (await repository.getShiftSummary(
        open,
        userId: 'owner-1',
      )).containsKey('expected_cash'),
      isTrue,
    );
  });
}

Future<void> _insertShift(
  Database db, {
  required String id,
  required String status,
  required DateTime openedAt,
  DateTime? closedAt,
  int? expected,
  int? closing,
  required String cashierId,
}) async {
  await db.insert('shifts', {
    'id': id,
    'cashier_id': cashierId,
    'opening_cash_minor_units': 0,
    'closing_cash_minor_units': closing,
    'expected_cash_minor_units': expected,
    'status': status,
    'opened_at': openedAt.toIso8601String(),
    'closed_at': closedAt?.toIso8601String(),
  });
}
