import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import 'print_document.dart';
import 'templates/monthly_report_print.dart';

String _money(int? minorUnits) =>
    minorUnits == null ? '—' : MoneyUtils.formatBr(minorUnits);

String _qty(int milliunits) => MoneyUtils.milliunitsToString(milliunits);

String _shortDate(DateTime d) =>
    '${d.day.toString().padLeft(2, '0')}/'
    '${d.month.toString().padLeft(2, '0')}/'
    '${(d.year % 100).toString().padLeft(2, '0')}';

/// Builds the monthly report model from the reporting, sales, credit, bulk
/// order, purchase, inventory and shift contracts. No SQL lives here.
Future<MonthlyReportModel> loadMonthlyReport({
  required DateTime month,
  required User currentUser,
  ReportingRepository? reporting,
  required SaleRepository saleRepository,
  CreditRepository? credit,
  DirectPurchaseRepository? directPurchases,
  InventoryRepository? inventory,
  StockOperationsRepository? stockOperations,
  BulkOrderRepository? bulkOrders,
  ShiftRepository? shiftRepository,
  DateTime? now,
}) async {
  final monthStart = DateTime(month.year, month.month, 1);
  final nextMonthStart = DateTime(month.year, month.month + 1, 1);
  final generatedAt = now ?? DateTime.now();
  final userId = currentUser.id;

  ProfitSummary? profit;
  List<DailyProfit> days = const [];
  List<ItemProfit> topRevenue = const [];
  List<ItemProfit> topProfit = const [];
  List<StockLossRow> losses = const [];
  var inventoryValueMinor = 0;
  if (reporting != null) {
    try {
      profit = await reporting.profitSummary(
        from: monthStart,
        to: nextMonthStart,
        userId: userId,
      );
    } catch (_) {
      profit = null;
    }
    try {
      days = await reporting.profitByDay(
        from: monthStart,
        to: nextMonthStart,
        userId: userId,
      );
    } catch (_) {
      days = const [];
    }
    try {
      topRevenue = await reporting.itemProfit(
        from: monthStart,
        to: nextMonthStart,
        limit: 20,
        sort: ItemProfitSort.revenue,
        userId: userId,
      );
    } catch (_) {
      topRevenue = const [];
    }
    try {
      topProfit = await reporting.itemProfit(
        from: monthStart,
        to: nextMonthStart,
        limit: 20,
        sort: ItemProfitSort.profit,
        userId: userId,
      );
    } catch (_) {
      topProfit = const [];
    }
    try {
      losses = await reporting.stockLosses(
        from: monthStart,
        to: nextMonthStart,
        userId: userId,
      );
    } catch (_) {
      losses = const [];
    }
    try {
      inventoryValueMinor =
          (await reporting.inventoryValue(userId: userId)).totalValueMinor;
    } catch (_) {
      inventoryValueMinor = 0;
    }
  }

  // Completed sales in the month, for the cash / bank / credit split.
  var cashMinor = 0;
  var bankMinor = 0;
  var creditMinor = 0;
  try {
    final sales = await saleRepository.getSales(
      userId: userId,
      period: DateRange(start: monthStart, end: nextMonthStart),
      status: 'COMPLETED',
    );
    for (final sale in sales) {
      if (sale.payments.isNotEmpty) {
        for (final payment in sale.payments) {
          switch (payment.method) {
            case 'CASH':
              cashMinor += payment.amountMinorUnits;
            case 'BANK':
              bankMinor += payment.amountMinorUnits;
            case 'LOAN':
              creditMinor += payment.amountMinorUnits;
          }
        }
      } else {
        switch (sale.paymentMethod) {
          case 'CASH':
            cashMinor += sale.totalMinorUnits;
          case 'BANK':
            bankMinor += sale.totalMinorUnits;
          case 'LOAN':
            creditMinor += sale.totalMinorUnits;
        }
      }
    }
  } catch (_) {
    // A failed sales read leaves the split at zero.
  }

  // Purchases by item from direct purchases in the month.
  final purchaseByProduct = <String, _Agg>{};
  var purchasesTotal = 0;
  if (directPurchases != null) {
    try {
      const pageSize = 200;
      var offset = 0;
      var done = false;
      while (!done && offset < 10000) {
        final page = await directPurchases.getPurchases(
          limit: pageSize,
          offset: offset,
        );
        if (page.isEmpty) break;
        offset += page.length;
        for (final purchase in page) {
          final at = purchase.purchasedAt;
          if (at.isBefore(monthStart) || !at.isBefore(nextMonthStart)) {
            continue;
          }
          final lines = purchase.lines.isNotEmpty
              ? purchase.lines
              : await directPurchases.getPurchaseLines(purchase.id);
          for (final line in lines) {
            final qty = CostMath.smallestQtyMilli(
              billingQtyMilli: line.quantityMilliunits,
              unitFactorMilli: line.unitFactorMilliunits,
            );
            final amount = line.lineTotalMinorUnits;
            purchasesTotal += amount;
            final agg = purchaseByProduct.putIfAbsent(
              line.productId,
              () => _Agg(line.productName),
            );
            agg.qty += qty;
            agg.amount += amount;
          }
        }
        done = page.length < pageSize;
      }
    } catch (_) {
      // A failed purchase read leaves the section empty.
    }
  }
  final purchasesByItem = [
    for (final agg in (purchaseByProduct.values.toList()
      ..sort((a, b) => b.amount.compareTo(a.amount))))
      MonthlyPurchaseRow(
        item: agg.name,
        qty: _qty(agg.qty),
        amount: MoneyUtils.formatBr(agg.amount),
      ),
  ];

  // Inventory at month end: current on-hand minus net movements after the
  // month's end, valued at the current average cost.
  final inventoryRows = <MonthlyInventoryRow>[];
  if (inventory != null) {
    try {
      final items = await inventory.getInventory();
      final deltaAfter = <String, int>{};
      if (stockOperations != null) {
        const pageSize = 200;
        var offset = 0;
        var done = false;
        while (!done && offset < 20000) {
          final page = await stockOperations.getMovements(
            from: nextMonthStart,
            limit: pageSize,
            offset: offset,
          );
          if (page.isEmpty) break;
          offset += page.length;
          for (final movement in page) {
            deltaAfter[movement.productId] =
                (deltaAfter[movement.productId] ?? 0) +
                movement.signedDeltaMilliunits;
          }
          done = page.length < pageSize;
        }
      }
      for (final item in items) {
        final qty = item.totalOnHandMilliunits -
            (deltaAfter[item.product.id] ?? 0);
        if (qty == 0) continue;
        final avgCostMm = item.product.avgCostMm;
        final value = avgCostMm == null
            ? null
            : CostMath.valueMinor(qty, avgCostMm);
        inventoryRows.add(
          MonthlyInventoryRow(
            item: item.product.name,
            qty: _qty(qty),
            avgCost: avgCostMm == null
                ? '—'
                : MoneyUtils.formatBr(
                    CostMath.priceForUnitMinor(avgCostMm, 1000),
                  ),
            value: _money(value),
          ),
        );
      }
      inventoryRows.sort((a, b) => a.item.compareTo(b.item));
    } catch (_) {
      inventoryRows.clear();
    }
  }

  // Credit: outstanding now and the customers who owe.
  var creditOutstanding = 0;
  final customersOwing = <MonthlyCustomerRow>[];
  if (credit != null) {
    try {
      final credits = await credit.listCustomerCredits();
      final owing = [
        for (final c in credits)
          if (c.outstandingMinorUnits > 0) c,
      ]..sort((a, b) => b.outstandingMinorUnits.compareTo(a.outstandingMinorUnits));
      for (final c in owing) {
        creditOutstanding += c.outstandingMinorUnits;
        customersOwing.add(
          MonthlyCustomerRow(
            customer: c.customer.name,
            number: c.customer.numberLabel,
            phone: c.customer.phone ?? '—',
            outstanding: MoneyUtils.formatBr(c.outstandingMinorUnits),
          ),
        );
      }
    } catch (_) {
      customersOwing.clear();
    }
  }

  // Bulk orders for the month.
  var bulkOrderCount = 0;
  var bulkItemsTotal = 0;
  var bulkWorkersPaid = 0;
  final bulkRows = <MonthlyBulkOrderRow>[];
  if (bulkOrders != null) {
    try {
      final report = await bulkOrders.report(
        from: monthStart,
        to: nextMonthStart,
      );
      bulkOrderCount = report.orderCount;
      bulkItemsTotal = report.itemsTotalMinorUnits;
      bulkWorkersPaid = report.workersPaidMinorUnits;
      for (final row in report.rows) {
        bulkRows.add(
          MonthlyBulkOrderRow(
            number: row.order.numberLabel,
            customer: row.order.customerName ?? 'Customer',
            itemsTotal: _money(row.itemsTotalMinorUnits),
            paid: _money(row.paidMinorUnits),
            balance: _money(row.balanceMinorUnits),
          ),
        );
      }
    } catch (_) {
      bulkRows.clear();
    }
  }

  // Register shifts opened in the month.
  final shiftRows = <MonthlyShiftRow>[];
  if (shiftRepository != null) {
    try {
      final shifts = await shiftRepository.getShiftHistory(
        userId: userId,
        period: DateRange(start: monthStart, end: nextMonthStart),
      );
      for (final shift in shifts) {
        shiftRows.add(
          MonthlyShiftRow(
            cashier: shift.cashierName ?? shift.cashierId,
            opened: formatPrintDateTime(shift.openedAt),
            closed: shift.closedAt == null
                ? '—'
                : formatPrintDateTime(shift.closedAt!),
            expected: _money(shift.expectedCashMinorUnits),
            counted: _money(shift.closingCashMinorUnits),
            difference: _money(shift.discrepancy),
          ),
        );
      }
    } catch (_) {
      shiftRows.clear();
    }
  }

  MonthlyItemRow itemRow(ItemProfit item) => MonthlyItemRow(
    item: item.productName,
    qty: _qty(item.qtyMilliunits),
    revenue: MoneyUtils.formatBr(item.revenueMinor),
    profit: _money(item.profitMinor),
  );

  return MonthlyReportModel(
    month: monthStart,
    generatedAt: generatedAt,
    summary: MonthlyReportSummary(
      revenueMinor: profit?.revenueMinor ?? 0,
      salesCount: profit?.salesCount ?? 0,
      cashMinor: cashMinor,
      bankMinor: bankMinor,
      creditMinor: creditMinor,
      grossProfitMinor: profit?.grossProfitMinor,
      stockLossMinor: profit?.stockLossMinor ?? 0,
      netProfitMinor: profit?.netProfitMinor,
      marginBasisPoints: profit?.marginBasisPoints,
      purchasesTotalMinorUnits: purchasesTotal,
      creditOutstandingMinorUnits: creditOutstanding,
      bulkOrdersCount: bulkOrderCount,
      bulkOrdersItemsTotalMinorUnits: bulkItemsTotal,
      bulkOrdersWorkersPaidMinorUnits: bulkWorkersPaid,
      inventoryValueMinor: inventoryValueMinor,
    ),
    salesByDay: [
      for (final day in days)
        MonthlySalesDayRow(
          date: _shortDate(day.day),
          sales: '${day.salesCount}',
          revenue: MoneyUtils.formatBr(day.revenueMinor),
          profit: _money(day.netProfitMinor),
        ),
    ],
    topByRevenue: [for (final item in topRevenue) itemRow(item)],
    topByProfit: [for (final item in topProfit) itemRow(item)],
    purchasesByItem: purchasesByItem,
    inventoryAtMonthEnd: inventoryRows,
    stockLosses: [
      for (final loss in losses)
        MonthlyLossRow(
          item: loss.productName,
          qty: _qty(loss.qtyMilliunits),
          loss: MoneyUtils.formatBr(loss.lossMinor),
        ),
    ],
    customersOwing: customersOwing,
    bulkOrders: bulkRows,
    shifts: shiftRows,
  );
}

class _Agg {
  _Agg(this.name);
  final String name;
  int qty = 0;
  int amount = 0;
}
