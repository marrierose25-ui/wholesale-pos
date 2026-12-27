import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:printing/printing.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/auth/features.dart';
import '../../core/printing/monthly_report_loader.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/printing/save_pdf.dart';
import '../../core/printing/templates/monthly_report_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/plural.dart';
import '../dashboard/dashboard_screen.dart' show BestDayBars, RankedBars;
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// Reports: pill tabs over the reporting contract —
/// Sales, Purchases, Inventory, Profit & Loss (cost_profit only), Credit,
/// Expenses, Bulk orders and Pickups. Every tab shows a row of KPI tiles
/// against the same-length previous period, a by-day chart next to a ranked
/// list, and the detail table as a [LinesTable].
class ReportsScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User currentUser;
  final ReportingRepository? reporting;
  final DirectPurchaseRepository? directPurchases;
  final PurchaseReceiptRepository? purchaseReceipts;
  final InventoryRepository? inventory;
  final StockOperationsRepository? stockOperations;
  final CreditRepository? credit;
  final ProductRepository? products;

  /// Bulk-orders report tab; visible when the backend exposes it.
  final BulkOrderRepository? bulkOrders;

  /// Register shifts for the monthly report and the Expenses tab.
  final ShiftRepository? shiftRepository;

  /// The Pickups tab; visible when the backend exposes it.
  final PickupRepository? pickups;

  const ReportsScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
    this.reporting,
    this.directPurchases,
    this.purchaseReceipts,
    this.inventory,
    this.stockOperations,
    this.credit,
    this.products,
    this.bulkOrders,
    this.shiftRepository,
    this.pickups,
  });

  @override
  State<ReportsScreen> createState() => ReportsScreenState();
}

enum _ReportTab {
  sales,
  purchases,
  inventory,
  profit,
  expenses,
  bulkOrders,
  pickups,
}

String _tabLabel(_ReportTab tab) {
  switch (tab) {
    case _ReportTab.sales:
      return 'Sales';
    case _ReportTab.purchases:
      return 'Purchases';
    case _ReportTab.inventory:
      return 'Inventory';
    case _ReportTab.profit:
      return 'Profit & loss';
    case _ReportTab.expenses:
      return 'Expenses';
    case _ReportTab.bulkOrders:
      return 'Faktur';
    case _ReportTab.pickups:
      return 'ቀሪ እቃ';
  }
}

class _KpiSpec {
  final String letter;
  final String label;
  final String value;
  final String? caption;
  final StatusTone tone;
  final Color? valueColor;
  const _KpiSpec(
    this.letter,
    this.label,
    this.value, {
    this.caption,
    this.tone = StatusTone.blue,
    this.valueColor,
  });
}

class _SectionSpec {
  final String title;
  final String firstColumn;
  final List<String> columns;
  final List<DataListRow> rows;
  final String emptyText;
  const _SectionSpec({
    required this.title,
    this.firstColumn = 'Item',
    required this.columns,
    required this.rows,
    this.emptyText = 'Nothing to show',
  });
}

class _TabData {
  final List<_KpiSpec> kpis;
  final String chartTitle;
  final List<DataBarPoint> bars;
  final bool hideChart;
  final String rankedTitle;
  final List<(String, String, int)> ranked;
  final String rankedEmpty;
  final List<_SectionSpec> sections;
  final List<Widget> extra;

  const _TabData({
    required this.kpis,
    required this.chartTitle,
    this.bars = const [],
    this.hideChart = false,
    required this.rankedTitle,
    this.ranked = const [],
    this.rankedEmpty = 'Nothing here',
    required this.sections,
    this.extra = const [],
  });
}

class _ProductAgg {
  _ProductAgg(this.productId, this.name);
  final String productId;
  String name;
  int qty = 0;
  int amount = 0;
}

class ReportsScreenState extends State<ReportsScreen> {
  final PeriodController _periodController = PeriodController(
    preset: DataPeriodPreset.thisMonth,
  );
  int _selectedIndex = 0;
  int _generation = 0;
  final Map<_ReportTab, _TabData> _cache = {};
  final Set<_ReportTab> _loading = {};
  final Map<_ReportTab, String> _errors = {};
  final Map<String, Product?> _productCache = {};

  bool get _canSeeCosts =>
      canSeeCosts(widget.currentUser) && widget.reporting != null;

  List<_ReportTab> get _visibleTabs => [
    _ReportTab.sales,
    _ReportTab.purchases,
    _ReportTab.inventory,
    if (_canSeeCosts) _ReportTab.profit,
    if (widget.shiftRepository != null) _ReportTab.expenses,
    if (widget.bulkOrders != null) _ReportTab.bulkOrders,
    if (widget.pickups != null) _ReportTab.pickups,
  ];

  @override
  void initState() {
    super.initState();
    _periodController.addListener(_onPeriodChanged);
    _loadTab(_visibleTabs.first);
  }

  @override
  void dispose() {
    _periodController.removeListener(_onPeriodChanged);
    _periodController.dispose();
    super.dispose();
  }

  void _onPeriodChanged() {
    _generation += 1;
    _cache.clear();
    _loading.clear();
    _errors.clear();
    final tabs = _visibleTabs;
    if (_selectedIndex >= tabs.length) _selectedIndex = tabs.length - 1;
    setState(() {});
    _loadTab(tabs[_selectedIndex]);
  }

  /// Shell refresh hook: reloads the visible tab (other tabs reload lazily
  /// when next opened).
  /// [silent] keeps the numbers on the page until the new ones are there.
  Future<void> loadReports({bool silent = false}) async {
    final tabs = _visibleTabs;
    final index = _selectedIndex.clamp(0, tabs.length - 1);
    final tab = tabs[index];
    // The other tabs are as old as this one: they load again when opened.
    _cache.removeWhere((other, _) => other != tab);
    if (silent && _cache.containsKey(tab)) {
      final generation = _generation;
      try {
        final data = await _loadData(tab, _periodController.range);
        if (!mounted || generation != _generation) return;
        setState(() => _cache[tab] = data);
      } catch (_) {
        // The numbers shown stay; the next refresh tries again.
      }
      return;
    }
    _cache.remove(tab);
    _errors.remove(tab);
    _loading.remove(tab);
    if (mounted) setState(() {});
    await _loadTab(tab);
  }

