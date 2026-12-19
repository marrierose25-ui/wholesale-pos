import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;

import '../print_document.dart';

class MonthlyReportSummary {
  final int revenueMinor;
  final int salesCount;
  final int cashMinor;
  final int bankMinor;
  final int creditMinor;
  final int? grossProfitMinor;
  final int stockLossMinor;
  final int? netProfitMinor;
  final int? marginBasisPoints;
  final int purchasesTotalMinorUnits;
  final int creditOutstandingMinorUnits;
  final int bulkOrdersCount;
  final int bulkOrdersItemsTotalMinorUnits;
  final int bulkOrdersWorkersPaidMinorUnits;
  final int inventoryValueMinor;

  const MonthlyReportSummary({
    required this.revenueMinor,
    required this.salesCount,
    required this.cashMinor,
    required this.bankMinor,
    required this.creditMinor,
    required this.grossProfitMinor,
    required this.stockLossMinor,
    required this.netProfitMinor,
    required this.marginBasisPoints,
    required this.purchasesTotalMinorUnits,
    required this.creditOutstandingMinorUnits,
    required this.bulkOrdersCount,
    required this.bulkOrdersItemsTotalMinorUnits,
    required this.bulkOrdersWorkersPaidMinorUnits,
    required this.inventoryValueMinor,
  });

  static const empty = MonthlyReportSummary(
    revenueMinor: 0,
    salesCount: 0,
    cashMinor: 0,
    bankMinor: 0,
    creditMinor: 0,
    grossProfitMinor: null,
    stockLossMinor: 0,
    netProfitMinor: null,
    marginBasisPoints: null,
    purchasesTotalMinorUnits: 0,
    creditOutstandingMinorUnits: 0,
    bulkOrdersCount: 0,
    bulkOrdersItemsTotalMinorUnits: 0,
    bulkOrdersWorkersPaidMinorUnits: 0,
    inventoryValueMinor: 0,
  );
}

class MonthlySalesDayRow {
  final String date;
  final String sales;
  final String revenue;
  final String profit;

  const MonthlySalesDayRow({
    required this.date,
    required this.sales,
    required this.revenue,
    required this.profit,
  });
}

class MonthlyItemRow {
  final String item;
  final String qty;
  final String revenue;
  final String profit;

  const MonthlyItemRow({
    required this.item,
    required this.qty,
    required this.revenue,
    required this.profit,
  });
}

class MonthlyPurchaseRow {
  final String item;
  final String qty;
  final String amount;

  const MonthlyPurchaseRow({
    required this.item,
    required this.qty,
    required this.amount,
  });
}

class MonthlyInventoryRow {
  final String item;
  final String qty;
  final String avgCost;
  final String value;

  const MonthlyInventoryRow({
    required this.item,
    required this.qty,
    required this.avgCost,
    required this.value,
  });
}

class MonthlyLossRow {
  final String item;
  final String qty;
  final String loss;

  const MonthlyLossRow({
    required this.item,
    required this.qty,
    required this.loss,
  });
}

class MonthlyCustomerRow {
  final String customer;
  final String number;
  final String phone;
  final String outstanding;

  const MonthlyCustomerRow({
    required this.customer,
    required this.number,
    required this.phone,
    required this.outstanding,
  });
}

class MonthlyBulkOrderRow {
  final String number;
  final String customer;
  final String itemsTotal;
  final String paid;
  final String balance;

  const MonthlyBulkOrderRow({
    required this.number,
    required this.customer,
    required this.itemsTotal,
    required this.paid,
    required this.balance,
  });
}

class MonthlyShiftRow {
  final String cashier;
  final String opened;
  final String closed;
  final String expected;
  final String counted;
  final String difference;

  const MonthlyShiftRow({
    required this.cashier,
    required this.opened,
    required this.closed,
    required this.expected,
    required this.counted,
    required this.difference,
  });
}

class MonthlyReportModel {
  /// First day of the reported month, at local midnight.
  final DateTime month;
  final DateTime generatedAt;
  final MonthlyReportSummary summary;
  final List<MonthlySalesDayRow> salesByDay;
  final List<MonthlyItemRow> topByRevenue;
  final List<MonthlyItemRow> topByProfit;
  final List<MonthlyPurchaseRow> purchasesByItem;
  final List<MonthlyInventoryRow> inventoryAtMonthEnd;
  final List<MonthlyLossRow> stockLosses;
  final List<MonthlyCustomerRow> customersOwing;
  final List<MonthlyBulkOrderRow> bulkOrders;
  final List<MonthlyShiftRow> shifts;

  const MonthlyReportModel({
    required this.month,
    required this.generatedAt,
    required this.summary,
    this.salesByDay = const [],
    this.topByRevenue = const [],
    this.topByProfit = const [],
    this.purchasesByItem = const [],
    this.inventoryAtMonthEnd = const [],
    this.stockLosses = const [],
    this.customersOwing = const [],
    this.bulkOrders = const [],
    this.shifts = const [],
  });
}

String _monthName(DateTime month) {
  const months = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
  return '${months[month.month - 1]} ${month.year}';
}

String _moneyOrDash(int? minorUnits) =>
    minorUnits == null ? '—' : MoneyUtils.formatBr(minorUnits);

