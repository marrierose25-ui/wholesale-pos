import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/sale_fixtures.dart';

/// Round 5 C10 (M5): faktur debt lives only in Faktur, never in Customers
/// credit / "Owes" / credit rounds / credit repayments.
void main() {
  late Database db;
  late SqfliteCreditRepository credit;
  late SqfliteBulkOrderRepository bulk;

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
      'created_at': now,
    });
    credit = SqfliteCreditRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    final city = await bulk.saveCity(name: 'Jigjiga', userId: ownerId);
    await bulk.addBulkCustomer('cust-1', cityId: city.id, userId: ownerId);

    // A credit sale of 20,000.
    await SqfliteSaleRepository(db).saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'R-00001',
        cashierId: ownerId,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: 'cust-1',
        paymentMethod: 'LOAN',
        subtotalMinorUnits: 20000,
        discountMinorUnits: 0,
        totalMinorUnits: 20000,
        amountPaidMinorUnits: 20000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          sellableSaleItem(
            id: 'sale-item-1',
            saleId: 'sale-1',
            unitPriceMinorUnits: 20000,
          ),
        ],
        payments: [
          SalePayment(
            id: 'pay-sale-1-LOAN',
            saleId: 'sale-1',
            method: 'LOAN',
            amountMinorUnits: 20000,
            createdAt: DateTime.now(),
          ),
        ],
      ),
    );

    // An unpaid faktur of 100,000 (10 units × 10,000, no workers' price).
    await bulk.save(
      order: BulkOrder(
        id: 'f-1',
        customerId: 'cust-1',
        storeId: 'store-1',
        createdBy: ownerId,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
        lines: [
          BulkOrderLine(
            id: 'line-1',
            orderId: 'f-1',
            lineNo: 1,
            productId: 'prod-1',
            productNameSnapshot: 'Sugar',
            unitLabel: 'piece',
            unitFactorMilliunits: 1000,
            quantityMilliunits: 10000,
            listPriceMinorUnits: 10000,
            unitPriceMinorUnits: 10000,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        ],
      ),
      userId: ownerId,
    );
  });

  tearDown(() async => db.close());

  test('faktur debt is separate from Customers credit', () async {
    expect(await credit.customerOutstandingMinorUnits('cust-1'), 20000);
    final customers = await bulk.listBulkCustomers();
    expect(customers.single.owed, 100000);
    expect(customers.single.openOrders, 1);

    // Repaying the credit sale leaves the faktur balance untouched.
    await credit.recordRepayment(
      id: 'rep-1',
      customerId: 'cust-1',
      cashMinorUnits: 20000,
      bankMinorUnits: 0,
      shiftId: 'shift-1',
      createdBy: ownerId,
      createdAt: DateTime.now(),
    );
    expect(await credit.customerOutstandingMinorUnits('cust-1'), 0);
    expect((await bulk.get('f-1')).balance, 100000);
    expect((await bulk.listBulkCustomers()).single.owed, 100000);

    // Deleting the customer is refused while they owe on a faktur.
    await expectLater(
      credit.deleteCustomer('cust-1', actorUserId: ownerId),
      throwsA(isA<Exception>()),
    );
  });
}
