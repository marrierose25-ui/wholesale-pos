import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Round 5 A8: the owner pays workers from the drawer; the register day
/// reflects it and a non-owner is refused.
void main() {
  late Database db;
  late SqfliteBulkOrderRepository bulkOrders;
  late SqfliteWorkersPayRepository workersPay;
  late SqfliteShiftRepository shifts;
  final now = DateTime.now().toIso8601String();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    bulkOrders = SqfliteBulkOrderRepository(db);
    workersPay = SqfliteWorkersPayRepository(db);
    shifts = SqfliteShiftRepository(db);
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'is_active': 1,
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
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('shifts', {
      'id': 'sh1',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 10000,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'st1',
      'name': 'Main',
      'code': 'MAIN',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'p1',
      'name': 'Sugar',
      'code': 'SUG',
      'unit': 'Karton',
      'selling_price_minor_units': 10000,
      'workers_price_minor_units': 30,
      'avg_cost_mm': 1000,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si1',
      'store_id': 'st1',
      'product_id': 'p1',
      'on_hand_milliunits': 100000,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': now,
    });
    await db.insert('bulk_orders', {
      'id': 'bo-1',
      'order_no': 1,
      'customer_id': 'cust-1',
      'store_id': 'st1',
      'status': 'OPEN',
      'created_by': 'owner',
      'created_at': now,
      'updated_at': now,
      'checked_at': now,
      'checked_by': 'owner',
      'paid_step_at': now,
      'paid_step_by': 'owner',
    });
    await db.insert('bulk_order_lines', {
      'id': 'bol-1',
      'order_id': 'bo-1',
      'line_no': 1,
      'product_id': 'p1',
      'product_name_snapshot': 'Sugar',
      'unit_label': 'Karton',
      'unit_factor_milliunits': 1000,
      'quantity_milliunits': 50000,
      'list_price_minor_units': 10000,
      'unit_price_minor_units': 10000,
      'workers_price_minor_units': 30,
      'cancelled_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  test('Round 6: purchase pay shows each current line and edit difference', () async {
    await db.insert('direct_purchases', {
      'id': 'purchase', 'store_id': 'st1', 'payment_method': 'CASH',
      'purchased_by': 'owner', 'purchased_at': now, 'created_at': now,
    });
    await db.insert('direct_purchase_lines', {
      'id': 'line', 'purchase_id': 'purchase', 'line_no': 1,
      'product_id': 'p1', 'product_name': 'pasta', 'unit': 'carton',
      'quantity_milliunits': 80000, 'unit_cost_minor_units': 100,
      'workers_price_minor_units': 500,
    });
    await db.insert('workers_pay_entries', {
      'id': 'pay', 'kind': 'PURCHASE', 'source_id': 'purchase',
      'amount_minor_units': 40000, 'created_by': 'owner', 'created_at': now,
    });
    final rows = await workersPay.entries();
    expect(rows.single.item, 'pasta');
    expect(rows.single.quantityMilliunits, 80000);
    expect(rows.single.unit, 'carton');
    expect(rows.single.rateMinorUnits, 500);
    expect(rows.single.amountMinorUnits, 40000);
    await db.update('direct_purchase_lines', {'quantity_milliunits': 60000},
      where: 'id = ?', whereArgs: ['line']);
    final edited = await workersPay.entries();
    expect(edited.fold<int>(0, (s, e) => s + e.amountMinorUnits), 40000);
    expect(edited.last.description, 'Purchase edit');
    expect(edited.last.amountMinorUnits, 10000);
  });

  test('owner pays workers from the drawer; cashier is refused', () async {
    await bulkOrders.release('bo-1', userId: 'owner');
    await bulkOrders.take(
      lineId: 'bol-1',
      quantityMilliunits: 50000,
      userId: 'owner',
    );
    expect(await workersPay.balance(), 1500);
    final load = (await workersPay.entries()).single;
    expect(load.customerId, 'cust-1');
    expect(load.customerName, 'Abebe');

    await expectLater(
      workersPay.payWorkers(amountMinor: 1500, userId: 'cashier'),
      throwsA(
        predicate(
          (e) => e.toString().contains('Only the owner can pay workers.'),
        ),
      ),
    );

    await workersPay.payWorkers(amountMinor: 1500, userId: 'owner');
    expect(await workersPay.balance(), 0);
    final day = await shifts.getRegisterDay(DateTime.now(), userId: 'owner');
    expect(day.workersPaid, 1500);
    expect(day.drawerEnd, 8500);
    expect(day.reconciles, isTrue);
  });
}