String _margin(int? basisPoints) =>
    basisPoints == null ? '—' : '${(basisPoints / 100).toStringAsFixed(1)}%';

PrintTableData _table(List<String> headers, List<List<String>> rows) =>
    PrintTableData(
      headers: headers,
      rightAligned: {
        for (var i = 0; i < headers.length; i++)
          if (i > 0) i,
      },
      rows: rows,
    );

/// The sections of the monthly report, exposed for tests and reuse.
List<PrintSection> buildMonthlyReportSections(MonthlyReportModel model) {
  final s = model.summary;
  return [
    PrintSection(
      heading: 'Summary',
      table: _table(
        const ['Item', 'Value'],
        [
          ['Revenue', MoneyUtils.formatBr(s.revenueMinor)],
          ['Sales count', '${s.salesCount}'],
          ['Cash sales', MoneyUtils.formatBr(s.cashMinor)],
          ['Bank sales', MoneyUtils.formatBr(s.bankMinor)],
          ['Credit sales', MoneyUtils.formatBr(s.creditMinor)],
          ['Gross profit', _moneyOrDash(s.grossProfitMinor)],
          ['Stock loss', MoneyUtils.formatBr(s.stockLossMinor)],
          ['Net profit', _moneyOrDash(s.netProfitMinor)],
          ['Margin', _margin(s.marginBasisPoints)],
          ['Purchases total', MoneyUtils.formatBr(s.purchasesTotalMinorUnits)],
          [
            'Credit outstanding (on ${formatPrintDate(model.generatedAt)})',
            MoneyUtils.formatBr(s.creditOutstandingMinorUnits),
          ],
          ['Bulk orders count', '${s.bulkOrdersCount}'],
          [
            'Bulk orders items total',
            MoneyUtils.formatBr(s.bulkOrdersItemsTotalMinorUnits),
          ],
          [
            "Workers' price collected",
            MoneyUtils.formatBr(s.bulkOrdersWorkersPaidMinorUnits),
          ],
          ['Inventory value', MoneyUtils.formatBr(s.inventoryValueMinor)],
        ],
      ),
    ),
    PrintSection(
      heading: 'Sales by day',
      table: _table(
        const ['Date', 'Sales', 'Revenue', 'Profit'],
        [
          for (final row in model.salesByDay)
            [row.date, row.sales, row.revenue, row.profit],
        ],
      ),
    ),
    PrintSection(
      heading: 'Top 20 items by revenue',
      table: _table(
        const ['Item', 'Qty', 'Revenue', 'Profit'],
        [
          for (final row in model.topByRevenue)
            [row.item, row.qty, row.revenue, row.profit],
        ],
      ),
    ),
    PrintSection(
      heading: 'Top 20 items by profit',
      table: _table(
        const ['Item', 'Qty', 'Revenue', 'Profit'],
        [
          for (final row in model.topByProfit)
            [row.item, row.qty, row.revenue, row.profit],
        ],
      ),
    ),
    PrintSection(
      heading: 'Purchases by item',
      table: _table(
        const ['Item', 'Qty', 'Amount'],
        [
          for (final row in model.purchasesByItem)
            [row.item, row.qty, row.amount],
        ],
      ),
    ),
    PrintSection(
      heading: 'Inventory at month end (valued at current average cost)',
      table: _table(
        const ['Item', 'Qty', 'Avg cost', 'Value'],
        [
          for (final row in model.inventoryAtMonthEnd)
            [row.item, row.qty, row.avgCost, row.value],
        ],
      ),
    ),
    PrintSection(
      heading: 'Stock losses',
      table: _table(
        const ['Item', 'Qty', 'Loss'],
        [
          for (final row in model.stockLosses) [row.item, row.qty, row.loss],
        ],
      ),
    ),
    PrintSection(
      heading: 'Customers owing',
      table: _table(
        const ['Customer', 'Number', 'Phone', 'Outstanding'],
        [
          for (final row in model.customersOwing)
            [row.customer, row.number, row.phone, row.outstanding],
        ],
      ),
    ),
    PrintSection(
      heading: 'Bulk orders',
      table: _table(
        const ['Number', 'Customer', 'Items total', 'Paid', 'Balance'],
        [
          for (final row in model.bulkOrders)
            [row.number, row.customer, row.itemsTotal, row.paid, row.balance],
        ],
      ),
    ),
    PrintSection(
      heading: 'Register shifts',
      table: _table(
        const ['Cashier', 'Opened', 'Closed', 'Expected', 'Counted', 'Difference'],
        [
          for (final row in model.shifts)
            [
              row.cashier,
              row.opened,
              row.closed,
              row.expected,
              row.counted,
              row.difference,
            ],
        ],
      ),
    ),
  ];
}

Future<pw.Document> buildMonthlyReportPrint({
  required MonthlyReportModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: 'Monthly report',
    documentNumber: _monthName(model.month),
    header: header,
    meta: [
      MapEntry('Month', _monthName(model.month)),
      MapEntry('Generated', formatPrintDate(generatedAt ?? model.generatedAt)),
    ],
    sections: buildMonthlyReportSections(model),
    generatedAt: generatedAt ?? model.generatedAt,
  );
}
