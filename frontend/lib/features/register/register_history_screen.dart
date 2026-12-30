import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/plural.dart';
import '../../core/utils/date_formatter.dart';
import '../sales/history/sale_history_source.dart';
import 'register_kit.dart';

/// Register history. There is no closing, so the
/// history is a list of calendar days (Addis). Wide screens show the day list
/// on the left and the selected day on the right; phones push the day.
///
/// A day shows its drawer figures and three tabs — Sales, Credits, Debits —
/// as history cards. Tapping a card opens its preview (credits/debits show
/// their photo there).
class RegisterHistoryScreen extends StatefulWidget {
  final ShiftRepository shiftRepository;
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? inventoryRepository;
  final WorkersPayRepository? workersPay;
  final VoidCallback? onChanged;
  final void Function(BuildContext context, DateTime day)? onPrintDayReport;

  /// Injectable for tests (defaults to This month).
  final PeriodController? periodController;

  const RegisterHistoryScreen({
    super.key,
    required this.shiftRepository,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    this.inventoryRepository,
    this.workersPay,
    this.onChanged,
    this.onPrintDayReport,
    this.periodController,
  });

  @override
  State<RegisterHistoryScreen> createState() => RegisterHistoryScreenState();
}

class RegisterHistoryScreenState extends State<RegisterHistoryScreen> {
  late final PeriodController _period =
      widget.periodController ??
      PeriodController(preset: DataPeriodPreset.thisMonth);
  List<RegisterDay> _days = const [];
  DateTime? _selected;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _period.addListener(load);
    load();
  }

  @override
  void dispose() {
    _period.removeListener(load);
    if (widget.periodController == null) _period.dispose();
    super.dispose();
  }

  Future<void> load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final days = await widget.shiftRepository.listRegisterDays(
        _period.range,
        userId: widget.currentUser.id,
      );
      if (!mounted) return;
      // Only days on which something happened (the web server sends them all).
      final ordered = days.where((d) => d.hasActivity).toList()
        ..sort((a, b) => b.day.compareTo(a.day));
      setState(() {
        _days = ordered;
        _loading = false;
        if (_selected == null || !ordered.any((d) => d.day == _selected)) {
          _selected = ordered.isEmpty ? null : ordered.first.day;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  void _changed() {
    widget.onChanged?.call();
    load();
  }

  RegisterDayPanel _panel(RegisterDay day, {bool showDate = true}) {
    return RegisterDayPanel(
      key: ValueKey(day.day),
      day: day,
      showDate: showDate,
      shiftRepository: widget.shiftRepository,
      saleRepository: widget.saleRepository,
      currentUser: widget.currentUser,
      pickupRepository: widget.pickupRepository,
      creditRepository: widget.creditRepository,
      inventoryRepository: widget.inventoryRepository,
      workersPay: widget.workersPay,
      onChanged: _changed,
      onPrintDayReport: widget.onPrintDayReport,
    );
  }

  Future<void> _openDayOnPhone(RegisterDay day) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RegisterDayScreen(
          day: day,
          shiftRepository: widget.shiftRepository,
          saleRepository: widget.saleRepository,
          currentUser: widget.currentUser,
          pickupRepository: widget.pickupRepository,
          creditRepository: widget.creditRepository,
          inventoryRepository: widget.inventoryRepository,
          workersPay: widget.workersPay,
          onChanged: widget.onChanged,
          onPrintDayReport: widget.onPrintDayReport,
        ),
      ),
    );
    if (mounted) await load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Register history',
        actions: [
          PeriodButton(controller: _period),
          RefreshButton(onRefresh: load),
        ],
      ),
      body: AppBackground(
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (_loading && _days.isEmpty) {
              return const Center(child: CupertinoActivityIndicator());
            }
            if (_error != null) {
              return _ErrorView(message: _error!, onRetry: load);
            }
            if (_days.isEmpty) {
              return const EmptyState('No register activity in this period');
            }
            final wide = constraints.maxWidth >= 900;
            if (!wide) {
              return RefreshIndicator(
                onRefresh: () => refreshNow(context, load),
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
                  children: [
                    for (final d in _days) ...[
                      RegisterDayCard(day: d, onTap: () => _openDayOnPhone(d)),
                      SizedBox(height: isPhone(context) ? 0 : 10),
                    ],
                  ],
                ),
              );
            }
            final selected = _days.firstWhere(
              (d) => d.day == _selected,
              orElse: () => _days.first,
            );
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 330,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(20, 20, 10, 28),
                    children: [
                      for (final d in _days) ...[
                        RegisterDayCard(
                          day: d,
                          selected: d.day == selected.day,
                          onTap: () => setState(() => _selected = d.day),
                        ),
                        const SizedBox(height: 10),
                      ],
                    ],
                  ),
                ),
                Expanded(child: _panel(selected)),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// One day in the left list: date, drawer at end of day, counts.
