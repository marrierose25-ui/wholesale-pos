import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../sales/sale_details.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// The single Sales History view: every sale grouped by day, newest first.
///
/// Search by product / customer / cashier / quantity / notes, narrow to a date
/// with the period picker, and filter All / Completed / Voided. Tap a day to
/// open that day's sales in detail; tap a sale for its full receipt with the
/// Void / Request-Void action. This replaces the old flat History ledger and is
/// the same view the Dashboard's "Completed Sales" card drills into.
///
/// A day's money figure counts only cash + bank *completed* sales — loans
/// collect nothing and voided sales are reversed — so the rollups tie to the
/// dashboard revenue KPI even though the day's list still records those sales.
class SalesByDayScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;

  /// Fires after a sale is voided so the shell can refresh its other screens.
  final VoidCallback? onSaleVoided;

  const SalesByDayScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    this.onSaleVoided,
  });

  /// '27 October 2026' — the day-heading format the whole drill-down uses.
  static String formatDay(DateTime day) {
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
    return '${day.day} ${months[day.month - 1]} ${day.year}';
  }

  @override
  State<SalesByDayScreen> createState() => SalesByDayScreenState();
}

class SalesByDayScreenState extends State<SalesByDayScreen> {
  List<_DayGroup> _days = [];
  bool _isLoading = true;
  String? _error;

  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;

  int _tab = 0;
  static const _tabLabels = ['All', 'Completed', 'Voided'];
  static const _tabStatuses = ['ALL', 'COMPLETED', 'VOIDED'];

  ReportPeriod _period = ReportPeriod.allTime;
  DateTimeRange? _customRange;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  DateRange get _activeRange {
    if (_period == ReportPeriod.custom) {
      final range = _customRange;
      if (range == null) return DateRange.allTime();
      return DateRange.custom(range.start, range.end);
    }
    return _period.toDateRange() ?? DateRange.allTime();
  }

  bool get _hasActiveFilters =>
      _searchController.text.isNotEmpty ||
      _period != ReportPeriod.allTime ||
      _tab != 0;

  Future<void> load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }
    try {
      final text = _searchController.text.trim();
      final sales = await widget.saleRepository.getSales(
        userId: widget.currentUser.id,
        searchQuery: text.isEmpty ? null : text,
        period: _activeRange,
        status: _tabStatuses[_tab],
      );
      final buckets = <DateTime, List<Sale>>{};
      for (final sale in sales) {
        final t = sale.createdAt;
        (buckets[DateTime(t.year, t.month, t.day)] ??= []).add(sale);
      }
      final keys = buckets.keys.toList()..sort((a, b) => b.compareTo(a));
      if (!mounted) return;
      setState(() {
        _days = [for (final k in keys) _DayGroup(k, buckets[k]!)]
          ..sort((a, b) => b.day.compareTo(a.day));
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = friendlyError(e);
      });
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), load);
  }

  void _clearFilters() {
    _searchController.clear();
    setState(() {
      _period = ReportPeriod.allTime;
      _customRange = null;
      _tab = 0;
    });
    load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: () => load(silent: true),
          child: CustomScrollView(
            slivers: [
              IosLargeTitle.sliver(
                context,
                title: 'Sales History',
                actions: [
                  IconButton(
                    icon: const Icon(CupertinoIcons.arrow_clockwise),
                    onPressed: load,
                  ),
                ],
              ),
              SliverToBoxAdapter(child: _buildFilterBar()),
              ..._buildBodySlivers(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilterBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PillTabs(
            labels: _tabLabels,
            selected: _tab,
            onSelect: (i) {
              setState(() => _tab = i);
              load();
            },
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _searchController,
            decoration: InputDecoration(
              hintText: 'Search product, customer, cashier, quantity, notes...',
              prefixIcon: const Icon(CupertinoIcons.search),
              suffixIcon: _searchController.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear search',
                      icon: const Icon(CupertinoIcons.xmark),
                      onPressed: () {
                        _searchController.clear();
                        load();
                      },
                    ),
            ),
            onChanged: _onSearchChanged,
            onSubmitted: (_) => load(),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              PeriodDropdown(
                value: _period,
                customRange: _customRange,
                onChanged: (period, range) {
                  setState(() {
                    _period = period;
                    _customRange = range;
                  });
                  load();
                },
              ),
              if (_hasActiveFilters)
                TextButton(
                  onPressed: _clearFilters,
                  child: const Text('Clear Filters'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildBodySlivers() {
    if (_isLoading && _days.isEmpty) {
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_error != null && _days.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_error!),
                const SizedBox(height: 8),
                TextButton(onPressed: load, child: const Text('Retry')),
              ],
            ),
          ),
        ),
      ];
    }
    if (_days.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                _hasActiveFilters
                    ? 'No sales match these filters.'
                    : 'No sales recorded yet.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.textLo),
              ),
            ),
          ),
        ),
      ];
    }
    // iOS inset-grouped list: one continuous rounded block, hairline
    // separators, 16px side margins — not a stack of separate cards.
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate((context, index) {
            final group = _days[index];
            return FadeSlideIn(
              delay: Duration(milliseconds: index.clamp(0, 8) * 30),
              child: _DayCard(
                group: group,
                isFirst: index == 0,
                isLast: index == _days.length - 1,
                onTap: () => _openDay(group),
              ),
            );
          }, childCount: _days.length),
        ),
      ),
    ];
  }

  void _openDay(_DayGroup group) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DaySalesScreen(
          saleRepository: widget.saleRepository,
          currentUser: widget.currentUser,
          pickupRepository: widget.pickupRepository,
          creditRepository: widget.creditRepository,
          day: group.day,
          sales: group.sales,
          onVoided: () {
            widget.onSaleVoided?.call();
            load(silent: true);
          },
        ),
      ),
    );
  }
}

