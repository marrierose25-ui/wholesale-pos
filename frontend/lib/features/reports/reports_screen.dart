import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:printing/printing.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/auth/features.dart';
import '../../core/printing/monthly_report_loader.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/printing/save_pdf.dart';
import '../../core/printing/templates/monthly_report_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Reports (Task 3.3): pill tabs over the reporting contract — Sales,
/// Purchases, Inventory, Profit & Loss (cost_profit only) and Credit.
///
/// Each tab loads lazily when first opened and keeps its data until the
/// shared period changes; a period change clears the cache and reloads only
/// the visible tab. Every number comes from a contract method implemented by
/// both the Sqflite and cloud backends, so the web shows the same figures.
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

  /// Phase 5: bulk-orders report tab; visible when the backend exposes it.
  final BulkOrderRepository? bulkOrders;

  /// Register shifts for the monthly report.
  final ShiftRepository? shiftRepository;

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
  });

  @override
  State<ReportsScreen> createState() => ReportsScreenState();
}

enum _ReportTab { sales, purchases, inventory, profit, credit, bulkOrders }

String _tabLabel(_ReportTab tab) {
  switch (tab) {
    case _ReportTab.sales:
      return 'Sales';
    case _ReportTab.purchases:
      return 'Purchases';
    case _ReportTab.inventory:
      return 'Inventory';
    case _ReportTab.profit:
      return 'Profit & Loss';
    case _ReportTab.credit:
      return 'Credit';
    case _ReportTab.bulkOrders:
      return 'Bulk orders';
  }
}

class _KpiSpec {
  final IconData icon;
  final String label;
  final String value;
  final Color accent;
  const _KpiSpec(this.icon, this.label, this.value, this.accent);
}

class _SectionSpec {
  final String title;
  final List<String> columns;
  final List<DataListRow> rows;
  final String emptyText;
  const _SectionSpec({
    required this.title,
    required this.columns,
    required this.rows,
    this.emptyText = 'Nothing to show',
  });
}

