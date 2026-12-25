import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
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
      'opened_at': '2026-12-10T00:00:00.000',
    });
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> addMovement(
    String id,
    String createdAt,
    int amount, {
    String type = 'DEPOSIT',
  }) async {
    await db.insert('cash_movements', {
      'id': id,
      'shift_id': 'sh1',
      'user_id': 'owner',
      'type': type,
      'amount_minor_units': amount,
      'reason': 'Test',
      'created_at': createdAt,
    });
  }

  test('movements on three days come back on their own day', () async {
    await addMovement('m1', '2026-12-10T09:00:00.000', 1000);
    await addMovement('m2', '2026-12-11T09:00:00.000', 2000);
    await addMovement('m3', '2026-12-12T09:00:00.000', 3000);

    final days = await repo.listRegisterDays(
      DateRange(start: DateTime(2026, 12, 10), end: DateTime(2026, 12, 13)),
      userId: 'owner',
    );
    expect(days.length, 3);
    expect(days.map((d) => d.creditsIn), [1000, 2000, 3000]);

    final second = await repo.getCashMovements(
      userId: 'owner',
      period: DateRange(
        start: DateTime(2026, 12, 11),
        end: DateTime(2026, 12, 12),
      ),
    );
    expect(second.length, 1);
    expect(second.single.id, 'm2');
  });

  test('20:30 UTC and 21:30 UTC cross the Addis midnight boundary', () async {
    // Addis is UTC+3: 20:30 UTC is still 23:30 on 10 Dec locally, while
    // 21:30 UTC is already 00:30 on 11 Dec (R3-G2). Round 4: A6 moved the
    // grouping to the local date, so the +3h rule now applies only to
    // Z-stamped (cloud-pulled) rows — the boundary needs the suffix.
    await addMovement('late', '2026-12-10T20:30:00.000Z', 1000);
    await addMovement('early', '2026-12-10T21:30:00.000Z', 2000);

    final days = await repo.listRegisterDays(
      DateRange(start: DateTime(2026, 12, 10), end: DateTime(2026, 12, 12)),
      userId: 'owner',
    );
    expect(days.length, 2);
    expect(days.first.creditsIn, 1000);
    expect(days.last.creditsIn, 2000);
  });

  test(
    'the drawer carries over: drawerEnd(day) = drawerStart(next day)',
    () async {
      await addMovement('m1', '2026-12-10T09:00:00.000', 1000);
      await addMovement('m2', '2026-12-11T09:00:00.000', 2000);

      final first = await repo.getRegisterDay(
        DateTime(2026, 12, 10),
        userId: 'owner',
      );
      final second = await repo.getRegisterDay(
        DateTime(2026, 12, 11),
        userId: 'owner',
      );
      expect(first.drawerEnd, second.drawerStart);
    },
  );

  test('a quiet day still opens with the cash left the day before', () async {
    await addMovement('m1', '2026-12-10T09:00:00.000', 1000);

    final quiet = await repo.getRegisterDay(
      DateTime(2026, 12, 11),
      userId: 'owner',
    );
    expect(quiet.drawerStart, 1000);
    expect(quiet.drawerEnd, 1000);
    expect(quiet.hasActivity, isFalse);
  });
}