/// One calendar day of sales.
class _DayGroup {
  final DateTime day;
  final List<Sale> sales;

  _DayGroup(this.day, this.sales);

  /// Money actually collected that day: completed cash + bank only. Loans
  /// collect nothing and voided sales are reversed, so both stay out.
  int get collectedMinorUnits => sales
      .where(
        (s) =>
            s.status == 'COMPLETED' &&
            (s.paymentMethod == 'CASH' || s.paymentMethod == 'BANK'),
      )
      .fold(0, (sum, s) => sum + s.totalMinorUnits);
}

/// Level 1 row inside the inset-grouped block: the day, its sale count and
/// its collected total. Renders as a plain row — the first/last rows carry
/// the block's rounded corners, hairlines separate the rest.
class _DayCard extends StatelessWidget {
  final _DayGroup group;
  final bool isFirst;
  final bool isLast;
  final VoidCallback onTap;

  const _DayCard({
    required this.group,
    required this.onTap,
    this.isFirst = false,
    this.isLast = false,
  });

  String _relativeLabel() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diff = today.difference(group.day).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    return '';
  }

  @override
  Widget build(BuildContext context) {
    final relative = _relativeLabel();
    final countLabel =
        '${group.sales.length} sale${group.sales.length == 1 ? '' : 's'}';
    return Pressable(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.vertical(
            top: isFirst
                ? const Radius.circular(AppDesign.radiusGrouped)
                : Radius.zero,
            bottom: isLast
                ? const Radius.circular(AppDesign.radiusGrouped)
                : Radius.zero,
          ),
          border: isLast
              ? null
              : Border(bottom: BorderSide(color: AppDesign.stroke, width: 0.5)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    SalesByDayScreen.formatDay(group.day),
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 17,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.2,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    relative.isEmpty ? countLabel : '$relative · $countLabel',
                    style: TextStyle(
                      color: AppDesign.textLo,
                      fontSize: 13,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Text(
              MoneyUtils.formatBr(group.collectedMinorUnits),
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 16,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.3,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 4),
            Icon(
              CupertinoIcons.chevron_right,
              color: AppDesign.textFaint,
              size: 18,
            ),
          ],
        ),
      ),
    );
  }
}

/// Level 2: a compact ledger of the day's sales, newest first — one row per
/// sale with Item / Quantity / Unit Price / Total columns, like the old flat
/// history ledger. Tapping a row opens the shared Sale Details popup (with
/// Void / Request-Void).
class DaySalesScreen extends StatelessWidget {
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final DateTime day;
  final List<Sale> sales;
  final VoidCallback? onVoided;