class RegisterDayCard extends StatelessWidget {
  final RegisterDay day;
  final bool selected;
  final VoidCallback? onTap;

  const RegisterDayCard({
    super.key,
    required this.day,
    this.selected = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final counts = <String>[
      plural(day.salesCount, 'sale'),
      if (day.creditsCount > 0) plural(day.creditsCount, 'cash in', 'cash ins'),
      if (day.debitsCount > 0) plural(day.debitsCount, 'cash out', 'cash outs'),
      if (day.voidedCount > 0) '${day.voidedCount} voided',
    ].join(' · ');
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('register_day_${day.day.toIso8601String()}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        child: CardBox(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: BorderRadius.circular(AppDesign.cardRadius),
            border: Border.all(
              color: selected ? AppDesign.primary : AppDesign.cardBorder,
              width: selected ? 1.6 : 1,
            ),
            boxShadow: AppDesign.softCardShadow,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatDayShort(day.day),
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      counts,
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 12,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    'Drawer end',
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 11,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    formatMoney(day.drawerEnd),
                    style: AppDesign.data(
                      fontSize: 15,
                      weight: FontWeight.w700,
                      color: AppDesign.amountGreen,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Phone: the day pushed as its own screen.
class RegisterDayScreen extends StatelessWidget {
  final RegisterDay day;
  final ShiftRepository shiftRepository;
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? inventoryRepository;
  final WorkersPayRepository? workersPay;
  final VoidCallback? onChanged;
  final void Function(BuildContext context, DateTime day)? onPrintDayReport;

  const RegisterDayScreen({
    super.key,
    required this.day,
    required this.shiftRepository,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    this.inventoryRepository,
    this.workersPay,
    this.onChanged,
    this.onPrintDayReport,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: formatDayShort(day.day),
        actions: [
          if (onPrintDayReport != null)
            MoreMenu(
              items: [
                MoreMenuItem(
                  label: 'Print day report',
                  onTap: () => onPrintDayReport!(context, day.day),
                ),
              ],
            ),
        ],
      ),
      body: AppBackground(
        child: RegisterDayPanel(
          day: day,
          showDate: false,
          shiftRepository: shiftRepository,
          saleRepository: saleRepository,
          currentUser: currentUser,
          pickupRepository: pickupRepository,
          creditRepository: creditRepository,
          inventoryRepository: inventoryRepository,
          workersPay: workersPay,
          onChanged: onChanged,
          onPrintDayReport: null,
        ),
      ),
    );
  }
}

/// The body of one register day: 4 KPIs, Sales | Credits | Debits tabs,
/// search and the cards.
class RegisterDayPanel extends StatefulWidget {
  final RegisterDay day;
  final bool showDate;
  final ShiftRepository shiftRepository;
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? inventoryRepository;
  final WorkersPayRepository? workersPay;
  final VoidCallback? onChanged;
  final void Function(BuildContext context, DateTime day)? onPrintDayReport;

  const RegisterDayPanel({
    super.key,
    required this.day,
    this.showDate = true,
    required this.shiftRepository,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    this.inventoryRepository,
    this.workersPay,
    this.onChanged,
    this.onPrintDayReport,
  });

  @override
  State<RegisterDayPanel> createState() => _RegisterDayPanelState();
}

class _RegisterDayPanelState extends State<RegisterDayPanel> {
  late final SaleHistorySource _saleSource = SaleHistorySource(
    SaleScreensDeps(
      sales: widget.saleRepository,
      currentUser: widget.currentUser,
      pickups: widget.pickupRepository,
      credit: widget.creditRepository,
      inventory: widget.inventoryRepository,
      onChanged: widget.onChanged,
    ),
  );
  final TextEditingController _search = TextEditingController();

  List<HistoryEntry> _sales = const [];
  List<CashMovement> _movements = const [];
  int _tab = 0;
  bool _loading = true;
  String? _error;

  DateRange get _range => DateRange(
    start: widget.day.day,
    end: DateTime(
      widget.day.day.year,
      widget.day.day.month,
      widget.day.day.day + 1,
    ),
  );

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant RegisterDayPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The page read the days again: this day may have changed too.
    if (!identical(oldWidget.day, widget.day)) _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final userId = widget.currentUser.id;
      final sales = await widget.saleRepository.getSales(
        userId: userId,
        period: _range,
      );
      final movements = await widget.shiftRepository.getCashMovements(
        userId: userId,
        period: _range,
      );
      final entries = await _saleSource.entriesFor(sales);
      if (!mounted) return;
      setState(() {
        _sales = entries;
        _movements = movements;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  CashMovementHistorySource _movementSource() => CashMovementHistorySource(
    movements: _movements,
    shifts: widget.shiftRepository,
    currentUser: widget.currentUser,
    workersPay: widget.workersPay,
    onChanged: widget.onChanged,
  );

  List<HistoryEntry> get _credits => [
    for (final m in _movements)
      if (m.isDeposit) CashMovementHistorySource.entryFor(m),
  ];

  List<HistoryEntry> get _debits => [
    for (final m in _movements)
      if (!m.isDeposit) CashMovementHistorySource.entryFor(m),
  ];

  List<HistoryEntry> _visible() {
    final list = switch (_tab) {
      0 => _sales,
      1 => _credits,
      _ => _debits,
    };
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return list;
    return [
      for (final e in list)
        if (e.searchText.contains(q)) e,
    ];
  }

  Future<void> _open(HistoryEntry entry) async {
    if (_tab == 0) {
      await once(this, () => _saleSource.open(context, entry));
    } else {
      await once(this, () => _movementSource().open(context, entry));
    }
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.day;
    final moneyIn = d.sumIn;
    final moneyOut = d.sumOut;
    return RefreshIndicator(
      onRefresh: () => refreshNow(context, _load),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(14, 20, 20, 28),
        children: [
          if (widget.showDate)
            Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      formatDayShort(d.day),
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                  if (widget.onPrintDayReport != null)
                    MoreMenu(
                      items: [
                        MoreMenuItem(
                          label: 'Print day report',
                          onTap: () => widget.onPrintDayReport!(context, d.day),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final columns = width >= 700 ? 4 : 2;
              final tiles = [
                KpiLetterTile(
                  letter: 'S',
                  label: 'Drawer start',
                  value: formatMoney(d.drawerStart),
                  caption: 'Carried from the day before',
                  tone: StatusTone.grey,
                ),
                KpiLetterTile(
                  letter: '+',
                  label: 'Money in',
                  value: moneyIn == 0 ? '0' : '+${formatMoney(moneyIn)}',
                  caption: 'Bank sales ${formatMoney(d.bankSales)}',
                  tone: StatusTone.green,
                  valueColor: AppDesign.amountGreen,
                ),
                KpiLetterTile(
                  letter: '−',
                  label: 'Money out',
                  value: moneyOut == 0 ? '0' : '−${formatMoney(moneyOut)}',
                  caption: d.cashRefunds + d.voidRefundsCash > 0
                      ? 'Refunds ${formatMoney(d.cashRefunds + d.voidRefundsCash)}'
                      : null,
                  tone: StatusTone.red,
                  valueColor: AppDesign.amountRed,
                ),
                KpiLetterTile(
                  letter: 'E',
                  label: 'Drawer end',
                  value: formatMoney(d.drawerEnd),
                  caption: d.cashPaymentChanges != 0
                      ? '${d.editedSaleFrom == null ? 'Changes to earlier days' : 'Edit of a sale from ${formatMonthDay(d.editedSaleFrom!)}'} ${formatMoney(d.cashPaymentChanges)}'
                      : null,
                  tone: StatusTone.blue,
                ),
              ];
              if (isPhone(context)) {
                return PhoneStats(
                  hero: PhoneHero(
                    label: 'Drawer at the end of the day',
                    value: formatMoney(d.drawerEnd),
                    color: AppDesign.amountGreen,
                  ),
                  tiles.take(3).toList(),
                );
              }
              return TileRows(tiles, columns: columns);
            },
          ),
          const SizedBox(height: 8),
          Text(
            'Start ${formatMoney(d.drawerStart)} + In ${formatMoney(d.sumIn)} '
            '− Out ${formatMoney(d.sumOut)} = ${formatMoney(d.drawerEnd)}'
            '${d.reconciles ? '' : ' (does not match)'}',
            style: TextStyle(
              color: d.reconciles ? AppDesign.textMuted : AppDesign.danger,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          if (d.bankRefunds != 0)
            Text(
              'Also ${formatMoney(d.bankRefunds)} refunded by bank, not from '
              'the drawer',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              AppSegmented(
                key: const Key('register_day_tabs'),
                tabs: [
                  'Sales ${_sales.length}',
                  'Cash in ${_credits.length}',
                  'Cash out ${_debits.length}',
                ],
                selectedIndex: _tab,
                onSelect: (i) => setState(() => _tab = i),
              ),
              SizedBox(
                width: isPhone(context) ? double.infinity : 280,
                child: SearchBox(
                  controller: _search,
                  hint: 'Search this day',
                  onChanged: (_) => setState(() {}),
                  onClear: () => setState(_search.clear),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(40),
              child: Center(child: CupertinoActivityIndicator()),
            )
          else if (_error != null)
            _ErrorView(message: _error!, onRetry: _load)
          else
            HistoryEntryGrid(
              entries: _visible(),
              onOpen: _open,
              emptyText: switch (_tab) {
                0 => 'No sales on this day',
                1 => 'No credits on this day',
                _ => 'No debits on this day',
              },
            ),
        ],
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  final String message;
  final Future<void> Function() onRetry;

  const _ErrorView({required this.message, required this.onRetry});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 13.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 12),
          BusyButton(
            label: 'Try again',
            onPressed: onRetry,
            style: BusyButtonStyle.outline,
          ),
        ],
      ),
    );
  }
}
