import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_core/users.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_local_engine/src/repositories/feature_gate.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    for (final (id, role) in [('owner', 'OWNER'), ('dawit', 'CASHIER')]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'y',
        'role': role,
        'permissions': '[]',
        'is_demo': 0,
        'created_at': '2026-12-31T08:00:00',
      });
    }
  });
  tearDown(() async {
    SyncOutbox.signedInUserId = null;
    await db.close();
  });

  Future<void> give(List<String> permissions) => db.update(
    'users',
    {'permissions': jsonEncode(permissions)},
    where: "id = 'dawit'",
  );

  final ticks = [
    for (final pages in kRightPages.values) ...pages,
  ];

  test('every action: yes passes, no and ask are refused', () async {
    for (final rule in kRightRules) {
      final warehouse = kWarehouseTicks.contains(rule.key);
      Future<void> check() => requireAction(db, 'dawit', rule.key);

      await give([
        ...ticks.where((t) => t != rule.key || !warehouse),
        if (warehouse) rule.key else '${rule.key}:yes',
      ]);
      await check();

      await give([
        ...ticks.where((t) => t != rule.key || !warehouse),
        if (!warehouse) '${rule.key}:no',
      ]);
      await expectLater(
        check(),
        throwsA(
          predicate((e) => '$e'.contains('You may not do this: ${rule.label}.')),
        ),
        reason: rule.key,
      );

      if (rule.canAsk) {
        await give([...ticks, '${rule.key}:ask']);
        await expectLater(
          check(),
          throwsA(predicate((e) => '$e'.contains('This needs a yes'))),
          reason: rule.key,
        );
        await requireAction(db, 'dawit', rule.key, askIsEnough: true);
      }
      // Nobody named: a test from before the check.
      await requireAction(db, null, rule.key);
      await requireAction(db, 'owner', rule.key);
    }
  });

  test('a refused cash movement and customer change write nothing', () async {
    await db.insert('pos_customers', {
      'id': 'c1',
      'name': 'Hana',
      'created_at': '2026-12-31T08:00:00',
      'updated_at': '2026-12-31T08:00:00',
    });
    await give(['pos', 'register', 'cash_out:no', 'customers:no', 'customer_save:no', 'customer_delete:no']);
    SyncOutbox.signedInUserId = 'dawit';
    Future<String> state() async => jsonEncode([
      for (final table in [
        'cash_movements',
        'pos_customers',
        'sync_outbox',
        'audit_logs',
      ])
        await db.query(table),
    ]);
    final before = await state();
    final credit = SqfliteCreditRepository(db);
    for (final refused in [
      () => SqfliteShiftRepository(
        db,
      ).addCashMovement('s', 'WITHDRAWAL', 100, 'x', userId: 'dawit'),
      () => credit.saveCustomer(
        PosCustomer(
          id: 'c1',
          name: 'Other',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
      ),
      () => credit.deleteCustomer('c1', actorUserId: 'dawit'),
    ]) {
      await expectLater(
        refused(),
        throwsA(predicate((e) => '$e'.contains('You may not do this'))),
      );
    }
    expect(await state(), before);
    // Adding still works from the till.
    await credit.saveCustomer(
      PosCustomer(
        id: 'c2',
        name: 'New',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
  });

  test('which rights an edited sale holds', () {
    List<String> keys({
      int quantity = 2000,
      int price = 100,
      int total = 200,
      Map<String, int> after = const {'CASH': 200},
      bool isReturn = false,
    }) => rightsOfSaleEdit(
      isReturn: isReturn,
      oldTotal: 200,
      newTotal: total,
      oldQuantity: {'p': 2000},
      oldPrices: {('p', 100)},
      lines: [
        (productId: 'p', quantity: quantity, price: price, itemPrice: 100),
      ],
      before: {'CASH': 200},
      after: after,
    )..sort();

    expect(keys(), ['sale_edit']);
    expect(keys(quantity: 1000, total: 100, after: {'CASH': 100}), [
      'sale_lower',
    ]);
    expect(
      keys(
        quantity: 1000,
        total: 100,
        after: {'CASH': 100},
        isReturn: true,
      ),
      ['sale_return'],
    );
    expect(keys(quantity: 3000, total: 300, after: {'LOAN': 300}), [
      'sale_edit',
      'sell_loan',
    ]);
    expect(keys(price: 90, total: 180, after: {'CASH': 180}), [
      'price_change',
      'sale_edit',
      'sale_lower',
    ]);
  });
}