  Future<void> _loadTab(_ReportTab tab) async {
    if (_cache.containsKey(tab) || _loading.contains(tab)) return;
    final generation = _generation;
    setState(() {
      _loading.add(tab);
      _errors.remove(tab);
    });
    try {
      final range = _periodController.range;
      final data = await _loadData(tab, range);
      if (!mounted || generation != _generation) return;
      setState(() {
        _cache[tab] = data;
        _loading.remove(tab);
      });
    } catch (e) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading.remove(tab);
        _errors[tab] = friendlyError(e);
      });
    }
  }

  /// The immediately preceding period of the same length.
  DateRange _previousRange(DateRange range) {
    final span = range.end.difference(range.start);
    return DateRange(start: range.start.subtract(span), end: range.start);
  }

  String get _comparisonSuffix {
    switch (_periodController.preset) {
      case DataPeriodPreset.today:
        return 'vs yesterday';
      case DataPeriodPreset.yesterday:
        return 'vs previous day';
      case DataPeriodPreset.thisWeek:
        return 'vs last week';
      case DataPeriodPreset.thisMonth:
        return 'vs last month';
      case DataPeriodPreset.lastMonth:
        return 'vs month before';
      case DataPeriodPreset.custom:
        return 'vs previous period';
    }
  }

  /// "▲ 12% vs last week" / "▼ 4% vs last week"; null without a basis.
  String? _change(int current, int? previous) {
    if (previous == null || previous <= 0) return null;
    final percent = ((current - previous) / previous * 100).round();
    final arrow = percent >= 0 ? '▲' : '▼';
    return '$arrow ${percent.abs()}% $_comparisonSuffix';
  }

  Future<_TabData> _loadData(_ReportTab tab, DateRange range) {
    switch (tab) {
      case _ReportTab.sales:
        return _loadSales(range);
      case _ReportTab.purchases:
        return _loadPurchases(range);
      case _ReportTab.inventory:
        return _loadInventory(range);
      case _ReportTab.profit:
        return _loadProfit(range);
      case _ReportTab.expenses:
        return _loadExpenses(range);
      case _ReportTab.bulkOrders:
        return _loadBulkOrders(range);
      case _ReportTab.pickups:
        return _loadPickups();
    }
  }

  Future<Product?> _product(String id) async {
    if (_productCache.containsKey(id)) return _productCache[id];
    Product? product;
    try {
      product = await widget.products?.getById(id);
    } catch (_) {
      product = null;
    }
    _productCache[id] = product;
    return product;
  }

  static String _money(int? minorUnits) =>
      minorUnits == null ? '—' : formatMoney(minorUnits);

  static String _percent(int? basisPoints) =>
      basisPoints == null ? '—' : '${(basisPoints / 100).toStringAsFixed(1)}%';

  static String _shortDate(DateTime d) => formatAddisDate(d);

  /// "2 box 3 pcs"; the bare number when the item is gone.
  static String _stockQty(Product? product, int milliunits) =>
      product?.formatStockBreakdown(milliunits) ??
      MoneyUtils.milliunitsToString(milliunits);

  Future<List<Sale>> _completedSales(DateRange range) async {
    try {
      return await widget.saleRepository.getSales(
        userId: widget.currentUser.id,
        period: range,
        status: 'COMPLETED',
      );
    } catch (_) {
      return const [];
    }
  }

  /// Fakturs of the period that still sell something: they count in one total
  /// with the sales, as on the Dashboard.
  Future<List<BulkOrderReportRow>> _fakturs(DateRange range) async {
    final bulkOrders = widget.bulkOrders;
    if (bulkOrders == null) return const [];
    try {
      final report = await bulkOrders.report(from: range.start, to: range.end);
      return [
        for (final row in report.rows)
          if (_soldLines(row).isNotEmpty) row,
      ];
    } catch (_) {
      return const [];
    }
  }

  static Iterable<BulkOrderLine> _soldLines(BulkOrderReportRow row) =>
      row.order.lines.where(
        (l) => l.deletedAt == null && BulkOrderMath.activeQty(l) > 0,
      );

  static void _addFakturItems(
    Map<String, _ProductAgg> byProduct,
    List<BulkOrderReportRow> fakturs,
  ) {
    for (final row in fakturs) {
      for (final line in _soldLines(row)) {
        final agg = byProduct.putIfAbsent(
          line.productId,
          () => _ProductAgg(line.productId, line.productNameSnapshot),
        );
        agg.qty += BulkOrderMath.smallestQtyMilli(
          line,
          BulkOrderMath.activeQty(line),
        );
        agg.amount += BulkOrderMath.lineItemsTotal(line);
      }
    }
  }

  /// Sums one tender method across a sale (payments rows, else the header).
  static int _tender(Sale sale, String method) {
    if (sale.payments.isNotEmpty) {
      return sale.payments
          .where((p) => p.method == method)
          .fold<int>(0, (s, p) => s + p.amountMinorUnits);
    }
    return sale.paymentMethod == method ? sale.totalMinorUnits : 0;
  }

  static int _tenderAfterRefunds(Sale sale, String method) {
    final net = _tender(sale, method) - sale.refundedBy(method);
    return net;
  }

  /// By-day bars from a list of (day, amount) pairs.
  static List<DataBarPoint> _barsByDay(
    Iterable<(DateTime, int)> entries,
  ) {
    final byDay = <DateTime, int>{};
    for (final (day, amount) in entries) {
      final key = DateTime(day.year, day.month, day.day);
      byDay[key] = (byDay[key] ?? 0) + amount;
    }
    final keys = byDay.keys.toList()..sort();
    return [for (final k in keys) DataBarPoint(day: k, valueMinor: byDay[k]!)];
  }

  /// Sold quantities (smallest-unit milliunits) and line amounts per product.
  Future<Map<String, _ProductAgg>> _soldByProduct(DateRange range) async {
    final sales = await _completedSales(range);
    final byProduct = <String, _ProductAgg>{};
    for (final sale in sales) {
      for (final item in sale.items) {
        final agg = byProduct.putIfAbsent(
          item.productId,
          () => _ProductAgg(item.productId, item.productNameSnapshot),
        );
        agg.qty += (item.stockQuantityMilliunits ?? 0) - item.cancelledQuantityMilliunits;
        agg.amount += item.lineTotalMinorUnits - item.refundMinorUnits;
      }
    }
    _addFakturItems(byProduct, await _fakturs(range));
    return byProduct;
  }

  /// Bought quantities and amounts per product from direct purchases and
  /// posted goods receipts in the period.
  Future<
    ({
      Map<String, _ProductAgg> byProduct,
      int totalAmount,
      int lines,
      int documents,
      List<(DateTime, int)> byDay,
    })
  >
  _boughtByProduct(DateRange range) async {
    final byProduct = <String, _ProductAgg>{};
    final byDay = <(DateTime, int)>[];
    var totalAmount = 0;
    var lines = 0;
    var documents = 0;
    final direct = widget.directPurchases;
    if (direct != null) {
      try {
        // Two time formats are stored, so text order is not time order: read
        // every page and filter by the parsed time (as Purchased does).
        final purchases = <DirectPurchase>[];
        while (true) {
          final page = await direct.getPurchases(offset: purchases.length);
          purchases.addAll(page);
          if (page.length < 200) break;
        }
        for (final purchase in purchases) {
          if (purchase.isVoided || !range.contains(purchase.purchasedAt)) {
            continue;
          }
          final purchaseLines = purchase.lines.isNotEmpty
              ? purchase.lines
              : await direct.getPurchaseLines(purchase.id);
          var docTotal = 0;
          for (final line in purchaseLines) {
            lines += 1;
            final amount = line.lineTotalMinorUnits;
            docTotal += amount;
            totalAmount += amount;
            final qty = CostMath.smallestQtyMilli(
              billingQtyMilli: line.quantityMilliunits,
              unitFactorMilli: line.unitFactorMilliunits,
            );
            final agg = byProduct.putIfAbsent(
              line.productId,
              () => _ProductAgg(line.productId, line.productName),
            );
            agg.qty += qty;
            agg.amount += amount;
          }
          documents += 1;
          byDay.add((purchase.purchasedAt, docTotal));
        }
      } catch (_) {
        // A failed purchase read leaves the receipt side intact.
      }
    }
    final receipts = widget.purchaseReceipts;
    if (receipts != null) {
      try {
        final list = await receipts.getReceipts(limit: 200);
        for (final receipt in list) {
          if (!range.contains(receipt.receivedAt)) continue;
          final receiptLines = receipt.lines.isNotEmpty
              ? receipt.lines
              : await receipts.getReceiptLines(receipt.id);
          var docTotal = 0;
          for (final line in receiptLines) {
            lines += 1;
            final amount =
                (line.quantityMilliunits * line.unitCostMinorUnits + 500) ~/
                1000;
            docTotal += amount;
            totalAmount += amount;
            final product = await _product(line.productId);
            final agg = byProduct.putIfAbsent(
              line.productId,
              () => _ProductAgg(
                line.productId,
                product?.name ?? line.productId,
              ),
            );
            agg.qty += line.quantityMilliunits;
            agg.amount += amount;
          }
          documents += 1;
          byDay.add((receipt.receivedAt, docTotal));
        }
      } catch (_) {
        // A failed receipt read keeps the direct-purchase side intact.
      }
    }
    return (
      byProduct: byProduct,
      totalAmount: totalAmount,
      lines: lines,
      documents: documents,
      byDay: byDay,
    );
  }

  Future<_TabData> _loadSales(DateRange range) async {
    final sales = await _completedSales(range);
    final prevSales = await _completedSales(_previousRange(range));
    var totalAmount = 0;
    var cashTotal = 0;
    var bankTotal = 0;
    var loanTotal = 0;
    final customerTotals = <String, int>{};
    final cashierTotals = <String, int>{};
    final byProduct = <String, _ProductAgg>{};
    final byDay = <(DateTime, int)>[];
    for (final sale in sales) {
      totalAmount += sale.revenueAfterRefundsMinorUnits;
      cashTotal += _tenderAfterRefunds(sale, 'CASH');
      bankTotal += _tenderAfterRefunds(sale, 'BANK');
      loanTotal += sale.loanAfterRefundsMinorUnits;
      byDay.add((sale.createdAt, sale.revenueAfterRefundsMinorUnits));
      final customer = (sale.customerName ?? '').trim();
      if (customer.isNotEmpty) {
        customerTotals[customer] =
            (customerTotals[customer] ?? 0) + sale.revenueAfterRefundsMinorUnits;
      }
      final cashier = (sale.cashierName ?? '').trim().isEmpty
          ? sale.cashierId
          : sale.cashierName!.trim();
      cashierTotals[cashier] =
          (cashierTotals[cashier] ?? 0) + sale.revenueAfterRefundsMinorUnits;
      for (final item in sale.items) {
        final agg = byProduct.putIfAbsent(
          item.productId,
          () => _ProductAgg(item.productId, item.productNameSnapshot),
        );
        agg.qty += (item.stockQuantityMilliunits ?? 0) - item.cancelledQuantityMilliunits;
        agg.amount += item.lineTotalMinorUnits - item.refundMinorUnits;
      }
    }
    final fakturs = await _fakturs(range);
    final prevFakturs = await _fakturs(_previousRange(range));
    _addFakturItems(byProduct, fakturs);
    var fakturTotal = 0;
    for (final row in fakturs) {
      fakturTotal += row.itemsTotalMinorUnits;
      final tender = BulkOrderMath.itemsTender(row.order);
      cashTotal += tender.cash;
      bankTotal += tender.bank;
      loanTotal += tender.loan;
      byDay.add((
        row.order.checkedAt ?? row.order.createdAt,
        row.itemsTotalMinorUnits,
      ));
      final customer = (row.order.customerName ?? '').trim();
      if (customer.isNotEmpty) {
        customerTotals[customer] =
            (customerTotals[customer] ?? 0) + row.itemsTotalMinorUnits;
      }
    }
    totalAmount += fakturTotal;
    final count = sales.length + fakturs.length;
    final prevCount = prevSales.length + prevFakturs.length;
    final prevTotal =
        prevSales.fold<int>(0, (s, x) => s + x.revenueAfterRefundsMinorUnits) +
        prevFakturs.fold<int>(0, (s, x) => s + x.itemsTotalMinorUnits);

    String topCustomer = '—';
    var topTotal = -1;
    customerTotals.forEach((name, total) {
      if (total > topTotal) {
        topTotal = total;
        topCustomer = name;
      }
    });
    String bestCashier = '—';
    var bestTotal = -1;
    cashierTotals.forEach((name, total) {
      if (total > bestTotal) {
        bestTotal = total;
        bestCashier = name;
      }
    });

    int? profitMinor;
    int? prevProfitMinor;
    if (_canSeeCosts) {
      final reporting = widget.reporting!;
      try {
        profitMinor = (await reporting.profitSummary(
          from: range.start,
          to: range.end,
          userId: widget.currentUser.id,
        )).netProfitMinor;
      } catch (_) {
        profitMinor = null;
      }
      final prev = _previousRange(range);
      try {
        prevProfitMinor = (await reporting.profitSummary(
          from: prev.start,
          to: prev.end,
          userId: widget.currentUser.id,
        )).netProfitMinor;
      } catch (_) {
        prevProfitMinor = null;
      }
    }

    final sortedProducts = byProduct.values.toList()
      ..sort((a, b) => b.amount.compareTo(a.amount));
    final productRows = <DataListRow>[];
    for (final agg in sortedProducts) {
      final product = await _product(agg.productId);
      productRows.add(
        DataListRow(
          primary: agg.name,
          secondary: product?.code,
          values: [_stockQty(product, agg.qty), MoneyUtils.formatBr(agg.amount)],
        ),
      );
    }

    List<Map<String, dynamic>> cashiers = const [];
    try {
      final reporting = widget.reporting;
      cashiers = reporting != null
          ? await reporting.getCashierPerformance(
              userId: widget.currentUser.id,
              period: range,
            )
          : await widget.saleRepository.getCashierPerformance(
              userId: widget.currentUser.id,
              period: range,
            );
    } catch (_) {
      cashiers = const [];
    }
    final cashierRows = [
      for (final row in cashiers)
        DataListRow(
          primary: row['username']?.toString() ?? 'Unknown',
          values: [
            '${(row['total_sales'] as num?)?.toInt() ?? 0}',
            MoneyUtils.formatBr((row['total_revenue'] as num?)?.toInt() ?? 0),
          ],
        ),
    ];

    final avg = count == 0 ? 0 : totalAmount ~/ count;
    final prevAvg = prevCount == 0 ? 0 : prevTotal ~/ prevCount;

    return _TabData(
      kpis: [
        _KpiSpec(
          'R',
          'Revenue',
          formatMoney(totalAmount),
          caption: _change(totalAmount, prevTotal) ?? plural(count, 'sale'),
          tone: StatusTone.green,
        ),
        _KpiSpec(
          'S',
          'Sales count',
          '$count',
          caption: _change(count, prevCount),
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'A',
          'Average sale',
          formatMoney(avg),
          caption: _change(avg, prevAvg),
          tone: StatusTone.purple,
        ),
        if (_canSeeCosts)
          _KpiSpec(
            'P',
            'Profit',
            _money(profitMinor),
            caption: _change(profitMinor ?? 0, prevProfitMinor),
            tone: StatusTone.green,
            valueColor: (profitMinor ?? 0) < 0 ? AppDesign.amountRed : null,
          ),
      ],
      chartTitle: 'Sales by day',
      bars: _barsByDay(byDay),
      rankedTitle: 'Top items',
      ranked: [
        for (final agg in sortedProducts.take(8))
          (agg.name, MoneyUtils.formatBr(agg.amount), agg.amount),
      ],
      rankedEmpty: 'No sales in this period',
      extra: [
        _PaymentBarCard(
          cash: cashTotal,
          bank: bankTotal,
          credit: loanTotal,
        ),
        const SizedBox(height: 12),
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const KitCardTitle('Highlights'),
              const SizedBox(height: 8),
              SummaryRow('Top customer', topCustomer),
              SummaryRow('Best cashier', bestCashier),
            ],
          ),
        ),
      ],
      sections: [
        _SectionSpec(
          title: 'By product',
          columns: const ['Qty', 'Amount'],
          rows: productRows,
          emptyText: 'No sales in this period',
        ),
        _SectionSpec(
          title: 'By cashier',
          columns: const ['Sales', 'Revenue'],
          rows: cashierRows,
          emptyText: 'No sales in this period',
        ),
      ],
    );
  }

  Future<_TabData> _loadPurchases(DateRange range) async {
    final bought = await _boughtByProduct(range);
    final prev = await _boughtByProduct(_previousRange(range));
    final rows = <DataListRow>[];
    final sorted = bought.byProduct.values.toList()
      ..sort((a, b) => b.amount.compareTo(a.amount));
    for (final agg in sorted) {
      final product = await _product(agg.productId);
      rows.add(
        DataListRow(
          primary: agg.name,
          secondary: product?.code,
          values: [_stockQty(product, agg.qty), MoneyUtils.formatBr(agg.amount)],
        ),
      );
    }
    final avg = bought.documents == 0
        ? 0
        : bought.totalAmount ~/ bought.documents;
    final prevAvg = prev.documents == 0
        ? 0
        : prev.totalAmount ~/ prev.documents;
    return _TabData(
      kpis: [
        _KpiSpec(
          'P',
          'Total purchased',
          formatMoney(bought.totalAmount),
          caption: _change(bought.totalAmount, prev.totalAmount),
          tone: StatusTone.green,
        ),
        _KpiSpec(
          'C',
          'Purchases',
          '${bought.documents}',
          caption: _change(bought.documents, prev.documents),
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'A',
          'Average purchase',
          formatMoney(avg),
          caption: _change(avg, prevAvg),
          tone: StatusTone.purple,
        ),
      ],
      chartTitle: 'Purchases by day',
      bars: _barsByDay(bought.byDay),
      rankedTitle: 'Top items bought',
      ranked: [
        for (final agg in sorted.take(8))
          (agg.name, MoneyUtils.formatBr(agg.amount), agg.amount),
      ],
      rankedEmpty: 'No purchases in this period',
      sections: [
        _SectionSpec(
          title: 'By product',
          columns: const ['Qty', 'Amount'],
          rows: rows,
          emptyText: 'No purchases in this period',
        ),
      ],
    );
  }

  Future<_TabData> _loadInventory(DateRange range) async {
    final sold = await _soldByProduct(range);
    final sales = await _completedSales(range);

    List<InventoryItem> items = const [];
    final inventory = widget.inventory;
    if (inventory != null) {
      try {
        items = await inventory.getInventory();
      } catch (_) {
        items = const [];
      }
    }

    final canCosts = _canSeeCosts;
    var stockValue = 0;
    var lowCount = 0;
    final valueByStore = <String, int>{};
    final sortedItems = [...items]
      ..sort((a, b) => b.totalOnHandMilliunits.compareTo(a.totalOnHandMilliunits));
    final rows = <DataListRow>[];
    final slowMovers = <DataListRow>[];
    for (final item in sortedItems) {
      final avgCostMm = item.product.avgCostMm;
      // Rounded per store, like the Dashboard and Inventory total.
      final value = avgCostMm == null
          ? null
          : item.stocks.fold<int>(
              0,
              (sum, s) =>
                  sum + CostMath.valueMinor(s.onHandMilliunits, avgCostMm),
            );
      if (value != null) {
        stockValue += value;
        for (final stock in item.stocks) {
          if (stock.onHandMilliunits <= 0) continue;
          // value != null proves avgCostMm was non-null above; Dart cannot
          // promote the nullable local across the closure-free loop body here.
          final storeValue = CostMath.valueMinor(
            stock.onHandMilliunits,
            avgCostMm!,
          );
          valueByStore[stock.storeName] =
              (valueByStore[stock.storeName] ?? 0) + storeValue;
        }
      }
      if (item.aggregateStatus != StockStatus.healthy) lowCount += 1;
      if (item.totalOnHandMilliunits > 0 &&
          !sold.containsKey(item.product.id)) {
        slowMovers.add(
          DataListRow(
            primary: item.product.name,
            secondary: item.product.code,
            values: [item.product.formatStockBreakdown(item.totalOnHandMilliunits)],
          ),
        );
      }
      rows.add(
        DataListRow(
          primary: item.product.name,
          secondary: item.product.code,
          values: [
            item.product.formatStockBreakdown(item.totalOnHandMilliunits),
            if (canCosts) ...[
              avgCostMm == null
                  ? '—'
                  : MoneyUtils.formatBr(
                      CostMath.priceForUnitMinor(
                        avgCostMm,
                        item.product.unitFactorMilliunitsAt(0),
                      ),
                    ),
              _money(value),
            ],
          ],
        ),
      );
    }
    final storeRanked = valueByStore.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    return _TabData(
      kpis: [
        if (canCosts)
          _KpiSpec(
            'V',
            'Stock value',
            formatMoney(stockValue),
            caption: 'Stock value now',
            tone: StatusTone.green,
          ),
        _KpiSpec(
          'L',
          'Items low',
          '$lowCount',
          caption: '${items.length} items stocked',
          tone: lowCount > 0 ? StatusTone.amber : StatusTone.blue,
        ),
        _KpiSpec(
          'S',
          'Slow movers',
          '${slowMovers.length}',
          caption: 'No sales in this period',
          tone: StatusTone.purple,
        ),
      ],
      chartTitle: 'Sales by day',
      bars: _barsByDay([
        for (final sale in sales)
          (sale.createdAt, sale.revenueAfterRefundsMinorUnits),
        for (final row in await _fakturs(range))
          (
            row.order.checkedAt ?? row.order.createdAt,
            row.itemsTotalMinorUnits,
          ),
      ]),
      rankedTitle: canCosts ? 'Stock value by store' : 'Units on hand by item',
      ranked: canCosts
          ? [
              for (final e in storeRanked)
                (e.key, MoneyUtils.formatBr(e.value), e.value),
            ]
          : [
              for (final item in sortedItems.take(8))
                (
                  item.product.name,
                  item.product.formatStockBreakdown(
                    item.totalOnHandMilliunits,
                  ),
                  item.totalOnHandMilliunits,
                ),
            ],
      rankedEmpty: 'No stock yet',
      sections: [
        _SectionSpec(
          title: 'By product',
          columns: canCosts
              ? const ['On hand', 'Avg cost (main unit)', 'Value']
              : const ['On hand'],
          rows: rows,
          emptyText: 'No stock yet',
        ),
        _SectionSpec(
          title: 'Slow movers',
          columns: const ['On hand'],
          rows: slowMovers,
          emptyText: 'No slow movers in this period',
        ),
      ],
    );
  }

  Future<_TabData> _loadProfit(DateRange range) async {
    final reporting = widget.reporting!;
    final user = widget.currentUser.id;
    ProfitSummary? summary;
    ProfitSummary? prevSummary;
    List<DailyProfit> days = const [];
    List<ItemProfit> items = const [];
    List<StockLossRow> losses = const [];
    try {
      summary = await reporting.profitSummary(
        from: range.start,
        to: range.end,
        userId: user,
      );
    } catch (_) {
      summary = null;
    }
    final prev = _previousRange(range);
    try {
      prevSummary = await reporting.profitSummary(
        from: prev.start,
        to: prev.end,
        userId: user,
      );
    } catch (_) {
      prevSummary = null;
    }
    try {
      days = await reporting.profitByDay(
        from: range.start,
        to: range.end,
        userId: user,
      );
    } catch (_) {
      days = const [];
    }
    try {
      items = await reporting.itemProfit(
        from: range.start,
        to: range.end,
        limit: 50,
        sort: ItemProfitSort.profit,
        userId: user,
      );
    } catch (_) {
      items = const [];
    }
    try {
      losses = await reporting.stockLosses(
        from: range.start,
        to: range.end,
        userId: user,
      );
    } catch (_) {
      losses = const [];
    }

    final dayRows = [
      for (final day in days)
        DataListRow(
          primary: _shortDate(day.day),
          values: [
            MoneyUtils.formatBr(day.revenueMinor),
            _money(day.netProfitMinor),
          ],
        ),
    ];
    final itemRows = <DataListRow>[];
    for (final item in items) {
      final product = await _product(item.productId);
      itemRows.add(
        DataListRow(
          primary: item.productName,
          secondary: product?.code,
          values: [
            MoneyUtils.formatBr(item.revenueMinor),
            _money(item.costMinor),
            _money(item.profitMinor),
          ],
        ),
      );
    }
    final lossRows = [
      for (final loss in losses)
        DataListRow(
          primary: loss.productName,
          values: [
            _stockQty(await _product(loss.productId), loss.qtyMilliunits),
            MoneyUtils.formatBr(loss.lossMinor),
          ],
        ),
    ];

    final net = summary?.netProfitMinor;
    final prevNet = prevSummary?.netProfitMinor;
    return _TabData(
      kpis: [
        _KpiSpec(
          'R',
          'Revenue',
          formatMoney(summary?.revenueMinor ?? 0),
          caption: _change(
            summary?.revenueMinor ?? 0,
            prevSummary?.revenueMinor,
          ),
          tone: StatusTone.green,
        ),
        _KpiSpec(
          'C',
          'COGS',
          _money(summary?.costMinor),
          caption: _change(summary?.costMinor ?? 0, prevSummary?.costMinor),
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'G',
          'Given away',
          formatMoney(summary?.giveawayCostMinor ?? 0),
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'L',
          'Stock loss',
          formatMoney(summary?.stockLossMinor ?? 0),
          caption: _change(
            summary?.stockLossMinor ?? 0,
            prevSummary?.stockLossMinor,
          ),
          tone: StatusTone.amber,
        ),
        _KpiSpec(
          'N',
          'Net profit',
          _money(net),
          caption: _change(net ?? 0, prevNet) ??
              'Margin ${_percent(summary?.marginBasisPoints)}',
          tone: StatusTone.green,
          valueColor: (net ?? 0) < 0 ? AppDesign.amountRed : null,
        ),
      ],
      chartTitle: 'Profit by day',
      bars: [
        for (final d in days)
          DataBarPoint(
            day: d.day,
            valueMinor: d.netProfitMinor ?? 0,
          ),
      ],
      rankedTitle: 'Top items by profit',
      ranked: [
        for (final item in items.take(8))
          (
            item.productName,
            _money(item.profitMinor),
            item.profitMinor ?? 0,
          ),
      ],
      rankedEmpty: 'No profit data in this period',
      sections: [
        _SectionSpec(
          title: 'By day',
          columns: const ['Revenue', 'Net profit'],
          rows: dayRows,
          emptyText: 'No profit data in this period',
        ),
        _SectionSpec(
          title: 'By item',
          columns: const ['Revenue', 'Cost', 'Profit'],
          rows: itemRows,
          emptyText: 'No items in this period',
        ),
        _SectionSpec(
          title: 'Stock losses',
          columns: const ['Qty', 'Loss'],
          rows: lossRows,
          emptyText: 'No stock losses in this period',
        ),
      ],
    );
  }

  Future<_TabData> _loadExpenses(DateRange range) async {
    final shifts = widget.shiftRepository;
    List<CashMovement> debits = const [];
    List<CashMovement> prevDebits = const [];
    if (shifts != null) {
      Future<List<CashMovement>> load(DateRange r) async {
        try {
          final all = await shifts.getCashMovements(
            userId: widget.currentUser.id,
            period: r,
          );
          return [
            for (final m in all)
              if (!m.isDeposit && !m.isVoidApproved) m,
          ];
        } catch (_) {
          return const [];
        }
      }

      debits = await load(range);
      prevDebits = await load(_previousRange(range));
    }
    var total = 0;
    final byReason = <String, int>{};
    final byDay = <(DateTime, int)>[];
    final rows = <DataListRow>[];
    final sorted = [...debits]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    for (final m in sorted) {
      total += m.amountMinorUnits;
      final reason = m.reason.trim().isEmpty ? 'No reason' : m.reason.trim();
      byReason[reason] = (byReason[reason] ?? 0) + m.amountMinorUnits;
      byDay.add((m.createdAt, m.amountMinorUnits));
      rows.add(
        DataListRow(
          primary: _shortDate(m.createdAt),
          secondary: m.userName,
          values: [
            reason,
            MoneyUtils.formatBr(m.amountMinorUnits),
          ],
        ),
      );
    }
    final prevTotal = prevDebits.fold<int>(0, (s, m) => s + m.amountMinorUnits);
    final avg = debits.isEmpty ? 0 : total ~/ debits.length;
    final prevAvg = prevDebits.isEmpty ? 0 : prevTotal ~/ prevDebits.length;
    final reasonRanked = byReason.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    return _TabData(
      kpis: [
        _KpiSpec(
          'E',
          'Total expenses',
          formatMoney(total),
          caption: _change(total, prevTotal),
          tone: StatusTone.amber,
        ),
        _KpiSpec(
          'C',
          'Count',
          '${debits.length}',
          caption: _change(debits.length, prevDebits.length),
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'A',
          'Average expense',
          formatMoney(avg),
          caption: _change(avg, prevAvg),
          tone: StatusTone.purple,
        ),
      ],
      chartTitle: 'Expenses by day',
      bars: _barsByDay(byDay),
      rankedTitle: 'By reason',
      ranked: [
        for (final e in reasonRanked.take(8))
          (e.key, MoneyUtils.formatBr(e.value), e.value),
      ],
      rankedEmpty: 'No expenses in this period',
      sections: [
        _SectionSpec(
          title: 'Debits',
          firstColumn: 'Date',
          columns: const ['Reason', 'Amount'],
          rows: rows,
          emptyText: 'No expenses in this period',
        ),
      ],
    );
  }

  Future<_TabData> _loadBulkOrders(DateRange range) async {
    final report = await widget.bulkOrders!.report(
      from: range.start,
      to: range.end,
    );
    int rowBalance(BulkOrderReportRow r) => r.balanceMinorUnits;
    var unpaidBalance = 0;
    for (final r in report.rows) {
      final b = rowBalance(r);
      if (b > 0) unpaidBalance += b;
    }
    final rows = <DataListRow>[
      for (final r in report.rows)
        DataListRow(
          primary: r.order.customerName ?? 'Customer',
          secondary:
              '${r.order.numberLabel} · '
              '${r.order.checkedAt == null ? '—' : _shortDate(r.order.checkedAt!)}',
          values: [
            _money(r.itemsTotalMinorUnits),
            _money(r.paidMinorUnits),
            _money(rowBalance(r)),
          ],
        ),
    ];
    final sortedRows = [...report.rows]
      ..sort((a, b) => b.itemsTotalMinorUnits.compareTo(a.itemsTotalMinorUnits));
    final byDay = <(DateTime, int)>[
      for (final r in report.rows)
        if (r.order.checkedAt != null)
          (r.order.checkedAt!, r.itemsTotalMinorUnits),
    ];
    return _TabData(
      kpis: [
        _KpiSpec(
          'O',
          'Orders',
          '${report.orderCount}',
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'T',
          'Items total',
          formatMoney(report.itemsTotalMinorUnits),
          tone: StatusTone.green,
        ),
        _KpiSpec(
          'U',
          'Unpaid balance',
          formatMoney(unpaidBalance),
          tone: StatusTone.amber,
          valueColor: unpaidBalance > 0 ? AppDesign.amountAmber : null,
        ),
        _KpiSpec(
          'W',
          "Workers' price",
          formatMoney(report.workersPaidMinorUnits),
          caption: 'Not profit',
          tone: StatusTone.purple,
        ),
      ],
      chartTitle: 'Checked orders by day',
      bars: _barsByDay(byDay),
      rankedTitle: 'Top orders',
      ranked: [
        for (final r in sortedRows.take(8))
          (
            '${r.order.customerName ?? 'Customer'} · ${r.order.numberLabel}',
            _money(r.itemsTotalMinorUnits),
            r.itemsTotalMinorUnits,
          ),
      ],
      rankedEmpty: 'No fakturs in this period',
      sections: [
        _SectionSpec(
          title: 'Orders',
          columns: const ['Items', 'Paid', 'Balance'],
          rows: rows,
          emptyText: 'No fakturs in this period',
        ),
      ],
    );
  }

  Future<_TabData> _loadPickups() async {
    final repo = widget.pickups;
    List<WaitingPickupOrder> orders = const [];
    if (repo != null) {
      try {
        orders = await repo.listWaiting();
      } catch (_) {
        orders = const [];
      }
    }
    final now = DateTime.now();
    final byCustomer = <String, int>{};
    final customers = <String>{};
    var linesWaiting = 0;
    var oldestDays = 0;
    final byItem = <String, int>{};
    final unitOf = <String, String>{};
    final rows = <DataListRow>[];
    for (final order in orders) {
      customers.add(order.customerId ?? order.customerName);
      final days = now.difference(order.saleDate).inDays;
      if (days > oldestDays) oldestDays = days;
      for (final line in order.lines) {
        if (line.waitingMilliunits <= 0) continue;
        linesWaiting += 1;
        byCustomer[order.customerName] =
            (byCustomer[order.customerName] ?? 0) + 1;
        byItem[line.productName] =
            (byItem[line.productName] ?? 0) + line.waitingMilliunits;
        unitOf[line.productName] = line.stockUnit;
        rows.add(
          DataListRow(
            primary: order.customerName,
            secondary: order.receiptNumber,
            values: [
              line.productName,
              line.qtyText(line.waitingMilliunits),
              '${now.difference(order.saleDate).inDays}d',
            ],
          ),
        );
      }
    }
    final itemRanked = byItem.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    final customerRanked = byCustomer.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return _TabData(
      kpis: [
        _KpiSpec(
          'W',
          'Waiting customers',
          '${customers.length}',
          tone: StatusTone.purple,
        ),
        _KpiSpec(
          'L',
          'Lines waiting',
          '$linesWaiting',
          tone: StatusTone.blue,
        ),
        _KpiSpec(
          'O',
          'Oldest waiting',
          '$oldestDays day${oldestDays == 1 ? '' : 's'}',
          tone: oldestDays > 7 ? StatusTone.amber : StatusTone.green,
        ),
      ],
      chartTitle: '',
      hideChart: true,
      rankedTitle: 'Most waiting items',
      ranked: [
        for (final e in itemRanked.take(8))
          (
            e.key,
            '${MoneyUtils.milliunitsToString(e.value)} ${unitOf[e.key] ?? ''}'
                .trim(),
            e.value,
          ),
      ],
      rankedEmpty: 'No customers waiting',
      extra: [
        KitCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const KitCardTitle('Waiting by customer'),
              const SizedBox(height: 10),
              RankedBars(
                rows: [
                  for (final e in customerRanked.take(8))
                    (e.key, '${e.value}', e.value),
                ],
                emptyText: 'No customers waiting',
              ),
            ],
          ),
        ),
      ],
      sections: [
        _SectionSpec(
          title: 'ቀሪ እቃ',
          firstColumn: 'Customer',
          columns: const ['Item', 'Waiting', 'Since'],
          rows: rows,
          emptyText: 'No customers waiting to collect',
        ),
      ],
    );
  }

  static const _monthNames = [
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

  static String _monthLabel(DateTime month) =>
      '${_monthNames[month.month - 1]} ${month.year}';

  /// Print model for the currently visible tab (null while it is loading).
  ReportTabPrintModel? buildCurrentTabPrintModel() {
    final tabs = _visibleTabs;
    if (tabs.isEmpty) return null;
    final tab = tabs[_selectedIndex.clamp(0, tabs.length - 1)];
    final data = _cache[tab];
    if (data == null) return null;
    final range = _periodController.range;
    return ReportTabPrintModel(
      title: 'Reports — ${_tabLabel(tab)}',
      subtitle: '${_shortDate(range.start)} – ${_shortDate(range.end)}',
      tiles: [for (final kpi in data.kpis) MapEntry(kpi.label, kpi.value)],
      sections: [
        for (final section in data.sections)
          ReportPrintSection(
            title: section.title,
            columns: ['', ...section.columns],
            rows: [
              for (final row in section.rows) [row.primary, ...row.values],
            ],
          ),
      ],
    );
  }

  Future<void> _openMonthlyReport() async {
    final now = DateTime.now();
    final months = [
      for (var i = 1; i <= 24; i++) DateTime(now.year, now.month - i, 1),
    ];
    var selected = months.first;
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          scrollable: true,
          title: const Text('Monthly report'),
          content: DropdownButtonFormField<DateTime>(
            isExpanded: true,
            initialValue: selected,
            decoration: const InputDecoration(labelText: 'Month'),
            items: [
              for (final month in months)
                DropdownMenuItem(
                  value: month,
                  child: Text(_monthLabel(month)),
                ),
            ],
            onChanged: (value) {
              if (value != null) setDialogState(() => selected = value);
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop('save'),
              child: const Text('Save PDF'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop('print'),
              child: const Text('Print'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    try {
      final model = await loadMonthlyReport(
        month: selected,
        currentUser: widget.currentUser,
        reporting: widget.reporting,
        saleRepository: widget.saleRepository,
        credit: widget.credit,
        directPurchases: widget.directPurchases,
        inventory: widget.inventory,
        stockOperations: widget.stockOperations,
        bulkOrders: widget.bulkOrders,
        shiftRepository: widget.shiftRepository,
      );
      final header = await loadPrintHeader();
      final fileName = printFileName(
        'MonthlyReport',
        '${selected.year}-${selected.month.toString().padLeft(2, '0')}',
        date: selected,
      );
      if (action == 'save') {
        final doc = await buildMonthlyReportPrint(model: model, header: header);
        await savePdfFile(await doc.save(), fileName);
      } else {
        await Printing.layoutPdf(
          onLayout: (format) async {
            final doc = await buildMonthlyReportPrint(
              model: model,
              header: header,
            );
            return doc.save();
          },
          name: fileName,
        );
      }
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Monthly report not printed',
        detail: friendlyError(e),
      );
    }
  }

  Widget _sectionTable(_SectionSpec section) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 8, top: 4),
          child: Text(
            section.title,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 14,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
        LinesTable(
          columns: [
            LinesTableColumn(section.firstColumn, flex: 3),
            for (final col in section.columns)
              LinesTableColumn(col, flex: 2, align: TextAlign.right),
          ],
          rowCount: section.rows.length,
          emptyText: section.emptyText,
          cells: (i) {
            final row = section.rows[i];
            return [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    row.primary,
                    style: TextStyle(
                      color: AppDesign.textStrong,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  if ((row.secondary ?? '').isNotEmpty)
                    Text(
                      row.secondary!,
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 11.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                ],
              ),
              for (final value in row.values)
                Text(
                  value,
                  textAlign: TextAlign.right,
                  style: AppDesign.data(
                    fontSize: 13,
                    weight: FontWeight.w600,
                    color: AppDesign.textStrong,
                  ),
                ),
            ];
          },
          phoneRow: (i) {
            final row = section.rows[i];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${i + 1}. ${row.primary}',
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                if ((row.secondary ?? '').isNotEmpty)
                  Text(
                    row.secondary!,
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 11.5,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 12,
                  runSpacing: 2,
                  children: [
                    for (var c = 0; c < section.columns.length; c++)
                      Text(
                        '${section.columns[c]}: '
                        '${c < row.values.length ? row.values[c] : ''}',
                        style: TextStyle(
                          color: AppDesign.textSecondary,
                          fontSize: 12,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildTab(_ReportTab tab) {
    final data = _cache[tab];
    if (data == null) {
      final error = _errors[tab];
      if (error != null && !_loading.contains(tab)) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  error,
                  textAlign: TextAlign.center,
                  style: DataTypography.bodyMuted,
                ),
              ),
              TextButton(
                onPressed: () => _loadTab(tab),
                child: const Text('Retry'),
              ),
            ],
          ),
        );
      }
      // Inline progress inside the tab, never a blank full-screen spinner.
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    final showChart = !data.hideChart && data.bars.isNotEmpty;
    final chartCard = KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KitCardTitle(data.chartTitle),
          const SizedBox(height: 10),
          BestDayBars(
            bars: data.bars,
            emptyText: data.rankedEmpty,
          ),
        ],
      ),
    );
    final rankedCard = KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KitCardTitle(data.rankedTitle),
          const SizedBox(height: 10),
          RankedBars(rows: data.ranked, emptyText: data.rankedEmpty),
        ],
      ),
    );

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isPhone(context) && data.kpis.isNotEmpty)
            PhoneStats(
              hero: PhoneHero(
                label: data.kpis.first.label,
                value: data.kpis.first.value,
                sub: data.kpis.first.caption,
                color: data.kpis.first.valueColor,
              ),
              [
                for (final kpi in data.kpis.skip(1))
                  PhoneRow(
                    kpi.label,
                    plain: true,
                    value: kpi.value,
                    sub: kpi.caption,
                    valueColor: kpi.valueColor,
                  ),
              ],
            )
          else
          KpiGrid(
            children: [
              for (final kpi in data.kpis)
                KpiLetterTile(
                  letter: kpi.letter,
                  label: kpi.label,
                  value: kpi.value,
                  caption: kpi.caption,
                  tone: kpi.tone,
                  valueColor: kpi.valueColor,
                ),
            ],
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth >= 760) {
                return IntrinsicHeight(child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showChart) ...[
                      Expanded(child: chartCard),
                      const SizedBox(width: 12),
                    ],
                    Expanded(child: rankedCard),
                  ],
                ));
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (showChart) ...[
                    chartCard,
                    const SizedBox(height: 12),
                  ],
                  rankedCard,
                ],
              );
            },
          ),
          for (final extra in data.extra) ...[
            const SizedBox(height: 12),
            extra,
          ],
          for (final section in data.sections) ...[
            const SizedBox(height: 12),
            _sectionTable(section),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tabs = _visibleTabs;
    final index = _selectedIndex.clamp(0, tabs.length - 1);
    final selected = tabs[index];
    final tabPrintModel = buildCurrentTabPrintModel();
    final phone = MediaQuery.sizeOf(context).width < 600;
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(
        title: 'Reports',
        showBack: false,
        actions: [
          if (_canSeeCosts && !phone)
            RoundIconButton(
              icon: CupertinoIcons.doc_text,
              tooltip: 'Monthly report',
              onTap: _openMonthlyReport,
            ),
          PeriodButton(controller: _periodController),
          RefreshButton(onRefresh: loadReports),
          // On a phone the app bar is tight: the same print actions live in
          // the ⋮ menu, so only the icon is hidden there.
          if (tabPrintModel != null && !phone)
            PrintActions(
              tooltip: 'Print tab',
              fileName: printFileName(
                'Report_${_tabLabel(selected)}',
                'tab',
              ),
              buildDocument: () async => buildReportTabPrint(
                model: tabPrintModel,
                header: await loadPrintHeader(),
              ),
            ),
          MoreMenu(
            items: [
              if (tabPrintModel != null) ...[
                MoreMenuItem(
                  label: 'Print this report',
                  onTap: () => printDocument(
                    context,
                    () async => buildReportTabPrint(
                      model: tabPrintModel,
                      header: await loadPrintHeader(),
                    ),
                    printFileName('Report_${_tabLabel(selected)}', 'tab'),
                  ),
                ),
                MoreMenuItem(
                  label: 'Save as PDF',
                  onTap: () => savePdfDocument(
                    context,
                    () async => buildReportTabPrint(
                      model: tabPrintModel,
                      header: await loadPrintHeader(),
                    ),
                    printFileName('Report_${_tabLabel(selected)}', 'tab'),
                  ),
                ),
              ],
              if (_canSeeCosts)
                MoreMenuItem(label: 'Monthly report…', onTap: _openMonthlyReport),
            ],
          ),
        ],
      ),
      body: AppBackground(
        child: Column(
          children: [
            const SizedBox(height: 8),
            AppPillBar(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              items: [for (final tab in tabs) AppPillItem(_tabLabel(tab))],
              selectedIndex: index,
              onSelect: (i) {
                setState(() => _selectedIndex = i);
                _loadTab(tabs[i]);
              },
            ),
            const SizedBox(height: 8),
            Expanded(child: _buildTab(selected)),
          ],
        ),
      ),
    );
  }
}

