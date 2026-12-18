import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/auth/features.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import 'sales_by_day_screen.dart';

import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';

/// Dashboard (Task 3.2) — the data-screen kit from Task 3.1 over the
/// reporting contract: KPI grid, a compact revenue/profit bar chart and the
/// top-items list. Every number comes from [ReportingRepository] (Task 2.1)
/// and the existing dashboard stats; the screen runs no SQL.
class DashboardScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User currentUser;

  /// The reporting contract (dashboard stats, revenue trend, profit reports,
  /// inventory value). When null the screen falls back to the sale
  /// repository's compatibility delegates and skips cost-aware figures.
  final ReportingRepository? reporting;

  /// Credit directory used for the "Credit collected" KPI (repayments in the
  /// period). Optional so tests and partial backends still render.
  final CreditRepository? creditRepository;

  /// Stock operations repository used for the low-stock count tile. The tile
  /// only appears when the repository is present and the user holds the
  /// `inventory` tick.
  final StockOperationsRepository? stockOperationsRepository;

  /// Switches the shell to the Inventory destination when the low-stock tile
  /// is tapped.
  final VoidCallback? onOpenInventory;

  /// Phase 4: enables the "Waiting pickup" tile when the backend exposes the
  /// collect-later ledger and the account holds the `pickups` tick.
  final PickupRepository? pickupRepository;
  final VoidCallback? onOpenPickups;

  /// Phase 5: enables the "Bulk orders unpaid" tile (owners only) when the
  /// backend exposes the bulk-order ledger.
  final BulkOrderRepository? bulkOrderRepository;

  /// Lets the sale preview offer Edit items / Return items.
  final PosInventoryRepository? posInventoryRepository;
  final VoidCallback? onOpenBulkOrders;

  const DashboardScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
    this.reporting,
    this.creditRepository,
    this.stockOperationsRepository,
    this.onOpenInventory,
    this.pickupRepository,
    this.onOpenPickups,
    this.bulkOrderRepository,
    this.posInventoryRepository,
    this.onOpenBulkOrders,
  });

  @override
  State<DashboardScreen> createState() => DashboardScreenState();
}

class DashboardScreenState extends State<DashboardScreen> {
  Map<String, int> _stats = {};
  Map<String, int> _prevStats = {};
  ProfitSummary? _profit;
  InventoryValue? _inventoryValue;
  late Future<List<WaitingPickupOrder>> _waitingPickupsFuture;
  List<ItemProfit> _topProfit = const [];
  List<Map<String, dynamic>> _topSales = const [];
  List<DataBarPoint> _revenueBars = const [];
  List<DataBarPoint>? _profitOverlay;
  bool _isLoading = true;
  String? _error;

  final PeriodController _periodController = PeriodController();

  /// Watches for the local calendar date changing so "Today" rolls over at
  /// midnight without deleting or resetting anything — totals are recomputed
  /// by date filtering.
  Timer? _midnightWatcher;
  DateTime _watchedDate = DateTime.now();

  @override
  void initState() {
    super.initState();
    _waitingPickupsFuture =
        widget.pickupRepository?.listWaiting() ?? Future.value(const []);
    _periodController.addListener(_onPeriodChanged);
    loadDashboard();
    _midnightWatcher = Timer.periodic(const Duration(minutes: 1), (_) {
      final now = DateTime.now();
      if (now.year != _watchedDate.year ||
          now.month != _watchedDate.month ||
          now.day != _watchedDate.day) {
        _watchedDate = now;
        if (_periodController.preset == DataPeriodPreset.today ||
            _periodController.preset == DataPeriodPreset.yesterday) {
          loadDashboard(silent: true);
        }
      }
    });
  }

  @override
  void dispose() {
    _midnightWatcher?.cancel();
    _periodController.removeListener(_onPeriodChanged);
    _periodController.dispose();
    super.dispose();
  }

  void _onPeriodChanged() {
    loadDashboard();
  }

  bool get _canSeeCosts =>
      canSeeCosts(widget.currentUser) && widget.reporting != null;

  Future<Map<String, int>> _statsFor(DateRange? period) {
    final reporting = widget.reporting;
    if (reporting != null) {
      return reporting.getDashboardStats(
        userId: widget.currentUser.id,
        period: period,
      );
    }
    return widget.saleRepository.getDashboardStats(
      userId: widget.currentUser.id,
      period: period,
    );
  }

