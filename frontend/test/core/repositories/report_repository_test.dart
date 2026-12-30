import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SaleRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteSaleRepository(db);

    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'test_cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'created_at': DateTime.now().toIso8601String(),
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'cashier-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': DateTime.now().toIso8601String(),
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': DateTime.now().toIso8601String(),
    });
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> seedSale({
    required String id,
    required int totalMinorUnits,
    required DateTime createdAt,
    String product = 'Sugar',
    String paymentMethod = 'CASH',
    String? customerId,
  }) async {
    await repository.saveSale(
      Sale(
        id: id,
        receiptNumber: 'REC-$id',
        cashierId: 'cashier-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: customerId,
        paymentMethod: paymentMethod,
        subtotalMinorUnits: totalMinorUnits,
        discountMinorUnits: 0,
        totalMinorUnits: totalMinorUnits,
        amountPaidMinorUnits: totalMinorUnits,
        changeMinorUnits: 0,
        createdAt: createdAt,
        items: [
          sellableSaleItem(
            id: 'item-$id',
            saleId: id,
            productName: product,
            unitPriceMinorUnits: totalMinorUnits,
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: totalMinorUnits,
          ),
        ],
      ),
    );
  }

  test('Dashboard stats split revenue by payment method', () async {
    await seedSale(
      id: 'sale-1',
      totalMinorUnits: 5000,
      createdAt: DateTime.now(),
    );
    await seedSale(
      id: 'sale-2',
      totalMinorUnits: 3000,
      createdAt: DateTime.now(),
      paymentMethod: 'BANK',
    );

    final stats = await repository.getDashboardStats();
    expect(stats['revenue'], 8000);
    expect(stats['sales_count'], 2);
    expect(stats['cash_revenue'], 5000);
    expect(stats['bank_revenue'], 3000);
    expect(stats['average_sale'], 4000);
  });

  test(
    'A loan sale is recorded and included in revenue',
    () async {
      await seedSale(
        id: 'sale-cash',
        totalMinorUnits: 5000,
        createdAt: DateTime.now(),
      );
      await seedSale(
        id: 'sale-loan',
        totalMinorUnits: 4000,
        createdAt: DateTime.now(),
        paymentMethod: 'LOAN',
        product: 'Flour',
        customerId: 'cust-1',
      );

      // The loan is a real, retrievable sale.
      final sales = await repository.getSales();
      expect(sales.map((s) => s.id), contains('sale-loan'));

      final stats = await repository.getDashboardStats();
      // Revenue counts the sale day including credit.
      expect(stats['revenue'], 9000);
      expect(stats['cash_revenue'], 5000);
      expect(stats['bank_revenue'], 0);
      // The loan is still a completed sale, so the dashboard counts it.
      expect(stats['sales_count'], 2);

      // The trend includes credit. A14 so do the top items.
      final trend = await repository.getRevenueTrend(DateRange.today());
      final dayTotal = trend.fold<int>(0, (a, r) => a + (r['total'] as int));
      expect(dayTotal, 9000);
      final products = await repository.getProductSalesSummary(
        period: DateRange.today(),
      );
      final productRevenue = products.fold<int>(
        0,
        (a, r) => a + (r['total_revenue'] as int),
      );
      expect(productRevenue, 9000);
      expect(
        products.map((r) => r['product_name_snapshot']),
        contains('Flour'),
      );
    },
  );

  test('Dashboard periods exclude older sales by date filtering', () async {
    // Two days ago is outside today, yesterday, and (when today is Monday)
    // this week — but inside all time.
    final old = DateTime.now().subtract(const Duration(days: 2));
    await seedSale(id: 'sale-old', totalMinorUnits: 5000, createdAt: old);
    await seedSale(
      id: 'sale-new',
      totalMinorUnits: 3000,
      createdAt: DateTime.now(),
    );

    final today = await repository.getDashboardStats(period: DateRange.today());
    expect(today['revenue'], 3000);
    expect(today['sales_count'], 1);

    final yesterday = await repository.getDashboardStats(
      period: DateRange.yesterday(),
    );
    expect(yesterday['revenue'], 0);

    final yesterdayCustom = await repository.getDashboardStats(
      period: DateRange.custom(
        DateTime.now().subtract(const Duration(days: 2)),
        DateTime.now(),
      ),
    );
    expect(yesterdayCustom['revenue'], 8000);

    final allTime = await repository.getDashboardStats(
      period: DateRange.allTime(),
    );
    expect(allTime['revenue'], 8000);
  });

  test(
    'Product summary sums milliunit quantities and filters by period',
    () async {
      final old = DateTime.now().subtract(const Duration(days: 2));
      await seedSale(
        id: 'p-old',
        totalMinorUnits: 1000,
        createdAt: old,
        product: 'Sugar',
      );
      await seedSale(
        id: 'p-1',
        totalMinorUnits: 5000,
        createdAt: DateTime.now(),
        product: 'Sugar',
      );
      await seedSale(
        id: 'p-2',
        totalMinorUnits: 3000,
        createdAt: DateTime.now(),
        product: 'Sugar',
      );

      final todaySummary = await repository.getProductSalesSummary(
        period: DateRange.today(),
      );
      expect(todaySummary.length, 1);
      expect(todaySummary.first['product_name_snapshot'], 'Sugar');
      expect(todaySummary.first['total_qty_milliunits'], 2000);
      expect(todaySummary.first['line_count'], 2);
      expect(todaySummary.first['total_revenue'], 8000);

      final allSummary = await repository.getProductSalesSummary();
      expect(allSummary.first['total_qty_milliunits'], 3000);
      expect(allSummary.first['line_count'], 3);
      expect(allSummary.first['total_revenue'], 9000);
    },
  );

  test('Historical manual-amount lines report no numeric quantity', () async {
    // Manual lines can no longer be written, but rows recorded before the
    // inventory-only rule still have to read and report correctly. Insert the
    // historical pair directly — saveSale would (correctly) reject it now.
    final now = DateTime.now().toIso8601String();
    await db.insert('sales', {
      'id': 'sale-manual',
      'receipt_number': 'REC-MANUAL',
      'cashier_id': 'cashier-1',
      'device_id': 'device-1',
      'shift_id': 'shift-1',
      'payment_method': 'CASH',
      'subtotal_minor_units': 2500,
      'discount_minor_units': 0,
      'total_minor_units': 2500,
      'amount_paid_minor_units': 2500,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });
    await db.insert('sale_items', {
      'id': 'item-manual',
      'sale_id': 'sale-manual',
      'product_id': 'MANUAL',
      'product_name_snapshot': 'Mixed Boxes',
      'unit_price_snapshot_minor_units': 2500,
      'quantity_text': '2 boxes and 1 piece',
      'billing_quantity_milliunits': null,
      'line_discount_minor_units': 0,
      'line_total_minor_units': 2500,
    });

    final summary = await repository.getProductSalesSummary();
    expect(summary.single['product_name_snapshot'], 'Mixed Boxes');
    expect(summary.single['total_qty_milliunits'], 0);
    expect(summary.single['line_count'], 1);
    expect(summary.single['total_revenue'], 2500);
  });

  test('Cashier performance reports sales counts and revenue', () async {
    await seedSale(id: 'c-1', totalMinorUnits: 5000, createdAt: DateTime.now());
    await seedSale(id: 'c-2', totalMinorUnits: 3000, createdAt: DateTime.now());

    final performance = await repository.getCashierPerformance();
    expect(performance.length, 1);
    expect(performance.first['username'], 'test_cashier');
    expect(performance.first['total_sales'], 2);
    expect(performance.first['total_revenue'], 8000);
  });

  test('Cashier performance includes loan revenue', () async {
    await seedSale(id: 'cash', totalMinorUnits: 30000, createdAt: DateTime.now());
    await seedSale(id: 'loan', totalMinorUnits: 50000, createdAt: DateTime.now(),
        paymentMethod: 'LOAN', customerId: 'cust-1');
    final performance = await repository.getCashierPerformance();
    expect(performance.single['total_sales'], 2);
    expect(performance.single['total_revenue'], 80000);
  });

  test('Cashier totals include checked fakturs and subtract refunds', () async {
    final now = DateTime.now();
    final stamp = now.toIso8601String();
    await seedSale(id: 'loan', totalMinorUnits: 50000, createdAt: now,
        paymentMethod: 'LOAN', customerId: 'cust-1');
    await seedSale(id: 'cash', totalMinorUnits: 30000, createdAt: now);
    await seedSale(id: 'mixed', totalMinorUnits: 40000, createdAt: now);
    await db.insert('sale_pickups', {
      'id': 'refund', 'sale_id': 'mixed', 'sale_item_id': 'item-mixed',
      'kind': 'CANCEL', 'quantity_milliunits': 250,
      'refund_minor_units': 10000, 'created_by': 'cashier-1', 'created_at': stamp,
    });
    await seedSale(id: 'void', totalMinorUnits: 20000, createdAt: now);
    await db.update('sales', {'status': 'VOIDED'}, where: 'id = ?', whereArgs: ['void']);
    await db.insert('bulk_orders', {
      'id': 'faktur', 'customer_id': 'cust-1', 'store_id': 'store-1',
      'created_by': 'cashier-1', 'created_at': stamp, 'updated_at': stamp,
      'checked_at': stamp,
    });
    await db.insert('bulk_order_lines', {
      'id': 'faktur-line', 'order_id': 'faktur', 'line_no': 1,
      'product_id': 'prod-1', 'product_name_snapshot': 'Sugar',
      'unit_factor_milliunits': 1000, 'quantity_milliunits': 1000,
      'list_price_minor_units': 100000, 'unit_price_minor_units': 100000,
      'created_at': stamp, 'updated_at': stamp,
    });
    final rows = await repository.getCashierPerformance();
    expect(rows.single['total_sales'], 4);
    expect(rows.single['total_revenue'], 210000);
  });
}
