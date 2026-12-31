import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/auth/features.dart' show canSeeCosts;
import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import 'salesman_dialogs.dart';
import 'salesman_item_screen.dart';
import 'salesman_parts.dart';
import 'salesman_sale_screen.dart';

/// Salesman: loads sold outside the shop's own stock. Items, their history
/// and, for the owner, a dashboard of their own.
class SalesmanScreen extends StatefulWidget {
  final SalesmanRepository repository;
  final User currentUser;
  final VoidCallback? onDataChanged;

  /// The Inventory's names are suggested for a new item.
  final ProductRepository? products;

  const SalesmanScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.onDataChanged,
    this.products,
  });

  @override
  State<SalesmanScreen> createState() => SalesmanScreenState();
}

class SalesmanScreenState extends State<SalesmanScreen>
    with RefreshableTab<SalesmanScreen> {
  SalesmanBook? _book;
  String? _error;
  int _tab = 0;
  bool _finished = false;
  final _period = PeriodController(preset: DataPeriodPreset.thisMonth);

  bool get _newItems => widget.currentUser.mayDo('salesman_items');
  bool get _seesCost =>
      widget.currentUser.role == 'OWNER' ||
      (canSeeCosts(widget.currentUser) && _newItems);

  @override
  void initState() {
    super.initState();
    _period.addListener(_periodChanged);
    refresh();
  }

  @override
  void dispose() {
    _period.dispose();
    super.dispose();
  }

  void _periodChanged() => setState(() {});

  @override
  void refreshTab() => refresh();

  Future<void> refresh() async {
    try {
      final book = await widget.repository.book(userId: widget.currentUser.id);
      if (!mounted) return;
      setState(() {
        _book = book;
        _error = null;
      });
    } catch (e) {
      if (mounted) setState(() => _error = friendlyError(e));
    }
  }

  Future<void> _newItem() async {
    final saved = await showSalesmanItemDialog(
      context,
      repository: widget.repository,
      book: _book ?? const SalesmanBook(),
      userId: widget.currentUser.id,
      products: widget.products,
    );
    if (!saved) return;
    widget.onDataChanged?.call();
    await refresh();
  }

  Future<void> _push(Widget page) async {
    await Navigator.of(context)
        .push<void>(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) await refresh();
  }

  Future<void> _openItem(SalesmanItem item) => _push(
    SalesmanItemScreen(
      repository: widget.repository,
      currentUser: widget.currentUser,
      book: _book!,
      itemId: item.id,
      onDataChanged: widget.onDataChanged,
    ),
  );

  Future<void> _openSale(HistoryEntry entry) => _push(
    SalesmanSaleScreen(
      repository: widget.repository,
      currentUser: widget.currentUser,
      book: _book!,
      saleId: entry.id,
      onDataChanged: widget.onDataChanged,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final book = _book;
    final newItem = BusyButton(
      key: const ValueKey('salesman_new_item'),
      label: 'New item',
      icon: CupertinoIcons.add,
      onPressed: book == null ? null : _newItem,
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Salesman',
        showBack: false,
        actions: [
          if (_tab == 1) PeriodButton(controller: _period),
          if (_newItems && _tab != 1 && !isPhone(context)) newItem,
          RefreshButton(onRefresh: refresh),
        ],
      ),
      bottomNavigationBar: _newItems && _tab == 0
          ? PhoneActionBar.of(context, [newItem])
          : null,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: AppSegmented(
                tabs: ['Items', 'History', if (_seesCost) 'Dashboard'],
                selectedIndex: _tab,
                onSelect: (i) => setState(() => _tab = i),
              ),
            ),
          ),
          Expanded(
            child: book == null
                ? _waiting()
                : switch (_tab) {
                    0 => _items(book),
                    1 => _history(book),
                    _ => _dashboard(book),
                  },
          ),
        ],
      ),
    );
  }

  Widget _waiting() => Center(
    child: _error == null
        ? const CupertinoActivityIndicator()
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              BusyButton(
                label: 'Try again',
                style: BusyButtonStyle.outline,
                onPressed: refresh,
              ),
            ],
          ),
  );

  Widget _list(List<Widget> children) => RefreshIndicator(
    onRefresh: () => refreshNow(context, refresh),
    child: ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 28),
      children: children,
    ),
  );

  Widget _items(SalesmanBook book) {
    bool finished(SalesmanItem i) => book.totalsOf(i).isFinished;
    final shown = book.items.where((i) => finished(i) == _finished).toList();
    final done = book.items.where(finished).length;
    return _list([
      AppPillBar(
        items: [
          AppPillItem('Selling', count: book.items.length - done),
          AppPillItem('Finished', count: done),
        ],
        selectedIndex: _finished ? 1 : 0,
        onSelect: (i) => setState(() => _finished = i == 1),
      ),
      const SizedBox(height: 14),
      if (shown.isEmpty)
        SizedBox(
          height: 180,
          child: EmptyState(
            _finished ? 'No finished items' : 'No items to sell yet',
          ),
        )
      else
        LayoutBuilder(
          builder: (context, box) {
            final perRow = box.maxWidth < 600
                ? 1
                : (box.maxWidth / 300).floor().clamp(2, 5);
            final width = (box.maxWidth - 12 * (perRow - 1)) / perRow;
            return Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final item in shown)
                  SizedBox(
                    width: width,
                    child: _ItemCard(
                      key: ValueKey('salesman_item_${item.id}'),
                      item: item,
                      totals: book.totalsOf(item),
                      onTap: () => _openItem(item),
                    ),
                  ),
              ],
            );
          },
        ),
    ]);
  }

  Widget _history(SalesmanBook book) {
    final range = _period.range;
    final entries = [
      for (final s in book.sales)
        if (s.isHistory) _entry(s),
    ].where((e) => !e.time.isBefore(range.start) && e.time.isBefore(range.end));
    return HistoryDayLayout(
      entries: entries.toList(),
      filters: const [
        HistoryFilter('done', 'Finished'),
        HistoryFilter('cancelled', 'Cancelled'),
      ],
      summarize: (shown) {
        final live = shown.where((e) => !e.isVoided);
        return HistorySummary([
          HistorySummaryItem(plural(shown.length, 'sale'), ''),
          HistorySummaryItem(
            'Total',
            formatMoney(live.fold(0, (sum, e) => sum + (e.totalMinor ?? 0))),
            tone: HistorySummaryTone.green,
          ),
        ]);
      },
      onOpen: _openSale,
      emptyText: 'No sales in history for this period',
      searchHint: 'Search customer, item or sale no.',
      onRefresh: refresh,
    );
  }

  HistoryEntry _entry(SalesmanSale s) {
    final time = toAddisAbabaTime(s.createdAt);
    return HistoryEntry(
      id: s.id,
      partyName: s.customerName,
      partyInitial: _initial(s.customerName),
      partySub: 'Salesman',
      docNo: s.numberLabel,
      time: time,
      lines: [
        HistoryLine(
          label: s.itemName,
          qtyText: formatQty(s.quantityMilliunits, s.unit),
          amountMinor: s.total,
        ),
      ],
      chips: [
        s.isCancelled
            ? const StatusChipData('Cancelled', tone: StatusTone.red)
            : s.paidTooMuch > 0
            ? StatusChipData(
                'Paid too much: ${formatMoney(s.paidTooMuch)}',
                tone: StatusTone.red,
              )
            : const StatusChipData('Paid', tone: StatusTone.green),
      ],
      totalMinor: s.total,
      totalTone: s.isCancelled
          ? HistoryTotalTone.greyStruck
          : HistoryTotalTone.green,
      searchText: '${s.customerName} ${s.itemName} ${s.numberLabel}'
          .toLowerCase(),
      filterKeys: {s.isCancelled ? 'cancelled' : 'done'},
      day: DateTime(time.year, time.month, time.day),
    );
  }

  Widget _dashboard(SalesmanBook book) {
    final all = book.all;
    return _list([
      SalesmanTiles([
        KpiLetterTile(
          letter: 'S',
          label: 'Sales',
          tone: StatusTone.green,
          value: formatMoney(all.salesMinor),
          caption: plural(all.saleCount, 'sale'),
        ),
        KpiLetterTile(
          letter: 'P',
          label: 'Profit',
          tone: StatusTone.green,
          value: moneyOrDash(all.profitMinor),
          caption: 'sales minus bought price',
        ),
        KpiLetterTile(
          letter: 'A',
          label: 'Stock value',
          value: moneyOrDash(all.stockValueMinor),
          caption: 'what is left, at bought price',
        ),
        KpiLetterTile(
          letter: 'U',
          label: 'Not paid yet',
          tone: StatusTone.amber,
          value: formatMoney(book.notPaidMinor),
          caption: '${book.notPaidCount} to collect',
        ),
      ]),
      const SizedBox(height: 10),
      SalesmanTiles([
        KpiLetterTile(
          letter: 'C',
          label: 'Cash received',
          tone: StatusTone.green,
          value: formatMoney(book.received('CASH')),
        ),
        KpiLetterTile(
          letter: 'B',
          label: 'Bank received',
          value: formatMoney(book.received('BANK')),
        ),
      ]),
      const SizedBox(height: 14),
      if (book.items.isNotEmpty)
        LayoutBuilder(
          builder: (context, box) {
            final table = _loads(book, all);
            final bars = _profitBars(book);
            if (box.maxWidth < 900) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [table, const SizedBox(height: 14), bars],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: table),
                const SizedBox(width: 14),
                SizedBox(width: 280, child: bars),
              ],
            );
          },
        ),
    ]);
  }

  Widget _loads(SalesmanBook book, SalesmanTotals all) => LinesTable(
    phoneBreakpoint: 700,
    totalRow: true,
    rowCount: book.items.length + 1,
    columns: const [
      LinesTableColumn('Item', flex: 3),
      LinesTableColumn('Came', flex: 3, align: TextAlign.right),
      LinesTableColumn('Sold', flex: 2, align: TextAlign.right),
      LinesTableColumn('Adjusted', flex: 2, align: TextAlign.right),
      LinesTableColumn('Left', flex: 2, align: TextAlign.right),
      LinesTableColumn('Bought at', flex: 2, align: TextAlign.right),
      LinesTableColumn('Sales', flex: 3, align: TextAlign.right),
      LinesTableColumn('Profit', flex: 3, align: TextAlign.right),
    ],
    cells: (i) {
      final item = i < book.items.length ? book.items[i] : null;
      final t = item == null ? all : book.totalsOf(item);
      return [
        LineItemCell(item?.name ?? 'All'),
        for (final text in [
          if (item == null) ...[
            '',
            '',
            '',
            '',
            '',
          ] else ...[
            formatQty(t.cameMilliunits, item.unit),
            formatQty(t.soldMilliunits, ''),
            t.adjustedMilliunits == 0
                ? '—'
                : signedQty(t.adjustedMilliunits, ''),
            formatQty(t.leftMilliunits, ''),
            moneyOrDash(book.costs[item.id]),
          ],
        ])
          LineAmountCell(text, bold: false),
        LineAmountCell(formatMoney(t.salesMinor), bold: item == null),
        LineAmountCell(
          moneyOrDash(t.profitMinor),
          color: (t.profitMinor ?? 0) < 0
              ? AppDesign.amountRed
              : AppDesign.amountGreen,
        ),
      ];
    },
    phoneRow: (i) {
      final item = i < book.items.length ? book.items[i] : null;
      final t = item == null ? all : book.totalsOf(item);
      return Row(
        children: [
          Expanded(
            child: LineItemCell(
              item?.name ?? 'All',
              sub: item == null
                  ? plural(t.saleCount, 'sale')
                  : '${formatQty(t.soldMilliunits, '')} of '
                        '${formatQty(t.cameMilliunits, item.unit)} sold, '
                        '${formatQty(t.leftMilliunits, '')} left',
            ),
          ),
          const SizedBox(width: 8),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              LineAmountCell(
                'Profit ${moneyOrDash(t.profitMinor)}',
                color: (t.profitMinor ?? 0) < 0
                    ? AppDesign.amountRed
                    : AppDesign.amountGreen,
              ),
              LineAmountCell('Sales ${formatMoney(t.salesMinor)}', bold: false),
            ],
          ),
        ],
      );
    },
  );

  Widget _profitBars(SalesmanBook book) {
    final profits = [
      for (final i in book.items) (i.name, book.totalsOf(i).profitMinor),
    ];
    final top = profits.fold(1, (m, p) => (p.$2 ?? 0) > m ? p.$2! : m);
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Profit by item', style: AppDesign.typeSectionTitle),
          for (final (name, profit) in profits) ...[
            const SizedBox(height: 10),
            SummaryRow(name, moneyOrDash(profit)),
            _Bar((profit ?? 0) / top),
          ],
        ],
      ),
    );
  }
}

