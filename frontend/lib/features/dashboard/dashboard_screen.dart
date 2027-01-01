import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/auth/features.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/plural.dart';
import 'sales_by_day_screen.dart';

import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import '../../core/feedback/feedback.dart';

/// Dashboard — the data-screen kit over the
/// reporting contract: KPI grid, a compact revenue/profit bar chart and the
/// top-items list. Every number comes from [ReportingRepository]
/// and the existing dashboard stats; the screen runs no SQL.
class DashboardScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User currentUser;

  /// The reporting contract (dashboard stats, revenue trend, profit reports,
  /// inventory value). When null the screen falls back to the sale
  /// repository's compatibility delegates and skips cost-aware figures.
  final ReportingRepository? reporting;

  /// Customer directory used by the sales history preview.
  final CreditRepository? creditRepository;

  /// Stock operations repository used for the low-stock count tile. The tile
  /// only appears when the repository is present and the user holds the
  /// `inventory` tick.
  final StockOperationsRepository? stockOperationsRepository;

  /// Switches the shell to the Inventory destination when the low-stock tile
  /// is tapped.
  final VoidCallback? onOpenInventory;

  /// Enables the "ቀሪ እቃ" tile when the backend exposes the
  /// collect-later ledger and the account holds the `pickups` tick.
  final PickupRepository? pickupRepository;
  final VoidCallback? onOpenPickups;

  /// Lets the sale preview offer Edit items / Return items.
  final PosInventoryRepository? posInventoryRepository;

  /// Fakturs appear in Sales history.
  final BulkOrderRepository? bulkOrders;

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
    this.posInventoryRepository,
    this.bulkOrders,
  });

  @override
  State<DashboardScreen> createState() => DashboardScreenState();
}