/// "How customers paid": one stacked horizontal bar (Cash / Bank / Credit)
/// with a legend carrying the amounts.
class _PaymentBarCard extends StatelessWidget {
  final int cash;
  final int bank;
  final int credit;

  const _PaymentBarCard({
    required this.cash,
    required this.bank,
    required this.credit,
  });

  @override
  Widget build(BuildContext context) {
    final total = cash + bank + credit;
    Widget seg(int amount, Color color) {
      if (amount <= 0 || total <= 0) return const SizedBox.shrink();
      return Expanded(flex: amount, child: Container(color: color));
    }

    Widget legend(String label, int amount, Color color) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 10,
          height: 10,
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(3),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          '$label ${formatMoney(amount)}',
          style: TextStyle(
            color: AppDesign.textSecondary,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      ],
    );

    return KitCard(
      key: const ValueKey('reports_payment_bar'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('How customers paid'),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              height: 14,
              child: total <= 0
                  ? Container(color: AppDesign.headerTint)
                  : Row(
                      children: [
                        seg(cash, AppDesign.primary),
                        seg(bank, AppDesign.blue),
                        seg(credit, AppDesign.amountAmber),
                      ],
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              legend('Cash', cash, AppDesign.primary),
              legend('Bank', bank, AppDesign.blue),
              legend('Loan', credit, AppDesign.amountAmber),
            ],
          ),
        ],
      ),
    );
  }
}