class _TabData {
  final List<_KpiSpec> kpis;
  final List<_SectionSpec> sections;
  const _TabData(this.kpis, this.sections);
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
    _ReportTab.credit,
    if (widget.bulkOrders != null) _ReportTab.bulkOrders,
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
  Future<void> loadReports() async {
    final tabs = _visibleTabs;
    final index = _selectedIndex.clamp(0, tabs.length - 1);
    final tab = tabs[index];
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
      final data = await _loadData(tab, _periodController.range);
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
      case _ReportTab.credit:
        return _loadCredit();
      case _ReportTab.bulkOrders:
        return _loadBulkOrders(range);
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
      minorUnits == null ? '—' : MoneyUtils.formatBr(minorUnits);

  static String _percent(int? basisPoints) =>
      basisPoints == null ? '—' : '${(basisPoints / 100).toStringAsFixed(1)}%';

  static String _shortDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/'
      '${d.month.toString().padLeft(2, '0')}/'
      '${(d.year % 100).toString().padLeft(2, '0')}';

  static String _qty(int milliunits) => MoneyUtils.milliunitsToString(milliunits);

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
        agg.qty += item.stockQuantityMilliunits ?? 0;
        agg.amount += item.lineTotalMinorUnits;
      }
    }
    return byProduct;
  }

  /// Bought quantities and amounts per product from direct purchases and
  /// posted goods receipts in the period.
  Future<({Map<String, _ProductAgg> byProduct, int totalAmount, int lines})>
  _boughtByProduct(DateRange range) async {
    final byProduct = <String, _ProductAgg>{};
    var totalAmount = 0;
    var lines = 0;
    final direct = widget.directPurchases;
    if (direct != null) {
      try {
        final purchases = await direct.getPurchases(limit: 200);
        for (final purchase in purchases) {
          if (!range.contains(purchase.purchasedAt)) continue;
          final purchaseLines = purchase.lines.isNotEmpty
              ? purchase.lines
              : await direct.getPurchaseLines(purchase.id);
          for (final line in purchaseLines) {
            lines += 1;
            final amount = line.lineTotalMinorUnits;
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
          for (final line in receiptLines) {
            lines += 1;
            final amount =
                (line.quantityMilliunits * line.unitCostMinorUnits + 500) ~/
                1000;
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
        }
      } catch (_) {
        // A failed receipt read keeps the direct-purchase side intact.
      }
    }
    return (byProduct: byProduct, totalAmount: totalAmount, lines: lines);
  }

  static String? _topByQty(Map<String, _ProductAgg> byProduct) {
    _ProductAgg? best;
    for (final agg in byProduct.values) {
      if (best == null || agg.qty > best.qty) best = agg;
    }
    return best?.name;
  }

  Future<_TabData> _loadSales(DateRange range) async {
    final sales = await _completedSales(range);
    var totalAmount = 0;
    var itemsSold = 0;
    var creditSales = 0;
    final customerTotals = <String, int>{};
    final byProduct = <String, _ProductAgg>{};
    for (final sale in sales) {
      totalAmount += sale.totalMinorUnits;
      creditSales += sale.loanMinorUnits;
      final customer = (sale.customerName ?? '').trim();
      if (customer.isNotEmpty) {
        customerTotals[customer] =
            (customerTotals[customer] ?? 0) + sale.totalMinorUnits;
      }
      for (final item in sale.items) {
        itemsSold += item.stockQuantityMilliunits ?? 0;
        final agg = byProduct.putIfAbsent(
          item.productId,
          () => _ProductAgg(item.productId, item.productNameSnapshot),
        );
        agg.qty += item.stockQuantityMilliunits ?? 0;
        agg.amount += item.lineTotalMinorUnits;
      }
    }
    String topCustomer = '—';
    var topTotal = -1;
    customerTotals.forEach((name, total) {
      if (total > topTotal) {
        topTotal = total;
        topCustomer = name;
      }
    });

    final productRows = <DataListRow>[];
    final sortedProducts = byProduct.values.toList()
      ..sort((a, b) => b.amount.compareTo(a.amount));
    for (final agg in sortedProducts) {
      final product = await _product(agg.productId);
      productRows.add(
        DataListRow(
          primary: agg.name,
          secondary: product?.code,
          values: [_qty(agg.qty), MoneyUtils.formatBr(agg.amount)],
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

    return _TabData(
      [
        _KpiSpec(
          CupertinoIcons.money_dollar_circle,
          'Total sales amount',
          MoneyUtils.formatBr(totalAmount),
          AppDesign.primary,
        ),
        _KpiSpec(
          CupertinoIcons.cube_box,
          'Items sold',
          _qty(itemsSold),
          AppDesign.blue,
        ),
        _KpiSpec(
          CupertinoIcons.list_bullet,
          'Sales count',
          '${sales.length}',
          AppDesign.blue,
        ),
        _KpiSpec(
          CupertinoIcons.creditcard,
          'Credit sales',
          MoneyUtils.formatBr(creditSales),
          AppDesign.warning,
        ),
        _KpiSpec(
          CupertinoIcons.person_2,
          'Top customer',
          topCustomer,
          AppDesign.success,
        ),
      ],
      [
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
    final rows = <DataListRow>[];
    final sorted = bought.byProduct.values.toList()
      ..sort((a, b) => b.amount.compareTo(a.amount));
    for (final agg in sorted) {
      final product = await _product(agg.productId);
      rows.add(
        DataListRow(
          primary: agg.name,
          secondary: product?.code,
          values: [_qty(agg.qty), MoneyUtils.formatBr(agg.amount)],
        ),
      );
    }
    return _TabData(
      [
        _KpiSpec(
          CupertinoIcons.money_dollar_circle,
          'Total purchased',
          MoneyUtils.formatBr(bought.totalAmount),
          AppDesign.primary,
        ),
        _KpiSpec(
          CupertinoIcons.list_bullet,
          'Lines',
          '${bought.lines}',
          AppDesign.blue,
        ),
        _KpiSpec(
          CupertinoIcons.cube_box,
          'Most bought',
          _topByQty(bought.byProduct) ?? '—',
          AppDesign.success,
        ),
      ],
      [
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
    final bought = await _boughtByProduct(range);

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
    String? highestValueItem;
    var highestValue = -1;
    final rows = <DataListRow>[];
    final sortedItems = [...items]
      ..sort((a, b) => b.totalOnHandMilliunits.compareTo(a.totalOnHandMilliunits));
    for (final item in sortedItems) {
      final avgCostMm = item.product.avgCostMm;
      final value = avgCostMm == null
          ? null
          : CostMath.valueMinor(item.totalOnHandMilliunits, avgCostMm);
      if (value != null) {
        stockValue += value;
        if (value > highestValue) {
          highestValue = value;
          highestValueItem = item.product.name;
        }
      }
      rows.add(
        DataListRow(
          primary: item.product.name,
          secondary: item.product.code,
          values: [
            _qty(item.totalOnHandMilliunits),
            if (canCosts) ...[
              avgCostMm == null
                  ? '—'
                  : MoneyUtils.formatBr(
                      CostMath.priceForUnitMinor(avgCostMm, 1000),
                    ),
              _money(value),
            ],
          ],
        ),
      );
    }

    return _TabData(
      [
        _KpiSpec(
          CupertinoIcons.arrow_up_right,
          'Most sold',
          _topByQty(sold) ?? '—',
          AppDesign.blue,
        ),
        _KpiSpec(
          CupertinoIcons.arrow_down_left,
          'Most bought',
          _topByQty(bought.byProduct) ?? '—',
          AppDesign.success,
        ),
        if (canCosts) ...[
          _KpiSpec(
            CupertinoIcons.money_dollar_circle,
            'Stock value',
            MoneyUtils.formatBr(stockValue),
            AppDesign.primary,
          ),
          _KpiSpec(
            CupertinoIcons.chart_bar,
            'Highest value item',
            highestValueItem ?? '—',
            AppDesign.warning,
          ),
        ],
      ],
      [
        _SectionSpec(
          title: 'By product',
          columns: canCosts
              ? const ['On hand', 'Avg cost', 'Value']
              : const ['On hand'],
          rows: rows,
          emptyText: 'No stock yet',
        ),
      ],
    );
  }

  Future<_TabData> _loadProfit(DateRange range) async {
    final reporting = widget.reporting!;
    final user = widget.currentUser.id;
    ProfitSummary? summary;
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
          values: [_qty(loss.qtyMilliunits), MoneyUtils.formatBr(loss.lossMinor)],
        ),
    ];

    return _TabData(
      [
        _KpiSpec(
          CupertinoIcons.money_dollar_circle,
          'Revenue',
          MoneyUtils.formatBr(summary?.revenueMinor ?? 0),
          AppDesign.primary,
        ),
        _KpiSpec(
          CupertinoIcons.cube_box,
          'Cost',
          _money(summary?.costMinor),
          AppDesign.blue,
        ),
        _KpiSpec(
          CupertinoIcons.chart_bar,
          'Gross profit',
          _money(summary?.grossProfitMinor),
          AppDesign.primary,
        ),
        _KpiSpec(
          CupertinoIcons.arrow_down_circle,
          'Stock loss',
          MoneyUtils.formatBr(summary?.stockLossMinor ?? 0),
          AppDesign.danger,
        ),
        _KpiSpec(
          CupertinoIcons.money_dollar_circle,
          'Net profit',
          _money(summary?.netProfitMinor),
          AppDesign.primary,
        ),
        _KpiSpec(
          CupertinoIcons.percent,
          'Margin',
          _percent(summary?.marginBasisPoints),
          AppDesign.primary,
        ),
      ],
      [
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

  Future<_TabData> _loadCredit() async {
    final credit = widget.credit;
    List<CustomerCredit> credits = const [];
    List<CreditRepayment> repayments = const [];
    if (credit != null) {
      try {
        credits = await credit.listCustomerCredits();
      } catch (_) {
        credits = const [];
      }
      try {
        repayments = await credit.listRepayments();
      } catch (_) {
        repayments = const [];
      }
    }
    var totalOwed = 0;
    var owingCount = 0;
    final lastPayment = <String, DateTime>{};
    for (final repayment in repayments) {
      final previous = lastPayment[repayment.customerId];
      if (previous == null || repayment.createdAt.isAfter(previous)) {
        lastPayment[repayment.customerId] = repayment.createdAt;
      }
    }
    final rows = <DataListRow>[];
    for (final entry in credits) {
      if (entry.outstandingMinorUnits > 0) {
        totalOwed += entry.outstandingMinorUnits;
        owingCount += 1;
      }
      final last = lastPayment[entry.customer.id];
      rows.add(
        DataListRow(
          primary: entry.customer.name,
          secondary: entry.customer.phone,
          values: [
            MoneyUtils.formatBr(entry.outstandingMinorUnits),
            last == null ? '—' : _shortDate(last),
          ],
        ),
      );
    }
    return _TabData(
      [
        _KpiSpec(
          CupertinoIcons.money_dollar_circle,
          'Total owed',
          MoneyUtils.formatBr(totalOwed),
          AppDesign.danger,
        ),
        _KpiSpec(
          CupertinoIcons.person_2,
          'Customers owing',
          '$owingCount',
          AppDesign.warning,
        ),
      ],
      [
        _SectionSpec(
          title: 'By customer',
          columns: const ['Owed', 'Last payment'],
          rows: rows,
          emptyText: 'No customers yet',
        ),
      ],
    );
  }

  Future<_TabData> _loadBulkOrders(DateRange range) async {
    final report = await widget.bulkOrders!.report(
      from: range.start,
      to: range.end,
    );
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
            _money(r.balanceMinorUnits),
          ],
        ),
    ];
    return _TabData(
      [
        _KpiSpec(
          CupertinoIcons.doc_text,
          'Orders',
          '${report.orderCount}',
          AppDesign.primary,
        ),
        _KpiSpec(
          CupertinoIcons.money_dollar_circle,
          'Items total',
          _money(report.itemsTotalMinorUnits),
          AppDesign.success,
        ),
        _KpiSpec(
          CupertinoIcons.arrow_down_doc,
          "Workers' price collected",
          _money(report.workersPaidMinorUnits),
          AppDesign.blue,
        ),
        _KpiSpec(
          CupertinoIcons.exclamationmark_circle,
          'Unpaid balance',
          _money(report.unpaidBalanceMinorUnits),
          AppDesign.warning,
        ),
      ],
      [
        _SectionSpec(
          title: 'Orders',
          columns: const ['Items', 'Paid', 'Balance'],
          rows: rows,
          emptyText: 'No bulk orders in this period',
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
          title: const Text('Monthly report'),
          content: DropdownButtonFormField<DateTime>(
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
    final messenger = ScaffoldMessenger.of(context);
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
      messenger.showSnackBar(
        SnackBar(content: Text(friendlyError(e))),
      );
    }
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

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KpiGrid(
            children: [
              for (final kpi in data.kpis)
                KpiTile(
                  icon: kpi.icon,
                  label: kpi.label,
                  value: kpi.value,
                  accent: kpi.accent,
                ),
            ],
          ),
          for (final section in data.sections) ...[
            const SizedBox(height: 12),
            SectionCard(
              title: section.title,
              child: DataList(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                columns: section.columns,
                rows: section.rows,
                emptyText: section.emptyText,
              ),
            ),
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
        actions: [
          if (_canSeeCosts && !phone)
            RoundIconButton(
              icon: CupertinoIcons.printer,
              tooltip: 'Monthly report',
              onTap: _openMonthlyReport,
            ),
          PeriodButton(controller: _periodController),
          if (tabPrintModel != null)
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
              if (_canSeeCosts)
                MoreMenuItem(label: 'Monthly report', onTap: _openMonthlyReport),
              MoreMenuItem(label: 'Refresh', onTap: loadReports),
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
