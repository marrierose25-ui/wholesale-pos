import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/credit/customer_balances.dart';

import '../../helpers/sale_fixtures.dart';

/// Round 5 C10 (M5): faktur debt belongs only to Faktur, never to Customers
/// credit. A credit repayment cannot pay down a faktur; the owner uses
/// payFaktur instead.
void main() {
  late Database db;
  late SqfliteCreditRepository credit;
  late SqfliteBulkOrderRepository bulkOrders;

  const ownerId = 'u-owner';

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': ownerId,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe Kebede',
      'phone': '+251 911 111 111',
      'created_at': now,
    });
    // Checked faktur: 10 units at 8,000 = 80,000 items,
    // plus 8,000 workers' price = 88,000 owed on the faktur.
    await db.insert('bulk_orders', {
      'id': 'bo-1',
      'order_no': 1,
      'customer_id': 'cust-1',
      'store_id': 'store-1',
      'status': 'OPEN',
      'created_by': ownerId,
      'created_at': now,
      'updated_at': now,
      'checked_at': now,
      'checked_by': ownerId,
    });
    await db.insert('bulk_order_lines', {
      'id': 'bol-1',
      'order_id': 'bo-1',
      'line_no': 1,
      'product_id': 'prod-1',
      'product_name_snapshot': 'Sugar',
      'unit_label': 'piece',
      'unit_factor_milliunits': 1000,
      'quantity_milliunits': 10000,
      'list_price_minor_units': 8000,
      'unit_price_minor_units': 8000,
      'workers_price_minor_units': 800,
      'cancelled_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    credit = SqfliteCreditRepository(db);
    bulkOrders = SqfliteBulkOrderRepository(db);
    final city = await bulkOrders.saveCity(name: 'Jigjiga', userId: ownerId);
    await bulkOrders.addBulkCustomer('cust-1',
        cityId: city.id, userId: ownerId);
  });

  tearDown(() async {
    await db.close();
  });

  test('faktur debt is not customer credit; payFaktur clears it', () async {
    expect(await credit.customerDebtMinorUnits('cust-1'), 0);
    expect((await bulkOrders.listBulkCustomers()).single.owed, 88000);

    final balances = CustomerBalances(
      credit: credit,
      bulkOrders: bulkOrders,
      userId: ownerId,
    );
    final remaining = await balances.remainingByDocument('cust-1');
    expect(remaining['bo-1'], isNull);

    // Paying the faktur through Faktur clears its balance.
    await bulkOrders.pay(
      orderId: 'bo-1',
      cashMinorUnits: 88000,
      bankMinorUnits: 0,
      userId: ownerId,
    );
    expect((await bulkOrders.get('bo-1')).balance, 0);
    expect((await bulkOrders.listBulkCustomers()).single.owed, 0);
  });
}