String _initial(String name) =>
    name.trim().isEmpty ? '?' : name.trim().characters.first.toUpperCase();

class _Bar extends StatelessWidget {
  final double value;
  const _Bar(this.value);

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(4),
    child: LinearProgressIndicator(
      value: value.clamp(0.0, 1.0),
      minHeight: 6,
      color: AppDesign.primary,
      backgroundColor: AppDesign.chipGreyFill,
    ),
  );
}

class _ItemCard extends StatelessWidget {
  final SalesmanItem item;
  final SalesmanTotals totals;
  final VoidCallback onTap;

  const _ItemCard({
    super.key,
    required this.item,
    required this.totals,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final left = totals.leftMilliunits;
    final all = totals.cameMilliunits + totals.adjustedMilliunits;
    final muted = AppDesign.body(color: AppDesign.textMuted, fontSize: 12);
    return Material(
      color: AppDesign.card,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        side: BorderSide(color: AppDesign.cardBorder),
      ),
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              color: AppDesign.headerTint,
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 17,
                    backgroundColor: AppDesign.chipBlueFill,
                    child: Text(
                      _initial(item.name),
                      style: TextStyle(
                        color: AppDesign.chipBlueText,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: LineItemCell(
                      item.name,
                      sub:
                          'Came ${formatDayShort(toAddisAbabaTime(item.cameAt))}',
                    ),
                  ),
                  const SizedBox(width: 8),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        formatMoney(item.sellingPriceMinorUnits),
                        style: TextStyle(
                          color: AppDesign.link,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text('per ${item.unit}', style: muted),
                    ],
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                children: [
                  Row(
                    children: [
                      Text('Left', style: muted),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          formatQty(left, item.unit),
                          textAlign: TextAlign.end,
                          style: AppDesign.data(
                            fontSize: 19,
                            weight: FontWeight.w700,
                            color: left < 0
                                ? AppDesign.amountRed
                                : AppDesign.textStrong,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  _Bar(all <= 0 ? 0 : left / all),
                  const SizedBox(height: 8),
                  if (totals.notPaidMinor > 0) ...[
                    Row(
                      children: [
                        Text('Not paid', style: muted),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '−${formatMoney(totals.notPaidMinor)}',
                            textAlign: TextAlign.end,
                            style: AppDesign.data(
                              fontSize: 15,
                              weight: FontWeight.w700,
                              color: AppDesign.amountRed,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${formatQty(totals.soldMilliunits, '')} of '
                          '${formatQty(totals.cameMilliunits, '')} sold',
                          style: muted,
                        ),
                      ),
                      Text(plural(totals.saleCount, 'sale'), style: muted),
                    ],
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