class DashboardScreenState extends State<DashboardScreen>
    with RefreshableTab<DashboardScreen> {
  @override
  void refreshTab() {
    loadDashboard(silent: true);
  }

  Map<String, int> _stats = {};
  Map<String, int> _prevStats = {};
  ProfitSummary? _profit;
  ProfitSummary? _prevProfit;
  InventoryValue? _inventoryValue;
  late Future<List<WaitingPickupOrder>> _waitingPickupsFuture;
  List<ItemProfit> _topProfit = const [];
  List<Map<String, dynamic>> _topSales = const [];
  List<DataBarPoint> _revenueBars = const [];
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
        (widget.pickupRepository?.listWaiting() ?? Future.value(const []))
              ..ignore();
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
      ProfitSummary? prevProfit;
      InventoryValue? inventoryValue;
      List<ItemProfit> topProfit = const [];
      List<Map<String, dynamic>> topSales = const [];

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
          prevProfit = await reporting.profitSummary(
            from: previousRange.start,
            to: previousRange.end,
            userId: user.id,
          );
        } catch (_) {
          prevProfit = null;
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
            sort: ItemProfitSort.revenue,
            userId: user.id,
          );
        } catch (_) {
          topProfit = const [];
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
        _prevProfit = prevProfit;
        _waitingPickupsFuture =
            (widget.pickupRepository?.listWaiting() ?? Future.value(const []))
              ..ignore();
        _inventoryValue = inventoryValue;
        _topProfit = topProfit;
        _topSales = topSales;
        _revenueBars = bars;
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
          bulkOrders: widget.bulkOrders,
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
            bulkOrders: widget.bulkOrders,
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

  /// "▲ 12% vs yesterday" / "▼ 4% vs last week"; null without a basis.
  String? _change(int current, int? previous) {
    if (previous == null || previous <= 0) return null;
    final percent = ((current - previous) / previous * 100).round();
    final arrow = percent >= 0 ? '▲' : '▼';
    return '$arrow ${percent.abs()}% $_comparisonSuffix';
  }

  String? _changeCaption(int current, String key) =>
      _change(current, _prevStats[key]);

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
      minorUnits == null ? '—' : formatMoney(minorUnits);

  Widget _tile(Widget child) => child;

  List<Widget> _row1() {
    final revenue = _stats['revenue'] ?? 0;
    final tiles = <Widget>[
      _tile(
        InkWell(
          key: const ValueKey('dash_revenue'),
          borderRadius: BorderRadius.circular(AppDesign.cardRadius),
          onTap: _openCompletedSalesByDay,
          child: KpiLetterTile(
            letter: 'R',
            label: 'Revenue',
            value: formatMoney(revenue),
            caption:
                _changeCaption(revenue, 'revenue') ??
                plural((_stats['sales_count'] as num?)?.toInt() ?? 0, 'sale'),
            tone: StatusTone.green,
          ),
        ),
      ),
    ];
    if (_canSeeCosts) {
      final net = _profit?.netProfitMinor;
      tiles.add(
        KpiLetterTile(
          letter: 'P',
          label: 'Net profit',
          value: _moneyOrDash(net),
          caption: net == null ? null : _change(net, _prevProfit?.netProfitMinor),
          tone: StatusTone.green,
          valueColor: (net ?? 0) < 0 ? AppDesign.amountRed : null,
        ),
      );
      tiles.add(
        KpiLetterTile(
          letter: 'A',
          label: 'Total asset',
          value: _moneyOrDash(_inventoryValue?.totalValueMinor),
          caption: 'Stock value now',
          tone: StatusTone.blue,
        ),
      );
    }
    return tiles;
  }

  /// Phone: revenue is the one big number, with the sales, the profit and the
  /// chart in the same block.
  Widget _phoneHero() {
    final revenue = _stats['revenue'] ?? 0;
    return InkWell(
      key: const ValueKey('dash_revenue'),
      onTap: _openCompletedSalesByDay,
      child: PhoneHero(
        label: 'Revenue',
        value: formatMoney(revenue),
        sub: [
          plural((_stats['sales_count'] as num?)?.toInt() ?? 0, 'sale'),
          if (_canSeeCosts) 'profit ${_moneyOrDash(_profit?.netProfitMinor)}',
          ?_changeCaption(revenue, 'revenue'),
        ].join(' · '),
        child: BestDayBars(
          key: const ValueKey('dash_revenue_chart'),
          bars: _revenueBars,
          onBarTap: (day) => once(this, () => _openDay(day)),
          height: 120,
        ),
      ),
    );
  }

  List<Widget> _row2() {
    final cash = _stats['cash_revenue'] ?? 0;
    final bank = _stats['bank_revenue'] ?? 0;
    final tiles = <Widget>[
      KpiLetterTile(
        letter: 'C',
        label: 'Cash collected',
        value: formatMoney(cash),
        caption: _changeCaption(cash, 'cash_revenue'),
        tone: StatusTone.green,
      ),
      KpiLetterTile(
        letter: 'B',
        label: 'Bank collected',
        value: formatMoney(bank),
        caption: _changeCaption(bank, 'bank_revenue'),
        tone: StatusTone.blue,
      ),
      if (_canSeeCosts && isPhone(context))
        KpiLetterTile(
          letter: 'A',
          label: 'Total asset',
          value: _moneyOrDash(_inventoryValue?.totalValueMinor),
          caption: 'Stock value now',
          tone: StatusTone.blue,
        ),
    ];
    final repo = widget.pickupRepository;
    if (repo != null && widget.currentUser.can('pickups')) {
      tiles.add(
        FutureBuilder<List<WaitingPickupOrder>>(
          future: _waitingPickupsFuture,
          builder: (context, snapshot) {
            final orders = snapshot.data;
            final customers = orders == null
                ? null
                : {
                    for (final o in orders) o.customerId ?? o.customerName,
                  }.length;
            final names = <String>[];
            for (final o in orders ?? const <WaitingPickupOrder>[]) {
              for (final l in o.lines) {
                if (l.waitingMilliunits > 0 && !names.contains(l.productName)) {
                  names.add(l.productName);
                }
              }
            }
            final caption = names.isEmpty
                ? null
                : names.length <= 2
                ? names.join(' · ')
                : '${names.take(2).join(' · ')} +${names.length - 2} more';
            return InkWell(
              key: const ValueKey('dash_waiting_pickup'),
              borderRadius: BorderRadius.circular(AppDesign.cardRadius),
              onTap: widget.onOpenPickups,
              child: KpiLetterTile(
                letter: 'W',
                label: 'ቀሪ እቃ',
                value: customers == null
                    ? '—'
                    : '$customers customer${customers == 1 ? '' : 's'}',
                caption: caption,
                tone: StatusTone.purple,
              ),
            );
          },
        ),
      );
    }
    return tiles;
  }

  List<(String, String, int)> _topItems() {
    if (_canSeeCosts && _topProfit.isNotEmpty) {
      return [
        for (final item in _topProfit.take(5))
          (item.productName, formatMoney(item.revenueMinor), item.revenueMinor),
      ];
    }
    return [
      for (final row in _topSales.take(5))
        (
          row['product_name_snapshot']?.toString() ?? '',
          formatMoney((row['total_revenue'] as num?)?.toInt() ?? 0),
          (row['total_revenue'] as num?)?.toInt() ?? 0,
        ),
    ];
  }

  Widget _tileGrid(List<Widget> tiles, double width) {
    final columns = width >= 1000
        ? 4
        : 2;
    return TileRows(tiles, columns: columns);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Dashboard',
        showBack: false,
        actions: [
          PeriodButton(controller: _periodController),
          RefreshButton(onRefresh: loadDashboard),
          MoreMenu(
            items: [
              MoreMenuItem(label: 'Sales history', onTap: _openCompletedSalesByDay),
            ],
          ),
        ],
      ),
      body: _isLoading && _stats.isEmpty
          ? const Center(child: CupertinoActivityIndicator())
          : _error != null && _stats.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_error!, style: TextStyle(color: AppDesign.danger)),
                  const SizedBox(height: 8),
                  CupertinoButton(
                    onPressed: loadDashboard,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            )
          : RefreshIndicator(
              onRefresh: () => refreshNow(context, loadDashboard),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final pad = constraints.maxWidth < 600 ? 12.0 : 24.0;
                  final width = constraints.maxWidth - pad * 2;
                  final chart = KitCard(
                    key: const ValueKey('dash_revenue_chart'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const KitCardTitle('Revenue by day'),
                        const SizedBox(height: 14),
                        BestDayBars(bars: _revenueBars, onBarTap: (day) => once(this, () => _openDay(day))),
                      ],
                    ),
                  );
                  final top = KitCard(
                    key: const ValueKey('dash_top_items'),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const KitCardTitle('Top items'),
                        const SizedBox(height: 12),
                        RankedBars(
                          rows: _topItems(),
                          emptyText: 'No sales in this period',
                        ),
                      ],
                    ),
                  );
                  if (isPhone(context)) {
                    return ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.fromLTRB(12, 0, 12, 28),
                      children: [
                        PhoneStats(hero: _phoneHero(), _row2()),
                        const SizedBox(height: 10),
                        top,
                      ],
                    );
                  }
                  return ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: EdgeInsets.fromLTRB(pad, 18, pad, 28),
                    children: [
                      _tileGrid(_row1(), width),
                      const SizedBox(height: 12),
                      _tileGrid(_row2(), width),
                      const SizedBox(height: 16),
                      if (width >= 900)
                        IntrinsicHeight(child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(flex: 3, child: chart),
                            const SizedBox(width: 16),
                            Expanded(flex: 2, child: top),
                          ],
                        ))
                      else ...[
                        chart,
                        const SizedBox(height: 16),
                        top,
                      ],
                    ],
                  );
                },
              ),
            ),
    );
  }
}

