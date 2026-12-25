import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SaleRepository sales;
  late CreditRepository credit;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    credit = SqfliteCreditRepository(db);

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

  Future<PosCustomer> addCustomer(String id, String name) async {
    final customer = PosCustomer(
      id: id,
      name: name,
      phone: '0911',
      createdAt: DateTime.now(),
    );
    await credit.saveCustomer(customer);
    return customer;
  }

  Future<void> postSale({
    required String id,
    required String receipt,
    required String? customerId,
    required String method,
    required int amountPaid,
    int total = 5000,
    List<SalePayment> payments = const [],
  }) async {
    await sales.saveSale(
      Sale(
        id: id,
        receiptNumber: receipt,
        cashierId: 'user-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: customerId,
        paymentMethod: method,
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        amountPaidMinorUnits: amountPaid,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          sellableSaleItem(
            id: 'item-$id',
            saleId: id,
            unitPriceMinorUnits: total,
          ),
        ],
        payments: payments,
      ),
    );
  }

  test('customer directory lists active customers alphabetically',
      () async {
    await addCustomer('c-2', 'Biniam');
    await addCustomer('c-1', 'Almaz');
    final list = await credit.listCustomers();
    expect(list.map((c) => c.name), ['Almaz', 'Berari', 'Biniam', 'Home/Giveaway']);
    expect(list.first.phone, '0911');
  });


  test('a loan customer can be deleted while the sale remains', () async {
    await addCustomer('c-1', 'Almaz');
    await postSale(id: 's-1', receipt: 'R-1', customerId: 'c-1',
      method: 'LOAN', amountPaid: 10000, total: 10000);
    final salesRows = await db.query('sales', where: 'id = ?', whereArgs: ['s-1']);
    expect(salesRows.single['total_minor_units'], 10000);
    await credit.deleteCustomer('c-1', actorUserId: 'user-1');
    expect((await credit.listCustomers()).where((c) => c.id == 'c-1'), isEmpty);
    expect((await db.query('sales', where: 'id = ?', whereArgs: ['s-1'])).length, 1);
  });
}
