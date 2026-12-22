import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/form_kit.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';

import '../../helpers/sale_fixtures.dart';

/// Round 5 C11: fakturs appear in Sales history as their own cards and count
/// in the summary.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteCreditRepository credit;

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
    sales = SqfliteSaleRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    credit = SqfliteCreditRepository(db);
    final city = await bulk.saveCity(name: 'Jigjiga', userId: ownerId);
    await bulk.addBulkCustomer('cust-1', cityId: city.id, userId: ownerId);
  });

  tearDown(() async => db.close());

  test('sale + faktur on the same day -> 2 entries, Faktur filter, summary',
      () async {
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'R-00001',
        cashierId: ownerId,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: 'cust-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 5000,
        discountMinorUnits: 0,
        totalMinorUnits: 5000,
        amountPaidMinorUnits: 5000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          sellableSaleItem(
            id: 'sale-item-1',
            saleId: 'sale-1',
            unitPriceMinorUnits: 5000,
          ),
        ],
        payments: [
          SalePayment(
            id: 'pay-sale-1-CASH',
            saleId: 'sale-1',
            method: 'CASH',
            amountMinorUnits: 5000,
            createdAt: DateTime.now(),
          ),
        ],
      ),
    );

    // Faktur: 10 units × 10,000 + 10 × 500 workers' price = 105,000.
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
            workersPriceMinorUnits: 500,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        ],
      ),
      userId: ownerId,
    );

    final source = SaleHistorySource(
      SaleScreensDeps(
        sales: sales,
        currentUser: User(
          id: ownerId,
          username: 'owner',
          passwordHash: 'x',
          salt: 'y',
          role: 'OWNER',
        ),
        credit: credit,
        bulkOrders: bulk,
      ),
    );
    final now = DateTime.now();
    final range = DateRange(
      start: DateTime(now.year, now.month, now.day),
      end: DateTime(now.year, now.month, now.day + 1),
    );
    final entries = await source.load(range);
    expect(entries, hasLength(2));

    final faktur = entries.firstWhere((e) => e.id == 'f-1' || e.id == 'faktur:f-1');
    expect(faktur.filterKeys, contains('faktur'));
    expect(faktur.chips.map((c) => c.text), contains('Faktur'));
    expect(faktur.docNo, 'F-00001');
    expect(faktur.lines.map((l) => l.label), contains("Workers' price"));
    expect(faktur.totalMinor, 105000);

    final fakturOnly = entries.where((e) => e.filterKeys.contains('faktur'));
    expect(fakturOnly, hasLength(1));

    final summary = source.summarize(entries);
    expect(summary.items[0].label, '2 sales');
    expect(summary.items[1].valueText, formatMoney(5000 + 105000));
  });
}