/// Revenue bars: the best day solid green with its value on top, the others
/// light green; day labels under the bars (every n-th when crowded).
class BestDayBars extends StatelessWidget {
  final List<DataBarPoint> bars;
  final ValueChanged<DateTime>? onBarTap;
  final double height;
  final String emptyText;

  /// Wide enough for a day's amount to be read on a phone.
  static const double _minSlot = 46;

  const BestDayBars({
    super.key,
    required this.bars,
    this.onBarTap,
    this.height = 170,
    this.emptyText = 'No data in this period',
  });

  @override
  Widget build(BuildContext context) {
    if (bars.isEmpty || bars.every((b) => b.valueMinor == 0)) {
      return SizedBox(
        height: height,
        child: EmptyState(emptyText),
      );
    }
    var best = 0;
    var maxAbs = 1;
    for (var i = 0; i < bars.length; i++) {
      if (bars[i].valueMinor > bars[best].valueMinor) best = i;
      final abs = bars[i].valueMinor.abs();
      if (abs > maxAbs) maxAbs = abs;
    }
    return SizedBox(
      height: height + 40,
      // Every day keeps its amount: a long period scrolls sideways, newest
      // first in view, rather than shrinking the figures to nothing.
      child: LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          reverse: true,
          child: SizedBox(
            width: math.max(box.maxWidth, bars.length * _minSlot),
            child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < bars.length; i++)
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onBarTap == null ? null : () => onBarTap!(bars[i].day),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '${bars[i].valueMinor < 0 ? '−' : ''}${formatMoney(bars[i].valueMinor.abs())}',
                          style: TextStyle(
                            color: bars[i].valueMinor < 0
                                ? AppDesign.danger
                                : i == best
                                ? AppDesign.amountGreen
                                : AppDesign.textMuted,
                            fontSize: 11,
                            fontWeight: i == best
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Container(
                        constraints: const BoxConstraints(maxWidth: 72),
                        height: ((height - 20) *
                                    bars[i].valueMinor.abs() /
                                    maxAbs +
                                2)
                            .clamp(2.0, double.infinity),
                        decoration: BoxDecoration(
                          color: bars[i].valueMinor < 0
                              ? AppDesign.danger
                              : i == best
                              ? AppDesign.accent
                              : AppDesign.accent.withValues(alpha: 0.28),
                          borderRadius: const BorderRadius.vertical(
                            top: Radius.circular(5),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      SizedBox(
                        height: 14,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            '${bars[i].day.day}/${bars[i].day.month}',
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 10,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
          ),
        ),
      ),
    );
  }
}

/// Ranked list with a proportional bar under each name: (name, value text,
/// value for the bar length).
class RankedBars extends StatelessWidget {
  final List<(String, String, int)> rows;
  final String emptyText;
  final Color? color;

  const RankedBars({
    super.key,
    required this.rows,
    this.emptyText = 'Nothing here',
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) {
      return SizedBox(height: 170, child: EmptyState(emptyText));
    }
    final max = rows.fold<int>(0, (m, r) => r.$3 > m ? r.$3 : m);
    final barColor = color ?? AppDesign.accent;
    return Column(
      children: [
        for (var i = 0; i < rows.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    SizedBox(
                      width: 22,
                      child: Text(
                        '${i + 1}',
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        rows[i].$1,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      rows[i].$2,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Padding(
                  padding: const EdgeInsets.only(left: 22),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: max <= 0 ? 0 : rows[i].$3 / max,
                      minHeight: 6,
                      backgroundColor: barColor.withValues(alpha: 0.12),
                      color: i == 0 ? barColor : barColor.withValues(alpha: 0.55),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
