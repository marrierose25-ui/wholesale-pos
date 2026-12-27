import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Dashboard revenue/count/cash/trend and product summary
/// include faktur items exactly once (workers' price is never revenue).
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteReportingRepository reporting;
  final now = DateTime.now().toIso8601String();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    reporting = SqfliteReportingRepository(db);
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
    await user('worker-1', 'CASHIER', permissions: ['bulk_orders']);
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
    });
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
      'id': 'p-sugar',
      'name': 'Sugar',
      'code': 'SG',
      'unit': 'piece',
      'selling_price_minor_units': 1000,
      'avg_cost_mm': 500,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'p-flour',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 5000,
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
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'c-1',
      'added_by': 'owner-1',
      'created_at': now,
      'updated_at': now,
    });
    for (final p in ['p-sugar', 'p-flour']) {
      await db.insert('store_inventory', {
        'id': 'stock-$p',
        'store_id': 'store-1',
        'product_id': p,
        'on_hand_milliunits': 100000,
        'reorder_milliunits': 0,
        'created_at': now,
        'updated_at': now,
      });
    }
  });

  tearDown(() async => db.close());

  test('dashboard and product summary include faktur once', () async {
    final nowDt = DateTime.now();
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'R-1',
        cashierId: 'owner-1',
        deviceId: 'd-1',
        shiftId: 'shift-1',
        subtotalMinorUnits: 1000,
        discountMinorUnits: 0,
        totalMinorUnits: 1000,
        amountPaidMinorUnits: 1000,
        changeMinorUnits: 0,
        createdAt: nowDt,
        items: [
          SaleItem(
            id: 'si-1',
            saleId: 'sale-1',
            productId: 'p-sugar',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar',
            unitPriceSnapshotMinorUnits: 1000,
            quantityText: '1 piece',
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 1000,
            takeNowBillingMilliunits: 1000,
          ),
        ],
        payments: [
          SalePayment(
            id: 'pay-1',
            saleId: 'sale-1',
            method: 'CASH',
            amountMinorUnits: 1000,
            createdAt: nowDt,
          ),
        ],
      ),
    );

    await bulk.save(
      order: BulkOrder(
        id: 'bo-1',
        customerId: 'c-1',
        storeId: 'store-1',
        createdBy: 'worker-1',
        createdAt: nowDt,
        updatedAt: nowDt,
        lines: [
          BulkOrderLine(
            id: 'line-1',
            orderId: 'bo-1',
            lineNo: 1,
            productId: 'p-flour',
            productNameSnapshot: 'Flour',
            unitFactorMilliunits: 1000,
            quantityMilliunits: 1000,
            listPriceMinorUnits: 5000,
            unitPriceMinorUnits: 5000,
            workersPriceMinorUnits: 200,
            createdAt: nowDt,
            updatedAt: nowDt,
          ),
        ],
      ),
      userId: 'worker-1',
    );
    await bulk.payFaktur(orderId: 'bo-1',
      cashMinor: 5200,
      bankMinor: 0,
      userId: 'owner-1',
      full: false,
    );

    final range = DateRange(
      start: DateTime(nowDt.year, nowDt.month, nowDt.day),
      end: DateTime(nowDt.year, nowDt.month, nowDt.day + 1),
    );
    final stats = await reporting.getDashboardStats(
      userId: 'owner-1',
      period: range,
    );
    expect(stats['revenue'], 6000);
    expect(stats['sales_count'], 2);
    // The faktur's 5,200 is a note: collected cash matches the Register.
    expect(stats['cash_revenue'], 1000);

    final trend = await reporting.getRevenueTrend(range, userId: 'owner-1');
    final total = trend.fold<int>(
      0,
      (s, r) => s + (r['total'] as num).toInt(),
    );
    expect(total, 6000);

    final summary = await reporting.getProductSalesSummary(
      userId: 'owner-1',
      period: range,
    );
    final names = {
      for (final r in summary) r['product_name_snapshot'] as String,
    };
    expect(names, containsAll(['Sugar', 'Flour']));
  });
}
