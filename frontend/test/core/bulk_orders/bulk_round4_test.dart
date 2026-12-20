import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Round 4 I1/I2/B3/H1: bulk-order customer list, forced prices, Paid step,
/// repayment clearing the order, and the workers' pay BULK_LOAD entry.
void main() {
  late Database db;
  late BulkOrderRepository bulk;
  late CreditRepository credit;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    bulk = SqfliteBulkOrderRepository(db);
    credit = SqfliteCreditRepository(db);
    final now = DateTime.now().toIso8601String();
    Future<void> user(String id, String role,
        {List<String> permissions = const []}) =>
        db.insert('users', {
          'id': id,
          'username': id,
          'password_hash': 'x',
          'salt': 'x',
          'role': role,
          'permissions': jsonEncode(permissions),
          'created_at': now,
        });
    await user('owner-1', 'OWNER');
    await user('cashier-1', 'CASHIER', permissions: ['bulk_orders']);
    await db.insert('devices', {'id': 'd-1', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'owner-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'carton',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 5000,
      'workers_price_minor_units': 500,
      'avg_cost_mm': 4000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-2',
      'name': 'Sugar',
      'code': 'SG',
      'unit': 'carton',
      'selling_price_minor_units': 8000,
      'bought_price_minor_units': 4000,
      'workers_price_minor_units': 300,
      'avg_cost_mm': 3000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-2',
      'name': 'Not Listed',
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 100000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await bulk.addBulkCustomer('c-1', userId: 'owner-1');
  });

  tearDown(() async => db.close());

  test('v50 upgrade seeds stable customer ids without an outbox row', () async {
    final dir = await Directory.systemTemp.createTemp('bulk_v50_');
    final path = '${dir.path}/test.db';
    try {
      var old = await LocalDatabase.openAt(path);
      final now = DateTime.now().toIso8601String();
      await old.insert('users', {
        'id': 'owner-1', 'username': 'owner', 'password_hash': 'x',
        'salt': 'x', 'role': 'OWNER', 'created_at': now,
      });
      await old.insert('stores', {
        'id': 'store-1', 'name': 'Store', 'pos_direct_deduction': 1,
        'created_at': now, 'updated_at': now,
      });
      await old.insert('pos_customers', {
        'id': 'c-1', 'name': 'Customer', 'created_at': now, 'updated_at': now,
      });
      await old.insert('bulk_orders', {
        'id': 'bo-1', 'customer_id': 'c-1', 'store_id': 'store-1',
        'created_by': 'owner-1', 'created_at': now, 'updated_at': now,
      });
      await old.execute('DROP TABLE bulk_customer_prices');
      await old.execute('DROP TABLE bulk_customers');
      await old.delete('sync_outbox');
      await old.execute('PRAGMA user_version = 50');
      await old.close();
      final upgraded = await LocalDatabase.openAt(path);
      try {
        expect((await upgraded.query('bulk_customers')).single['id'], 'bc:c-1');
        expect(await upgraded.query('sync_outbox',
            where: 'entity_type = ?', whereArgs: ['bulk_customer']), isEmpty);
      } finally {
        await upgraded.close();
      }
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('removing and adding a customer reuses the id and queues one row', () async {
    // The earlier add and removal have been delivered before the new add.
    await db.update('sync_outbox', {'status': 'synced'},
        where: 'entity_type = ?', whereArgs: ['bulk_customer']);
    await bulk.removeBulkCustomer('c-1', userId: 'owner-1');
    await db.update('sync_outbox', {'status': 'synced'},
        where: 'entity_type = ?', whereArgs: ['bulk_customer']);
    await bulk.addBulkCustomer('c-1', userId: 'owner-1');
    final rows = await db.query('bulk_customers', where: 'deleted_at IS NULL');
    expect(rows.single['id'], 'bc:c-1');
    final queued = await db.query('sync_outbox',
        where: "entity_type = ? AND status = 'pending'", whereArgs: ['bulk_customer']);
    expect(queued, hasLength(1));
  });

  test('new customer price uses a stable id', () async {
    await bulk.saveCustomerPrices('c-1', {'prod-1': 9000}, userId: 'owner-1');
    expect((await db.query('bulk_customer_prices')).single['id'],
        'bcp:c-1:prod-1');
  });
  test('bulk customer and price IDs are reused after removal', () async {
    await bulk.removeBulkCustomer('c-1', userId: 'owner-1');
    await bulk.addBulkCustomer('c-1', userId: 'owner-1');
    final customers = await db.query('bulk_customers',
        where: 'customer_id = ? AND deleted_at IS NULL', whereArgs: ['c-1']);
    expect(customers.single['id'], 'bc:c-1');
    await bulk.saveCustomerPrices('c-1', {'prod-1': 9000}, userId: 'owner-1');
    await bulk.saveCustomerPrices('c-1', {}, userId: 'owner-1');
    await bulk.saveCustomerPrices('c-1', {'prod-1': 9500}, userId: 'owner-1');
    final prices = await db.query('bulk_customer_prices',
        where: 'customer_id = ? AND deleted_at IS NULL', whereArgs: ['c-1']);
    expect(prices.single['id'], 'bcp:c-1:prod-1');
    expect(prices.single['price_minor_units'], 9500);
  });

  BulkOrder order({
    String id = 'bo-1',
    String customerId = 'c-1',
    int price = 12000,
    String lineId = 'line-1',
    String productId = 'prod-1',
  }) {
    final now = DateTime.now();
    return BulkOrder(
      id: id,
      customerId: customerId,
      storeId: 'store-1',
      createdBy: 'cashier-1',
      createdAt: now,
      updatedAt: now,
      lines: [
        BulkOrderLine(
          id: lineId,
          orderId: id,
          lineNo: 1,
          productId: productId,
          productNameSnapshot:
              productId == 'prod-1' ? 'Flour' : 'Sugar',
          quantityMilliunits: 2000,
          listPriceMinorUnits: price,
          unitPriceMinorUnits: price,
          workersPriceMinorUnits: 500,
          createdAt: now,
          updatedAt: now,
        ),
      ],
    );
  }

  test('cashier price is forced to the customer price; owner keeps override',
      () async {
    await bulk.saveCustomerPrices(
      'c-1',
      {'prod-1': 9000},
      userId: 'owner-1',
    );
    // Cashier sends 12000; the forced customer price 9000 wins.
    await bulk.save(order: order(price: 12000), userId: 'cashier-1');
    var o = await bulk.get('bo-1');
    expect(o.lines.single.unitPriceMinorUnits, 9000);

    // Owner override is kept.
    await bulk.save(
      order: order(id: 'bo-2', price: 7000, lineId: 'line-2'),
      userId: 'owner-1',
    );
    o = await bulk.get('bo-2');
    expect(o.lines.single.unitPriceMinorUnits, 7000);

    // No fixed price -> the product's selling price is used.
    await bulk.save(
      order: order(
        id: 'bo-3',
        price: 1,
        lineId: 'line-3',
        productId: 'prod-2',
      ),
      userId: 'cashier-1',
    );
    o = await bulk.get('bo-3');
    expect(o.lines.single.unitPriceMinorUnits, 8000);
  });

  test('customer not on the bulk-order list is refused', () async {
    await expectLater(
      bulk.save(
        order: order(customerId: 'c-2'),
        userId: 'cashier-1',
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('markPaidStep sets checked_at; release before Paid is refused',
      () async {
    await bulk.save(order: order(), userId: 'cashier-1');
    await expectLater(
      bulk.release('bo-1', userId: 'owner-1'),
      throwsA(isA<Exception>()),
    );
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    final paid = await bulk.get('bo-1');
    expect(paid.checkedAt, isNotNull);
    expect(paid.paidStepAt, isNotNull);
    expect(paid.lines.single.unitCostMm, 4000);
  });

  test('repayment clears the order remaining; take writes BULK_LOAD', () async {
    await bulk.save(order: order(price: 10000), userId: 'cashier-1');
    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    final paid = await bulk.get('bo-1');
    final owed = paid.balance; // items 20000 + workers 1000
    expect(owed, 21000);

    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'c-1',
      cashMinorUnits: owed,
      bankMinorUnits: 0,
      shiftId: 'shift-1',
      createdBy: 'owner-1',
      createdAt: DateTime.now(),
    );
    final remaining = await CustomerBalanceAlloc.remaining(
      credit,
      bulk,
      'c-1',
    );
    expect(remaining['bo-1'], 0);

    await bulk.markPaidStep('bo-1', userId: 'owner-1');
    await bulk.release('bo-1', userId: 'owner-1');
    await bulk.take(
      lineId: 'line-1',
      quantityMilliunits: 1000,
      userId: 'owner-1',
    );
    final entries = await db.query(
      'workers_pay_entries',
      where: "kind = 'BULK_LOAD'",
    );
    expect(entries, hasLength(1));
    expect((entries.single['amount_minor_units'] as num).toInt() > 0, isTrue);
  });
}

/// Uses the pooled-repayment allocation from pos_core (same as B3).
class CustomerBalanceAlloc {
  static Future<Map<String, int>> remaining(
    CreditRepository credit,
    BulkOrderRepository bulk,
    String customerId,
  ) async {
    final repayments = await credit.listRepayments(customerId: customerId);
    final orders = await bulk.list();
    final debts = <CreditDebt>[
      for (final o in orders)
        if (o.customerId == customerId &&
            o.checkedAt != null &&
            !o.isCancelled &&
            o.totals.itemsBalance + o.totals.workersBalance > 0)
          CreditDebt(
            id: o.id,
            kind: 'BULK',
            at: o.checkedAt!,
            amount: o.totals.itemsBalance + o.totals.workersBalance,
          ),
    ];
    return allocateCredit(
      debts: debts,
      pooled: [
        for (final r in repayments)
          CreditPayment(at: r.createdAt, amount: r.totalMinorUnits),
      ],
    );
  }
}
