import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteShiftRepository shifts;

  const ownerId = 'u-owner';

  Future<void> seedBase(DateTime openedAt) async {
    final stamp = openedAt.toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': stamp,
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
      'opened_at': stamp,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar 1kg',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe Kebede',
      'phone': '+251 911 111 111',
      'created_at': stamp,
    });
  }

  Sale cashSale(String id, String receipt, DateTime at, int total) => Sale(
    id: id,
    receiptNumber: receipt,
    cashierId: ownerId,
    deviceId: 'device-1',
    shiftId: 'shift-1',
    paymentMethod: 'CASH',
    subtotalMinorUnits: total,
    discountMinorUnits: 0,
    totalMinorUnits: total,
    amountPaidMinorUnits: total,
    changeMinorUnits: 0,
    createdAt: at,
    items: [
      SaleItem(
        id: 'item-$id',
        saleId: id,
        productId: 'prod-1',
        stockStoreId: 'store-1',
        productNameSnapshot: 'Sugar 1kg',
        unitPriceSnapshotMinorUnits: total,
        quantityText: '1',
        billingQuantityMilliunits: 1000,
        lineTotalMinorUnits: total,
      ),
    ],
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    shifts = SqfliteShiftRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  test('getRegisterDay splits void refunds, bulk cash and reconciles', () async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = today.subtract(const Duration(days: 1));
    await seedBase(yesterday);

    // Earlier-day credit sale of 50.00, repaid by the customer, then voided
    // today: the repayment beyond the surviving debt is refunded in cash.
    await sales.saveSale(
      Sale(
        id: 'old-sale',
        receiptNumber: 'REC-OLD',
        cashierId: ownerId,
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: 'cust-1',
        customerName: 'Abebe Kebede',
        paymentMethod: 'LOAN',
        subtotalMinorUnits: 5000,
        discountMinorUnits: 0,
        totalMinorUnits: 5000,
        amountPaidMinorUnits: 5000,
        changeMinorUnits: 0,
        createdAt: yesterday.add(const Duration(hours: 10)),
        items: [
          SaleItem(
            id: 'item-old-sale',
            saleId: 'old-sale',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar 1kg',
            unitPriceSnapshotMinorUnits: 5000,
            quantityText: '1',
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 5000,
          ),
        ],
      ),
    );
    await db.insert('credit_repayments', {
      'id': 'rep-old',
      'customer_id': 'cust-1',
      'cash_minor_units': 0,
      'bank_minor_units': 5000,
      'shift_id': 'shift-1',
      'created_by': ownerId,
      'created_at': yesterday.add(const Duration(hours: 12)).toIso8601String(),
    });
    await db.insert('cash_movements', {
      'id': 'cm-refund-float', 'shift_id': 'shift-1', 'user_id': ownerId,
      'type': 'DEPOSIT', 'amount_minor_units': 5000, 'reason': 'Cash in',
      'created_at': today.add(const Duration(hours: 8)).toIso8601String(),
    });
    await sales.voidSale(
      'old-sale',
      ownerId,
      'Customer changed mind',
      refund: RefundWay.cash,
    );

    // Today's cash sale of 100.00.
    await sales.saveSale(
      cashSale('new-sale', 'REC-NEW', today.add(const Duration(hours: 9)), 10000),
    );

    // Cash repayment of 20.00.
    await db.insert('credit_repayments', {
      'id': 'rep-1',
      'customer_id': 'cust-1',
      'cash_minor_units': 2000,
      'bank_minor_units': 0,
      'shift_id': 'shift-1',
      'created_by': ownerId,
      'created_at': today.add(const Duration(hours: 10)).toIso8601String(),
    });

    // Bulk order cash payment: items 1000 + workers 200.
    final bulkAt = today.add(const Duration(hours: 11)).toIso8601String();
    await db.insert('bulk_orders', {
      'id': 'bo-1',
      'customer_id': 'cust-1',
      'store_id': 'store-1',
      'status': 'OPEN',
      'created_by': ownerId,
      'created_at': bulkAt,
      'updated_at': bulkAt,
    });
    await db.insert('bulk_order_payments', {
      'id': 'bop-1',
      'order_id': 'bo-1',
      'kind': 'PAYMENT',
      'method': 'CASH',
      'amount_minor_units': 1200,
      'items_part_minor_units': 1000,
      'workers_part_minor_units': 200,
      'created_by': ownerId,
      'created_at': bulkAt,
    });

    // One cash in (30.00) and one cash out (7.00).
    await db.insert('cash_movements', {
      'id': 'cm-in',
      'shift_id': 'shift-1',
      'user_id': ownerId,
      'type': 'DEPOSIT',
      'amount_minor_units': 3000,
      'reason': 'Added float',
      'created_at': today.add(const Duration(hours: 12)).toIso8601String(),
    });
    await db.insert('cash_movements', {
      'id': 'cm-out',
      'shift_id': 'shift-1',
      'user_id': ownerId,
      'type': 'WITHDRAWAL',
      'amount_minor_units': 700,
      'reason': 'Cleaning',
      'created_at': today.add(const Duration(hours: 13)).toIso8601String(),
    });

    final day = await shifts.getRegisterDay(today, userId: ownerId);
    expect(day.day, today);
    expect(day.drawerStart, 0);
    expect(day.cashSales, 10000);
    expect(day.bankSales, 0);
    expect(day.creditRepaymentsCash, 2000);
    expect(day.voidRefundsCash, 5000);
    expect(day.creditsIn, 8000);
    expect(day.debitsOut, 700);
    expect(day.cashRefunds, 0);
    expect(day.cashPaymentChanges, 0);
    // The faktur payment is a note: the drawer does not count it.
    expect(day.drawerEnd, 14300);
    expect(day.reconciles, isTrue);
  });

  test('a sale at local 21:10 stays on its own day', () async {
    final day = DateTime(2026, 12, 15);
    await seedBase(day);
    await sales.saveSale(
      cashSale('late-sale', 'REC-LATE', DateTime(2026, 12, 15, 21, 10), 4000),
    );
    final days = await shifts.listRegisterDays(
      DateRange(
        start: DateTime(2026, 12, 15),
        end: DateTime(2026, 12, 16),
      ),
      userId: ownerId,
    );
    expect(days.map((d) => d.day).toList(), [DateTime(2026, 12, 15)]);
    expect(days.first.cashSales, 4000);
  });
}
