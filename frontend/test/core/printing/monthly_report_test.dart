import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:wholesale_pos_app/core/printing/monthly_report_loader.dart';
import 'package:wholesale_pos_app/core/printing/templates/monthly_report_print.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final owner = User(
    id: 'u-owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  test('fixture month totals equal reporting profitSummary for that month',
      () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    final monthStart = DateTime(now.year, now.month, 1);
    final nextMonthStart = DateTime(now.year, now.month + 1, 1);

    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': nowIso,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': nowIso,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar 1kg',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    await db.update(
      'products',
      {'avg_cost_mm': 5000000},
      where: 'id = ?',
      whereArgs: ['prod-1'],
    );
    await db.update(
      'settings',
      {'value': '2020-01-01T00:00:00.000'},
      where: 'key = ?',
      whereArgs: ['profit_tracking_started_at'],
    );
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe Kebede',
      'phone': '+251 911 111 111',
      'created_at': nowIso,
    });

    final sales = SqfliteSaleRepository(db);
    await sales.saveSale(
      Sale(
        id: 'sale-cash',
        receiptNumber: 'REC-1',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 20000,
        discountMinorUnits: 0,
        totalMinorUnits: 20000,
        amountPaidMinorUnits: 20000,
        changeMinorUnits: 0,
        createdAt: now,
        items: [
          sellableSaleItem(
            id: 'item-1',
            saleId: 'sale-cash',
            productId: 'prod-1',
            productName: 'Sugar 1kg',
            unitPriceMinorUnits: 10000,
            billingQuantityMilliunits: 2000,
            lineTotalMinorUnits: 20000,
          ),
        ],
      ),
    );
    await sales.saveSale(
      Sale(
        id: 'sale-loan',
        receiptNumber: 'REC-2',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerName: 'Abebe Kebede',
        customerId: 'cust-1',
        paymentMethod: 'LOAN',
        subtotalMinorUnits: 10000,
        discountMinorUnits: 0,
        totalMinorUnits: 10000,
        amountPaidMinorUnits: 10000,
        changeMinorUnits: 0,
        createdAt: now,
        payments: [
          SalePayment(
            id: 'pay-1',
            saleId: 'sale-loan',
            method: 'LOAN',
            amountMinorUnits: 10000,
            createdAt: now,
          ),
        ],
        items: [
          sellableSaleItem(
            id: 'item-2',
            saleId: 'sale-loan',
            productId: 'prod-1',
            productName: 'Sugar 1kg',
            unitPriceMinorUnits: 10000,
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 10000,
          ),
        ],
      ),
    );

    final credit = SqfliteCreditRepository(db);
    await insertLegacyRepayment(db,
      id: 'rep-1',
      customerId: 'cust-1',
      cashMinorUnits: 5000,
      bankMinorUnits: 0,
      shiftId: 'shift-1',
      createdBy: 'u-owner',
      createdAt: now,
    );
    final directPurchases = SqfliteDirectPurchaseRepository(db);
    await directPurchases.createPurchase(
      storeId: 'store-1',
      paymentMethod: 'CASH',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'prod-1',
          quantityMilliunits: 5000,
          unitCostMinorUnits: 4000,
        ),
      ],
      userId: 'u-owner',
    );
    final stockOps = SqfliteStockOperationsRepository(db);
    await stockOps.postAdjustment(
      storeId: 'store-1',
      productId: 'prod-1',
      deltaMilliunits: -1000,
      reason: 'Damaged',
      userId: 'u-owner',
    );
    final bulk = SqfliteBulkOrderRepository(db);
    // Bulk orders need a customer on the bulk-order list.
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'cust-1',
      'added_by': 'u-owner',
      'created_at': nowIso,
      'updated_at': nowIso,
    });
    await bulk.save(
      order: BulkOrder(
        id: 'bo-1',
        customerId: 'cust-1',
        storeId: 'store-1',
        createdBy: 'u-owner',
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'bol-1',
            orderId: 'bo-1',
            lineNo: 1,
            productId: 'prod-1',
            productNameSnapshot: 'Sugar 1kg',
            quantityMilliunits: 5000,
            listPriceMinorUnits: 12000,
            unitPriceMinorUnits: 10000,
            workersPriceMinorUnits: 500,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: 'u-owner',
    );

    // 100 cash and 200 bank of the 500 for the goods; 200 still owed.
    await bulk.payFaktur(
      orderId: 'bo-1',
      cashMinor: 10000,
      bankMinor: 20000,
      full: false,
      userId: 'u-owner',
    );

    final reporting = SqfliteReportingRepository(db);
    final model = await loadMonthlyReport(
      month: monthStart,
      currentUser: owner,
      reporting: reporting,
      saleRepository: sales,
      credit: credit,
      directPurchases: directPurchases,
      inventory: SqfliteInventoryRepository(db),
      stockOperations: stockOps,
      bulkOrders: bulk,
      shiftRepository: SqfliteShiftRepository(db),
      now: now,
    );
    final summary = await reporting.profitSummary(
      from: monthStart,
      to: nextMonthStart,
      userId: owner.id,
    );

    expect(model.summary.revenueMinor, summary.revenueMinor);
    expect(model.summary.salesCount, summary.salesCount);
    expect(model.summary.grossProfitMinor, summary.grossProfitMinor);
    expect(model.summary.stockLossMinor, summary.stockLossMinor);
    expect(model.summary.netProfitMinor, summary.netProfitMinor);
    expect(model.summary.marginBasisPoints, summary.marginBasisPoints);

    // Normal sales by payment, then the fakturs: nothing left out.
    expect(model.summary.cashMinor, 20000);
    expect(model.summary.bankMinor, 0);
    expect(model.summary.creditMinor, 10000);
    expect(
      model.summary.cashMinor +
          model.summary.bankMinor +
          model.summary.creditMinor +
          model.summary.bulkOrdersItemsTotalMinorUnits,
      model.summary.revenueMinor,
    );
    expect(model.summary.purchasesTotalMinorUnits, 20000);
    expect(model.summary.bulkOrdersCount, 1);
    expect(model.summary.bulkOrdersItemsTotalMinorUnits, 50000);
    expect(model.summary.bulkOrdersWorkersPaidMinorUnits, 0);
    expect(model.salesByDay, isNotEmpty);
    expect(model.topByRevenue, isNotEmpty);
    expect(model.topByProfit, isNotEmpty);
    expect(model.purchasesByItem, isNotEmpty);
    expect(model.inventoryAtMonthEnd, isNotEmpty);
    expect(model.stockLosses, isNotEmpty);
    expect(model.bulkOrders, isNotEmpty);
    expect(model.shifts, isNotEmpty);

    final doc = await buildMonthlyReportPrint(model: model);
    expect(await doc.save(), isNotEmpty);
  });

  test('an empty month builds with No data sections', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    final now = DateTime.now();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now.toIso8601String(),
    });
    final model = await loadMonthlyReport(
      month: DateTime(2020, 1, 1),
      currentUser: owner,
      reporting: SqfliteReportingRepository(db),
      saleRepository: SqfliteSaleRepository(db),
      credit: SqfliteCreditRepository(db),
      directPurchases: SqfliteDirectPurchaseRepository(db),
      inventory: SqfliteInventoryRepository(db),
      stockOperations: SqfliteStockOperationsRepository(db),
      bulkOrders: SqfliteBulkOrderRepository(db),
      shiftRepository: SqfliteShiftRepository(db),
      now: now,
    );
    expect(model.summary.revenueMinor, 0);
    expect(model.summary.salesCount, 0);
    expect(model.salesByDay, isEmpty);
    expect(model.topByRevenue, isEmpty);
    expect(model.topByProfit, isEmpty);
    expect(model.purchasesByItem, isEmpty);
    expect(model.inventoryAtMonthEnd, isEmpty);
    expect(model.stockLosses, isEmpty);
    expect(model.bulkOrders, isEmpty);
    expect(model.shifts, isEmpty);

    final sections = buildMonthlyReportSections(model);
    expect(sections.first.heading, 'Summary');
    for (final section in sections.skip(1)) {
      expect(
        section.table!.rows,
        isEmpty,
        reason: '${section.heading} should be empty (prints No data)',
      );
    }
    final doc = await buildMonthlyReportPrint(model: model);
    expect(doc.document.pdfPageList.pages.length, greaterThanOrEqualTo(1));
    expect(await doc.save(), isNotEmpty);
  });
}