  Future<List<Map<String, dynamic>>> _trendFor(DateRange range) {
    final reporting = widget.reporting;
    if (reporting != null) {
      return reporting.getRevenueTrend(range, userId: widget.currentUser.id);
    }
    return widget.saleRepository.getRevenueTrend(
      range,
      userId: widget.currentUser.id,
    );
  }

  Future<List<Map<String, dynamic>>> _productSummaryFor(DateRange range) {
    final reporting = widget.reporting;
    if (reporting != null) {
      return reporting.getProductSalesSummary(
        userId: widget.currentUser.id,
        period: range,
      );
    }
    return widget.saleRepository.getProductSalesSummary(
      userId: widget.currentUser.id,
      period: range,
    );
  }

  /// Today shows the last 7 days; longer periods are capped at 31 bars.
  DateRange _chartRange(DateRange selected) {
    if (_periodController.preset == DataPeriodPreset.today) {
      final today = _periodController.today;
      return DateRange(
        start: DateTime(today.year, today.month, today.day - 6),
        end: DateTime(today.year, today.month, today.day + 1),
      );
    }
    final days = selected.end.difference(selected.start).inDays;
    if (days <= 31) return selected;
    return DateRange(
      start: DateTime(
        selected.end.year,
        selected.end.month,
        selected.end.day - 31,
      ),
      end: selected.end,
    );
  }

  Future<void> loadDashboard({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }

    final user = widget.currentUser;
    final range = _periodController.range;
    final duration = range.end.difference(range.start);
    final previousRange = DateRange(
      start: range.start.subtract(duration),
      end: range.start,
    );

    try {
      final stats = await _statsFor(range);
      final prevStats = await _statsFor(previousRange);

      // Revenue per day (and, with cost_profit, profit as a second series).
      final chartRange = _chartRange(range);
      final totalsByDay = <DateTime, int>{};
      try {
        final trend = await _trendFor(chartRange);
        for (final row in trend) {
          final day = DateTime.tryParse(row['day']?.toString() ?? '');
          if (day == null) continue;
          totalsByDay[DateTime(day.year, day.month, day.day)] =
              (row['total'] as num?)?.toInt() ?? 0;
        }
      } catch (_) {
        totalsByDay.clear();
      }
      final bars = <DataBarPoint>[];
      for (
        var day = chartRange.start;
        day.isBefore(chartRange.end);
        day = DateTime(day.year, day.month, day.day + 1)
      ) {
        bars.add(DataBarPoint(day: day, valueMinor: totalsByDay[day] ?? 0));
      }

      final canCosts = _canSeeCosts;
      ProfitSummary? profit;
      InventoryValue? inventoryValue;
      List<ItemProfit> topProfit = const [];
      List<Map<String, dynamic>> topSales = const [];
      List<DataBarPoint>? overlay;

      if (canCosts) {
        final reporting = widget.reporting!;
        try {
          profit = await reporting.profitSummary(
            from: range.start,
            to: range.end,
            userId: user.id,
          );
        } catch (_) {
          profit = null;
        }
        try {
          inventoryValue = await reporting.inventoryValue(userId: user.id);
        } catch (_) {
          inventoryValue = null;
        }
        try {
          topProfit = await reporting.itemProfit(
            from: range.start,
            to: range.end,
            limit: 5,
            sort: ItemProfitSort.profit,
            userId: user.id,
          );
        } catch (_) {
          topProfit = const [];
        }
        try {
          final days = await reporting.profitByDay(
            from: chartRange.start,
            to: chartRange.end,
            userId: user.id,
          );
          final byDay = {
            for (final d in days)
              DateTime(d.day.year, d.day.month, d.day.day): d,
          };
          overlay = [
            for (final bar in bars)
              DataBarPoint(
                day: bar.day,
                valueMinor: byDay[bar.day]?.grossProfitMinor ?? 0,
              ),
          ];
        } catch (_) {
          overlay = null;
        }
      } else {
        try {
          topSales = await _productSummaryFor(range);
        } catch (_) {
          topSales = const [];
        }
      }

      if (!mounted) return;
      setState(() {
        _stats = stats;
        _prevStats = prevStats;
        _profit = profit;
        _inventoryValue = inventoryValue;
        _topProfit = topProfit;
        _topSales = topSales;
        _revenueBars = bars;
        _profitOverlay = overlay;
        _isLoading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = friendlyError(e);
      });
    }
  }