  const DaySalesScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    required this.day,
    required this.sales,
    this.onVoided,
  });

  @override
  Widget build(BuildContext context) {
    final ordered = [...sales]
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final collected = ordered
        .where(
          (s) =>
              s.status == 'COMPLETED' &&
              (s.paymentMethod == 'CASH' || s.paymentMethod == 'BANK'),
        )
        .fold(0, (sum, s) => sum + s.totalMinorUnits);
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(title: SalesByDayScreen.formatDay(day)),
      body: AppBackground(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${ordered.length} sale${ordered.length == 1 ? '' : 's'}',
                      style: TextStyle(
                        color: AppDesign.textLo,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    MoneyUtils.formatBr(collected),
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
                child: HistoryTable(
                  printTitle: 'Sales by day',
                  columns: const [
                    'No.',
                    'Receipt',
                    'Customer',
                    'Time',
                    'Items',
                    'Payment',
                    'Total',
                  ],
                  columnWidths: const [44, 110, 140, 70, 150, 100, 110],
                  rows: [
                    for (var i = 0; i < ordered.length; i++)
                      HistoryTableRow(
                        [
                          '${i + 1}',
                          ordered[i].receiptNumber.isEmpty
                              ? '—'
                              : ordered[i].receiptNumber,
                          (ordered[i].customerName?.trim().isNotEmpty ?? false)
                              ? ordered[i].customerName!.trim()
                              : 'Walk-in customer',
                          formatAddisTime(ordered[i].createdAt),
                          ordered[i].items.isEmpty
                              ? '—'
                              : '${ordered[i].items.first.productNameSnapshot}'
                                    '${ordered[i].items.length > 1 ? ' +${ordered[i].items.length - 1}' : ''}',
                          SaleTender.describe(ordered[i].paymentMethod, [
                            for (final p in ordered[i].payments)
                              (
                                method: p.method,
                                amountMinorUnits: p.amountMinorUnits,
                              ),
                          ], short: true),
                          MoneyUtils.formatBr(ordered[i].totalMinorUnits),
                        ],
                        onTap: () => showSaleDetails(
                          context: context,
                          sale: ordered[i],
                          repository: saleRepository,
                          currentUser: currentUser,
                          pickups: pickupRepository,
                          creditRepository: creditRepository,
                          onChanged: onVoided,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Bold Item / Quantity / Unit Price / Total captions that sit above a list of
/// [SaleLedgerRow]s so the fixed columns read as a ledger.
class SaleLedgerHeader extends StatelessWidget {
  const SaleLedgerHeader({super.key});

  static Widget _cell(String label, TextAlign align, {double? width}) {
    return SizedBox(
      width: width,
      child: Text(
        label,
        textAlign: align,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: AppDesign.textLo,
          letterSpacing: 0.4,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 600;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 6, 24, 6),
      child: wide
          ? Row(
              children: [
                const SizedBox(width: 48),
                const SizedBox(width: 8),
                Expanded(flex: 3, child: _cell('Item', TextAlign.start)),
                const SizedBox(width: 6),
                Expanded(flex: 2, child: _cell('Reason', TextAlign.start)),
                const SizedBox(width: 6),
                _cell('Quantity', TextAlign.end, width: 58),
                const SizedBox(width: 6),
                _cell('Unit Price', TextAlign.end, width: 82),
                const SizedBox(width: 6),
                _cell('Method', TextAlign.end, width: 52),
                const SizedBox(width: 6),
                _cell('Total', TextAlign.end, width: 86),
              ],
            )
          : Row(
              children: [
                const SizedBox(width: 48),
                const SizedBox(width: 8),
                Expanded(child: _cell('Item', TextAlign.start)),
                _cell('Total', TextAlign.end, width: 88),
              ],
            ),
    );
  }
}

/// One ledger line: time · item · quantity · unit price · total. Voided sales
/// are greyed with a strike-through. Shared by the Dashboard's day drill-down
/// and the Register History day screen so both list sales identically.
class SaleLedgerRow extends StatelessWidget {
  final Sale sale;
  final VoidCallback? onTap;

  const SaleLedgerRow({super.key, required this.sale, this.onTap});

  String get _time => formatAddisTime(sale.createdAt);

  /// CR-13: a MIXED sale is not "Cash" — it collects part of the bill in the
  /// drawer, part into the bank, and leaves the rest on credit. Name each
  /// tender with its amount so the row agrees with the drawer total.
  String get _methodLabel => SaleTender.describe(sale.paymentMethod, [
    for (final p in sale.payments)
      (method: p.method, amountMinorUnits: p.amountMinorUnits),
  ], short: true);

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 600;
    final isVoided = sale.status == 'VOIDED';
    final item = sale.items.isNotEmpty ? sale.items.first : null;
    final color = isVoided ? Colors.grey : AppDesign.textHi;
    final decoration = isVoided ? TextDecoration.lineThrough : null;
    final quantity = item?.quantityText ?? '-';
    final unitPrice = item == null
        ? '-'
        : MoneyUtils.formatBr(item.unitPriceSnapshotMinorUnits);

    final quantityText = Text(
      quantity,
      maxLines: 1,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w700,
        color: color,
        decoration: decoration,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    final unitPriceText = Text(
      unitPrice,
      maxLines: 1,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontSize: 12,
        color: color,
        decoration: decoration,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    final methodText = Text(
      _methodLabel,
      maxLines: 1,
      textAlign: TextAlign.end,
      style: TextStyle(fontSize: 11.5, color: color, decoration: decoration),
    );
    final totalText = Text(
      MoneyUtils.formatBr(sale.totalMinorUnits),
      maxLines: 1,
      textAlign: TextAlign.end,
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w700,
        color: color,
        decoration: decoration,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );

    final rawReason = item?.notes?.trim();
    final reasonText = (rawReason != null && rawReason.isNotEmpty)
        ? rawReason
        : (isVoided &&
              sale.voidReason != null &&
              sale.voidReason!.trim().isNotEmpty)
        ? sale.voidReason!.trim()
        : '-';

    final reasonCell = Expanded(
      flex: 2,
      child: Text(
        reasonText,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 12,
          color: isVoided ? Colors.grey : AppDesign.textLo,
          decoration: decoration,
        ),
      ),
    );

    Widget buildItemCell({int? flex}) {
      final cell = Row(
        children: [
          // Expanded (not Flexible) so the name gives room to the
          // VOID/REQ badge and the "+N" count before ellipsizing.
          Expanded(
            child: Text(
              item?.productNameSnapshot ?? 'Sale',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: color,
                decoration: decoration,
              ),
            ),
          ),
          if (sale.items.length > 1) ...[
            const SizedBox(width: 4),
            Text(
              '+${sale.items.length - 1}',
              style: TextStyle(fontSize: 11, color: AppDesign.textLo),
            ),
          ],
          if (!isVoided && sale.hasPendingVoidRequest) ...[
            const SizedBox(width: 6),
            const _MiniBadge('REQ', color: AppDesign.danger),
          ],
          // Voided rows need no badge: grey + strike-through already
          // mark them, and the fixed columns must leave the item name
          // room at phone width.
        ],
      );
      return flex != null
          ? Expanded(flex: flex, child: cell)
          : Expanded(child: cell);
    }

    return GlassCard(
      radius: AppDesign.radiusCardSm,
      padding: EdgeInsets.zero,
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
        child: wide
            ? Row(
                children: [
                  SizedBox(
                    width: 48,
                    child: Text(
                      _time,
                      maxLines: 1,
                      softWrap: false,
                      style: TextStyle(fontSize: 11.5, color: AppDesign.textLo),
                    ),
                  ),
                  const SizedBox(width: 8),
                  buildItemCell(flex: 3),
                  const SizedBox(width: 6),
                  reasonCell,
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 58,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: quantityText,
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 82,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: unitPriceText,
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 52,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: methodText,
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 86,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: totalText,
                    ),
                  ),
                ],
              )
            // Phones get two lines: the name and total stay readable, and the
            // quantity / price / method details sit underneath instead of
            // fighting for the same few pixels.
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      SizedBox(
                        width: 48,
                        child: Text(
                          _time,
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppDesign.textLo,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      buildItemCell(),
                      SizedBox(
                        width: 88,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: totalText,
                        ),
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 56, top: 4),
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        quantityText,
                        unitPriceText,
                        methodText,
                        if (reasonText != '-')
                          Text(
                            reasonText,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: AppDesign.textLo,
                              decoration: decoration,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// A tiny inline status badge (VOID / REQ) used in the day list rows.
class _MiniBadge extends StatelessWidget {
  final String text;
  final Color color;

  const _MiniBadge(this.text, {required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 9,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}