  /// Opens the unified Sales History (the "Completed Sales" drill-down): every
  /// day's sales, searchable, each day opening its individual receipts.
  void _openCompletedSalesByDay() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SalesByDayScreen(
          saleRepository: widget.saleRepository,
          currentUser: widget.currentUser,
          pickupRepository: widget.pickupRepository,
          creditRepository: widget.creditRepository,
          inventoryRepository: widget.posInventoryRepository,
          onSaleVoided: () => loadDashboard(silent: true),
        ),
      ),
    );
  }

  Future<void> _openDay(DateTime day) async {
    try {
      final range = DateRange(
        start: day,
        end: DateTime(day.year, day.month, day.day + 1),
      );
      final sales = await widget.saleRepository.getSales(
        userId: widget.currentUser.id,
        period: range,
        status: 'ALL',
      );
      if (!mounted) return;
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => DaySalesScreen(
            saleRepository: widget.saleRepository,
            currentUser: widget.currentUser,
            creditRepository: widget.creditRepository,
            pickupRepository: widget.pickupRepository,
            inventoryRepository: widget.posInventoryRepository,
            day: day,
            sales: sales,
            onVoided: () => loadDashboard(silent: true),
          ),
        ),
      );
    } catch (_) {
      // No history permission or a failed read: the tap is a no-op.
    }
  }

  String? _changeCaption(int current, String key) {
    final previous = _prevStats[key];
    if (previous == null || previous <= 0) return null;
    final percent = ((current - previous) / previous * 100).round();
    final sign = percent > 0 ? '+' : '';
    return '$sign$percent% $_comparisonSuffix';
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

  String _moneyOrDash(int? minorUnits) =>
      minorUnits == null ? '—' : MoneyUtils.formatBr(minorUnits);

  String _percentOrDash(int? basisPoints) =>
      basisPoints == null ? '—' : '${(basisPoints / 100).toStringAsFixed(1)}%';

  /// Phase 4 adds "Waiting pickup"; Phase 5 adds "Bulk orders unpaid".
  List<Widget> _phase45KpiTiles() {
    final tiles = <Widget>[];
    final repo = widget.pickupRepository;
    if (repo != null && widget.currentUser.can('pickups')) {
      tiles.add(
        FutureBuilder<List<WaitingPickupOrder>>(
          future: _waitingPickupsFuture,
          builder: (context, snapshot) => KpiTile(
            icon: CupertinoIcons.cube_box,
            label: 'Waiting pickup',
            value: snapshot.hasData ? '${snapshot.data!.length}' : '—',
            onTap: widget.onOpenPickups,
          ),
        ),
      );
    }
    final bulk = widget.bulkOrderRepository;
    if (bulk != null && widget.currentUser.role == 'OWNER') {
      tiles.add(
        FutureBuilder<List<BulkOrder>>(
          future: bulk.list(),
          builder: (context, snapshot) {
            final unpaid = snapshot.data
                ?.where((o) => o.isOpen && o.isChecked && o.balance > 0)
                .toList();
            final balance = unpaid?.fold<int>(
              0,
              (sum, o) => sum + o.itemsBalance,
            );
            return KpiTile(
              icon: CupertinoIcons.doc_text,
              label: 'Bulk orders unpaid',
              value: unpaid == null
                  ? '—'
                  : '${unpaid.length} · '
                        '${MoneyUtils.formatBr(balance ?? 0)}',
              onTap: widget.onOpenBulkOrders,
            );
          },
        ),
      );
    }
    return tiles;
  }

  List<Widget> _buildKpiTiles() {
    final revenue = _stats['revenue'] ?? 0;
    final salesCount = _stats['sales_count'] ?? 0;
    final cash = _stats['cash_revenue'] ?? 0;
    final bank = _stats['bank_revenue'] ?? 0;
    final tiles = <Widget>[
      KpiTile(
        icon: CupertinoIcons.money_dollar_circle,
        label: 'Revenue',
        value: MoneyUtils.formatBr(revenue),
        caption: _changeCaption(revenue, 'revenue'),
        accent: AppDesign.primary,
      ),
      KpiTile(
        icon: CupertinoIcons.list_bullet,
        label: 'Sales count',
        value: '$salesCount',
        caption: _changeCaption(salesCount, 'sales_count'),
        accent: AppDesign.blue,
        onTap: _openCompletedSalesByDay,
      ),
      KpiTile(
        icon: CupertinoIcons.creditcard,
        label: 'Cash collected',
        value: MoneyUtils.formatBr(cash),
        caption: _changeCaption(cash, 'cash_revenue'),
        accent: AppDesign.blue,
      ),
      KpiTile(
        icon: CupertinoIcons.building_2_fill,
        label: 'Bank collected',
        value: MoneyUtils.formatBr(bank),
        caption: _changeCaption(bank, 'bank_revenue'),
        accent: AppDesign.blue,
      ),
    ];

    if (_canSeeCosts) {
      final profit = _profit;
      tiles.addAll([
        KpiTile(
          icon: CupertinoIcons.percent,
          label: 'Margin %',
          value: _percentOrDash(profit?.marginBasisPoints),
          accent: AppDesign.primary,
        ),
        KpiTile(
          icon: CupertinoIcons.money_dollar_circle,
          label: 'Net profit',
          value: _moneyOrDash(profit?.netProfitMinor),
          accent: AppDesign.primary,
        ),
        KpiTile(
          icon: CupertinoIcons.cube_box,
          label: 'Total asset',
          value: _moneyOrDash(_inventoryValue?.totalValueMinor),
          accent: AppDesign.blue,
        ),
      ]);
    }

    tiles.addAll(_phase45KpiTiles());
    return tiles;
  }

  List<DataListRow> _buildTopItemRows() {
    if (_canSeeCosts) {
      return [
        for (final item in _topProfit.take(5))
          DataListRow(
            primary: item.productName,
            values: [
              MoneyUtils.formatBr(item.revenueMinor),
              _moneyOrDash(item.profitMinor),
            ],
          ),
      ];
    }
    return [
      for (final row in _topSales.take(5))
        DataListRow(
          primary: row['product_name_snapshot']?.toString() ?? '',
          secondary: (row['unit']?.toString().trim().isEmpty ?? true)
              ? null
              : row['unit'].toString(),
          values: [
            _qtyLabel(row),
            MoneyUtils.formatBr((row['total_revenue'] as num?)?.toInt() ?? 0),
          ],
        ),
    ];
  }

  static String _qtyLabel(Map<String, dynamic> row) {
    final milliunits = (row['total_qty_milliunits'] as num?)?.toInt() ?? 0;
    final lineCount = (row['line_count'] as num?)?.toInt() ?? 0;
    if (milliunits == 0 && lineCount > 0) return '—';
    return MoneyUtils.milliunitsToString(milliunits);
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading && _stats.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _stats.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_error!),
            const SizedBox(height: 8),
            CupertinoButton(
              onPressed: loadDashboard,
              child: const Text('Retry'),
            ),
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: AppBackground(
        child: CustomScrollView(
          slivers: [
            IosLargeTitle.sliver(
              context,
              title: 'Dashboard',
              actions: [
                PeriodButton(controller: _periodController),
                IconButton(
                  icon: const Icon(CupertinoIcons.arrow_clockwise),
                  tooltip: 'Refresh',
                  onPressed: loadDashboard,
                ),
              ],
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
              sliver: SliverList(
                delegate: SliverChildListDelegate([
                  KpiGrid(children: _buildKpiTiles()),
                  const SizedBox(height: 14),
                  SectionCard(
                    title: 'Revenue by day',
                    child: DataBarChart(
                      bars: _revenueBars,
                      overlay: _profitOverlay,
                      barLabel: 'Revenue',
                      overlayLabel: 'Gross profit',
                      onBarTap: _openDay,
                    ),
                  ),
                  const SizedBox(height: 14),
                  SectionCard(
                    title: 'Top items',
                    child: DataList(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      columns: _canSeeCosts
                          ? const ['Revenue', 'Profit']
                          : const ['Qty', 'Revenue'],
                      rows: _buildTopItemRows(),
                      emptyText: 'No sales in this period',
                    ),
                  ),
                ]),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
