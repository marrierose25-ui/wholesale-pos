import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/payments/money_back.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/printing/templates/pickup_slip_print.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import 'faktur_give_history.dart';
import '../../core/requests/requests.dart';

/// Launches the swap checkout for [order]: the owner confirms the refund on
/// the pickups screen, then this callback opens the sale form in swap mode
/// (same customer, collect-later, CASH tender pre-filled with the refund).
/// Provided by the shell, which owns the sale/shift/inventory repositories.
typedef PickupSwapLauncher = Future<void> Function(
  BuildContext context, {
  required WaitingPickupOrder order,
  required Map<String, int> cancelMilliunits,
  required int refundMinor,
});

String _q(int milli) => MoneyUtils.milliunitsToString(milli);

/// ቀሪ እቃ: every sale and faktur with something left, in one list, oldest
/// first. Each faktur keeps its own card. Customer + phone, number on the
/// right, date, "item · qty waiting" lines and an amber "n items waiting" chip.
/// Tap pushes the detail: the lines with "Hand over now" steppers starting at 0, the history card and the actions. "Done"
/// lists sales with nothing waiting in the last 30 days (read-only detail).
class PickupsScreen extends StatefulWidget {
  /// Null lists only fakturs: the page inside Faktur, also for people who may
  /// not read sales left for pickup.
  final PickupRepository? repository;
  final BulkOrderRepository? bulkOrders;
  final PosInventoryRepository? posInventory;
  final User currentUser;
  final VoidCallback? onDataChanged;

  /// Owner-only swap entry point. Null hides Swap.
  final PickupSwapLauncher? swapLauncher;
  final bool embedded;

  /// How many sales and fakturs wait, for the Warehouse pill.
  final ValueChanged<int>? onCountChanged;

  const PickupsScreen({
    super.key,
    required this.repository,
    this.bulkOrders,
    this.posInventory,
    required this.currentUser,
    this.onDataChanged,
    this.swapLauncher,
    this.embedded = false,
    this.onCountChanged,
  });

  @override
  State<PickupsScreen> createState() => PickupsScreenState();
}

class PickupsScreenState extends State<PickupsScreen>
    with RefreshableTab<PickupsScreen> {
  @override
  void refreshTab() {
    _load();
  }

  Future<void> reload() => _load();

  final _search = TextEditingController();
  List<WaitingPickupOrder> _waiting = const [];
  List<BulkOrder> _fakturs = const [];
  Map<String, String> _cities = const {};
  Map<String, String> _phones = const {};
  Map<String, String> _stores = const {};
  bool _loading = true;
  String? _error;
  String? _fakturError;

  /// Null when this user may not read fakturs: the server refuses them, so
  /// neither the queue nor the history asks for them.
  BulkOrderRepository? get _bulk =>
      widget.currentUser.can('bulk_orders') ||
          widget.currentUser.can('bulk_orders_take') ||
          widget.currentUser.can('pickups')
      ? widget.bulkOrders
      : null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = _waiting.isEmpty && _fakturs.isEmpty);
    final pickups = widget.repository;
    if (pickups != null) {
      try {
        final orders = await pickups.listWaiting();
        if (!mounted) return;
        setState(() {
          _waiting = orders;
          _loading = false;
          _error = null;
        });
        _tellCount();
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = friendlyError(e);
        });
      }
    }
    final bulk = _bulk;
    if (bulk == null) return;
    final cities = <String, String>{};
    final phones = <String, String>{};
    try {
      final names = {for (final c in await bulk.listCities()) c.id: c.name};
      for (final c in await bulk.listBulkCustomers()) {
        cities[c.customer.id] = names[c.cityId] ?? '—';
        phones[c.customer.id] = c.customer.phone ?? '';
      }
    } catch (_) {
      // The cards still show, without a city.
    }
    final stores = <String, String>{};
    try {
      for (final store
          in await widget.posInventory?.getSellableStores() ?? const []) {
        stores[store.id] = store.name;
      }
    } catch (_) {}
    try {
      final fakturs = (await bulk.list())
          .where((o) => !o.isCancelled && o.hasPickupLeft)
          .toList();
      fakturs.sort((a, b) => _firstLater(a).compareTo(_firstLater(b)));
      if (!mounted) return;
      setState(() {
        _fakturs = fakturs;
        _cities = cities;
        _phones = phones;
        _stores = stores;
        _fakturError = null;
        if (pickups == null) {
          _loading = false;
          _error = null;
        }
      });
      _tellCount();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fakturs = const [];
        if (pickups == null) {
          _loading = false;
          _error = friendlyError(e);
        } else {
          _fakturError = friendlyError(e);
        }
      });
    }
  }

  DateTime _firstLater(BulkOrder o) => o.takes
      .where((t) => t.isLater)
      .map((t) => t.createdAt)
      .reduce((a, b) => a.isBefore(b) ? a : b);

  void _tellCount() =>
      widget.onCountChanged?.call(_waiting.length + _fakturs.length);

  Future<void> _openFaktur(BulkOrder order) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => FakturPickupDetail(
          order: order,
          repository: widget.bulkOrders!,
          refundsRepository: widget.repository,
          currentUser: widget.currentUser,
          city: _cities[order.customerId] ?? '—',
          phone: _phones[order.customerId] ?? '',
          store: _stores[order.storeId] ?? '—',
          onChanged: widget.onDataChanged,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _history() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => HistoryScreen(
          title: 'ቀሪ እቃ history',
          source: PickupHistorySource(
            currentUser: widget.currentUser,
            widget.repository,
            bulkOrders: _bulk,
          ),
          emptyText: 'No ቀሪ እቃ in this period',
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _open(WaitingPickupOrder o, {required bool readOnly}) async {
    if (readOnly) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => _DonePickupDetail(
            order: o,
            repository: widget.repository!,
            currentUser: widget.currentUser,
          ),
        ),
      );
    } else {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => PickupDetailScreen(
            order: o,
            repository: widget.repository!,
            currentUser: widget.currentUser,
            swapLauncher: widget.swapLauncher,
            onChanged: widget.onDataChanged,
          ),
        ),
      );
    }
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final customers = <String>{
      for (final o in _waiting) o.customerName.trim().toLowerCase(),
      for (final o in _fakturs) (o.customerName ?? '').trim().toLowerCase(),
    };
    if (widget.embedded) {
      return AppBackground(child: _body());
    }
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'ቀሪ እቃ',
        showBack: openedOverAPage(context),
        chips: [
          if (!_loading)
            StatusChip(
              '${plural(customers.length, 'customer')} waiting',
              tone: customers.isEmpty ? StatusTone.grey : StatusTone.amber,
            ),
        ],
        actions: [
          RefreshButton(onRefresh: _load),
          MoreMenu(
            tooltip: 'ቀሪ እቃ options',
            items: [
              MoreMenuItem(label: 'History', onTap: _history),
            ],
          ),
        ],
      ),
      body: AppBackground(child: _body()),
    );
  }

  Widget _body() {
    if (_loading) return const Center(child: CupertinoActivityIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: AppDesign.textSecondary,
                  fontSize: 14,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
              const SizedBox(height: 12),
              BusyButton(
                label: 'Try again',
                style: BusyButtonStyle.outline,
                onPressed: _load,
              ),
            ],
          ),
        ),
      );
    }
    final query = _search.text.trim().toLowerCase();
    final cards = [
      for (final o in _waiting)
        (
          key: 'pickup_${o.saleId}',
          entry: _waitingEntry(o),
          open: () => _open(o, readOnly: false),
        ),
      for (final o in _fakturs)
        (
          key: 'pickup_${o.id}',
          entry: _fakturEntry(o),
          open: () => _openFaktur(o),
        ),
    ]
      ..removeWhere((c) => !c.entry.searchText.contains(query))
      ..sort((a, b) => a.entry.time.compareTo(b.entry.time));
    return RefreshIndicator(
      onRefresh: () => refreshNow(context, _load),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SearchBox(
                controller: _search,
                hint: 'Customer, faktur no. or item',
                onChanged: (_) => setState(() {}),
                onClear: () => setState(_search.clear),
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_fakturError != null)
            Center(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text(
                  'Fakturs not shown. $_fakturError',
                  style: AppDesign.body(
                    color: AppDesign.amountAmber,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
          if (cards.isEmpty)
            const SizedBox(
              height: 180,
              child: EmptyState('No customers waiting to collect'),
            ),
          for (final card in cards)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: HistoryCard(
                    key: ValueKey(card.key),
                    entry: card.entry,
                    onTap: card.open,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  HistoryEntry _fakturEntry(BulkOrder o) {
    final time = toAddisAbabaTime(_firstLater(o));
    final name = (o.customerName ?? '').trim().isEmpty
        ? o.numberLabel
        : o.customerName!.trim();
    final sub = [
      _phones[o.customerId]?.trim() ?? '',
      _cities[o.customerId] ?? '',
    ].where((s) => s.isNotEmpty).join(' · ');
    final left = [
      for (final l in o.lines)
        if (!l.isDeleted && BulkOrderMath.leftForPickup(l, o.takes) > 0) l,
    ];
    return HistoryEntry(
      id: o.id,
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: sub,
      docNo: o.numberLabel,
      time: time,
      lines: [
        for (final l in left)
          HistoryLine(
            label: l.productNameSnapshot,
            qtyText:
                '${'${_q(BulkOrderMath.leftForPickup(l, o.takes))} ${l.unitLabel ?? ''}'.trim()} waiting',
          ),
      ],
      chips: [
        const StatusChipData('Faktur', tone: StatusTone.purple),
        StatusChipData(
          '${plural(left.length, 'item')} waiting',
          tone: StatusTone.amber,
        ),
      ],
      searchText: [
        name,
        sub,
        o.numberLabel,
        for (final l in left) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }

  HistoryEntry _waitingEntry(WaitingPickupOrder o) {
    final time = toAddisAbabaTime(o.saleDate);
    final waitingLines = [
      for (final l in o.lines)
        if (l.waitingMilliunits > 0) l,
    ];
    return HistoryEntry(
      id: o.saleId,
      partyName: o.customerName,
      partyInitial: o.customerName.characters.first.toUpperCase(),
      partySub: o.customerPhone ?? '',
      docNo: o.receiptNumber,
      time: time,
      lines: [
        for (final l in waitingLines)
          HistoryLine(
            label: l.productName,
            qtyText: '${l.qtyText(l.waitingMilliunits)} waiting',
          ),
      ],
      chips: [
        StatusChipData(
          '${plural(waitingLines.length, 'item')} waiting',
          tone: StatusTone.amber,
        ),
      ],
      searchText: [
        o.customerName,
        o.customerPhone ?? '',
        o.receiptNumber,
        for (final l in o.lines) l.productName,
      ].join(' ').toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }
}

HistoryEntry _doneEntry(WaitingPickupOrder o) {
  final time = toAddisAbabaTime(o.saleDate);
  return HistoryEntry(
    id: o.saleId,
    partyName: o.customerName,
    partyInitial: o.customerName.characters.first.toUpperCase(),
    partySub: o.customerPhone ?? '',
    docNo: o.receiptNumber,
    time: time,
    lines: [
      for (final l in o.lines)
        HistoryLine(
          label: l.productName,
          qtyText: l.cancelledMilliunits > 0
              ? '${l.qtyText(l.orderedMilliunits)} · '
                    '${_q(l.collectedMilliunits)} collected · '
                    '${_q(l.cancelledMilliunits)} refunded'
              : '${l.qtyText(l.collectedMilliunits)} collected',
        ),
    ],
    chips: [const StatusChipData('Done', tone: StatusTone.green)],
    filterKeys: const {'normal'},
    searchText: [
      o.customerName,
      o.customerPhone ?? '',
      o.receiptNumber,
      for (final l in o.lines) l.productName,
    ].join(' ').toLowerCase(),
    day: DateTime(time.year, time.month, time.day),
  );
}

String _refundMethodText(PickupRefund r) {
  String one(PickupRefundPart p) => switch (p.method) {
    'BANK' => p.bankName == null ? 'Bank' : 'Bank · ${p.bankName}',
    'LOAN' => 'Loan',
    _ => 'Cash',
  };
  if (r.parts.isEmpty) return 'No money back';
  if (r.parts.length == 1) return one(r.parts.single);
  return r.parts
      .map((p) => '${one(p)} ${formatMoney(p.amountMinorUnits)}')
      .join(' + ');
}

HistoryEntry _refundEntry(PickupRefund r) {
  final time = toAddisAbabaTime(r.createdAt);
  final method = _refundMethodText(r);
  return HistoryEntry(
    id: 'refund_${r.id}',
    partyName: r.customerName,
    partyInitial: r.customerName.characters.first.toUpperCase(),
    partySub: r.actorName == null ? '' : 'by ${r.actorName}',
    docNo: r.receiptNumber,
    time: time,
    lines: [
      for (final l in r.lines)
        HistoryLine(
          label: l.productName,
          qtyText: l.qtyText,
          amountMinor: l.amountMinorUnits,
        ),
    ],
    chips: [
      if (r.isSwap)
        const StatusChipData('Swapped', tone: StatusTone.amber)
      else
        const StatusChipData('Refunded', tone: StatusTone.red),
      if (method.isNotEmpty && !r.isSwap)
        StatusChipData(method, tone: StatusTone.grey),
    ],
    totalMinor: r.refundMinorUnits > 0 ? r.refundMinorUnits : null,
    totalTone: HistoryTotalTone.red,
    voidNote: r.refundMinorUnits == 0
        ? (r.note ?? 'No money back')
        : (r.note == 'Items were not recorded then' ? r.note : null),
    filterKeys: r.isFaktur ? const {'refunds', 'faktur'} : const {'refunds'},
    searchText: [
      r.customerName,
      r.receiptNumber,
      r.actorName ?? '',
      for (final l in r.lines) l.productName,
    ].join(' ').toLowerCase(),
    day: DateTime(time.year, time.month, time.day),
  );
}

/// One refund opened from the history: its items, money, method, person,
/// time and the sale it belongs to.
class _RefundDetailScreen extends StatelessWidget {
  final PickupRefund refund;

  const _RefundDetailScreen({required this.refund});

  @override
  Widget build(BuildContext context) {
    final r = refund;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: r.customerName,
        chips: [
          if (r.isSwap)
            const StatusChip('Swapped', tone: StatusTone.amber)
          else
            const StatusChip('Refunded', tone: StatusTone.red),
        ],
      ),
      body: AppBackground(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
          children: [
            KitCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SummaryRow('Customer', r.customerName),
                  SummaryRow('Receipt', r.receiptNumber),
                  SummaryRow('Sale date', formatAddisDateTime(r.saleDate)),
                  SummaryRow('Refunded', formatAddisDateTime(r.createdAt)),
                  SummaryRow('By', r.actorName ?? r.createdBy),
                  if (r.isSwap)
                    SummaryRow(
                      'Swapped for',
                      r.note!.substring('SWAP:'.length),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            KitCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const KitCardTitle('Items'),
                  if (r.lines.isEmpty)
                    Text(
                      'No goods were recorded on this refund.',
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 13,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  for (final l in r.lines)
                    SummaryRow(
                      l.productName,
                      '${l.qtyText} · ${formatMoney(l.amountMinorUnits)}',
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            KitCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const KitCardTitle('Money back'),
                  if (r.parts.isEmpty)
                    const SummaryRow('Given back', 'No money back'),
                  for (final p in r.parts)
                    SummaryRow(
                      switch (p.method) {
                        'BANK' => p.bankName == null
                            ? 'Bank'
                            : 'Bank · ${p.bankName}',
                        'LOAN' => 'Loan',
                        _ => 'Cash',
                      },
                      formatMoney(p.amountMinorUnits),
                    ),
                  SummaryRow('Total', formatMoney(r.refundMinorUnits)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class PickupHistorySource implements HistorySource {
  /// Null keeps only fakturs, as in [PickupsScreen].
  final PickupRepository? repository;
  final BulkOrderRepository? bulkOrders;
  final User? currentUser;
  final Map<String, WaitingPickupOrder> _sales = {};
  final Map<String, PickupRefund> _refunds = {};
  final Map<String, BulkOrder> _fakturs = {};

  PickupHistorySource(this.repository, {this.bulkOrders, this.currentUser});

  @override
  List<HistoryFilter> get filters => repository == null
      ? const []
      : [
        if (bulkOrders != null) ...const [
          HistoryFilter('normal', 'Normal'),
          HistoryFilter('faktur', 'Faktur'),
        ],
        const HistoryFilter('refunds', 'Refunds'),
      ];

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    _sales.clear();
    _refunds.clear();
    _fakturs.clear();
    final entries = <HistoryEntry>[];
    // Refunds are listed on the day they were made, not the day of the sale.
    for (final refund in [
      ...?await repository?.listRefunds(from: range.start, to: range.end),
      ...?await repository?.listFakturRefunds(from: range.start, to: range.end),
    ]) {
      final entry = _refundEntry(refund);
      _refunds[entry.id] = refund;
      entries.add(entry);
    }
    for (final sale
        in await repository?.listDone(from: range.start) ??
            const <WaitingPickupOrder>[]) {
      if (sale.saleDate.isBefore(range.start) ||
          !sale.saleDate.isBefore(range.end)) {
        continue;
      }
      // Goods all refunded and none collected: the refund is its own entry.
      final allRefunded =
          sale.lines.any((l) => l.cancelledMilliunits > 0) &&
          sale.lines.every((l) => l.collectedMilliunits == 0);
      if (allRefunded) continue;
      _sales[sale.saleId] = sale;
      entries.add(_doneEntry(sale));
    }
    final bulk = bulkOrders;
    if (bulk == null) return entries;
    for (final order in await bulk.list()) {
      for (final entry in fakturGiveEntries(order, range, pickup: true)) {
        _fakturs[entry.id] = order;
        entries.add(entry);
      }
    }
    return entries;
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) =>
      HistorySummary([HistorySummaryItem('${visible.length} ቀሪ እቃ', '')]);

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    final refund = _refunds[entry.id];
    if (refund != null) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => _RefundDetailScreen(refund: refund)),
      );
      return;
    }
    final sale = _sales[entry.id];
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => sale != null
            ? _DonePickupDetail(
                order: sale,
                repository: repository!,
                currentUser: currentUser,
              )
            : FakturGiveDetail(order: _fakturs[entry.id]!, entry: entry),
      ),
    );
  }
}

class FakturPickupDetail extends StatefulWidget {
  final BulkOrder order;
  final BulkOrderRepository repository;
  final PickupRepository? refundsRepository;
  final User currentUser;
  final String city;
  final String phone;
  final String store;
  final VoidCallback? onChanged;

  const FakturPickupDetail({
    super.key,
    required this.order,
    required this.repository,
    this.refundsRepository,
    required this.currentUser,
    required this.city,
    required this.phone,
    required this.store,
    this.onChanged,
  });

  @override
  State<FakturPickupDetail> createState() => FakturPickupDetailState();
}

class FakturPickupDetailState extends State<FakturPickupDetail> {
  late BulkOrder _order = widget.order;
  final _controllers = <String, TextEditingController>{};
  List<PickupRefund> _refunds = const [];
  String? _refundError;
  bool _busy = false;
  bool get _canGive =>
      widget.currentUser.mayDo('pickup_give') ||
      widget.currentUser.can('bulk_orders_take');
  // as the server: a Faktur page without its own entry may still refund
  bool get _canRefund =>
      widget.currentUser.mayDo('pickup_refund') ||
      widget.currentUser.mayAsk('pickup_refund') ||
      (widget.currentUser.can('bulk_orders') &&
          !widget.currentUser.permissions.any(
            (p) => p.startsWith('pickup_refund:'),
          ));
  List<BulkOrderLine> get _lines => [
    for (final l in _order.lines)
      if (!l.isDeleted && BulkOrderMath.isLeftForPickup(l, _order.takes)) l,
  ];
  int _left(BulkOrderLine l) => BulkOrderMath.leftForPickup(l, _order.takes);
  int _given(BulkOrderLine l) => BulkOrderMath.taken(l, _order.takes);

  /// What is left, at the price it was sold for.
  String _sold(BulkOrderLine l) =>
      formatMoney(BulkOrderMath.cancelValue(l, _left(l)));
  int _value(BulkOrderLine l) =>
      (MoneyUtils.stringToMilliunits(_controllers[l.id]?.text ?? '0') ?? 0)
          .clamp(0, _left(l));
  String _qty(BulkOrderLine l, int n) => '${_q(n)} ${l.unitLabel ?? ''}'.trim();

  @override
  void initState() {
    super.initState();
    for (final l in _lines) {
      _controllers[l.id] = TextEditingController(text: '0');
    }
    final now = DateTime.now();
    widget.refundsRepository?.listFakturRefunds(
      orderId: _order.id,
      from: now.subtract(const Duration(days: 3650)),
      to: now.add(const Duration(days: 1)),
    ).then((rows) {
      if (mounted) setState(() => _refunds = rows);
    }).catchError((Object e) {
      if (mounted) setState(() => _refundError = friendlyError(e));
    });
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<pw.Document> _print() async => buildTablePrint(
    title: _order.numberLabel,
    subtitle: _order.customerName ?? '',
    header: await loadPrintHeader(),
    headers: const ['Item', 'Left', 'Sold price'],
    rightAligned: const {1, 2},
    rows: [
      for (final l in _lines)
          [
            l.productNameSnapshot,
            _qty(l, _left(l)),
            _sold(l),
          ],
    ],
  );

  Future<void> _handOver() async {
    if (!_canGive || _busy) return;
    final pending = {
      for (final l in _lines)
        if (_value(l) > 0) l.id: _value(l),
    };
    if (pending.isEmpty) return;
    setState(() => _busy = true);
    final ok = await runAction<bool>(
      context,
      action: () async {
        for (final e in pending.entries) {
          await widget.repository.take(
            lineId: e.key,
            quantityMilliunits: e.value,
            userId: widget.currentUser.id,
          );
          widget.onChanged?.call();
        }
        return true;
      },
      successTitle: 'Handed over',
      successDetail: (_) => _order.numberLabel,
      failTitle: 'Not handed over',
    );
    if (!mounted) return;
    await _showFresh();
    if (mounted && ok != true) widget.onChanged?.call();
  }

  Widget _named(BulkOrderLine l, Widget cell) {
    if (!widget.currentUser.mayDo('give_undo') ||
        _order.archivedAt != null ||
        BulkOrderMath.taken(l, _order.takes) <= 0) {
      return cell;
    }
    return Row(
      children: [
        Expanded(child: cell),
        MoreMenu(
          items: [
            MoreMenuItem(label: 'Undo give', onTap: () => _undoGive(l)),
          ],
        ),
      ],
    );
  }

  Future<void> _undoGive(BulkOrderLine l) async {
    await showTakeQuantitySheet(
      context,
      title: l.productNameSnapshot,
      unitLabel: l.unitLabel ?? '',
      maxMilli: BulkOrderMath.taken(l, _order.takes),
      confirmLabel: 'Undo give',
      onConfirm: (milli) async {
        final qty = _qty(l, milli);
        final yes = await confirmAction(
          context,
          title: 'Undo giving $qty of ${l.productNameSnapshot}?',
          message: 'The list opens again.',
          confirmLabel: 'Undo give',
          danger: true,
        );
        if (!yes || !mounted) return false;
        final done = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.untake(
              lineId: l.id,
              quantityMilliunits: milli,
              userId: widget.currentUser.id,
            );
            return true;
          },
          successTitle: 'Give undone',
          successDetail: (_) => l.productNameSnapshot,
          failTitle: 'Could not undo give',
        );
        if (done == true && mounted) {
          widget.onChanged?.call();
          await _showFresh();
        }
        return done == true;
      },
    );
  }

  /// Shows what is left after a change, and closes when nothing is.
  Future<void> _showFresh() async {
    BulkOrder? fresh;
    try {
      fresh = await widget.repository.get(_order.id);
    } catch (_) {
      // The change may be saved already: the boxes are cleared below, so a
      // second tap cannot do it again.
    }
    if (!mounted) return;
    if (fresh != null && !fresh.hasPickupLeft) {
      closeOnce(context);
      return;
    }
    setState(() {
      _order = fresh ?? _order;
      _busy = false;
      for (final c in _controllers.values) {
        c.text = '0';
      }
    });
  }

  /// Gives the money back and puts the goods back in stock, for all the items
  /// left or only the chosen ones.
  Future<void> _refund() async {
    if (!_canRefund || _busy) return;
    final lines = [
      for (final l in _lines)
        if (_left(l) > 0) l,
    ];
    if (lines.isEmpty) return;
    // Starts with what was chosen on the page, else with 0.
    final boxes = {
      for (final l in lines) l.id: TextEditingController(text: _q(_value(l))),
    };
    final choice = MoneyBackChoice();
    var quantities = <String, int>{};
    var worth = 0;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          quantities = {};
          worth = 0;
          for (final l in lines) {
            final milli =
                (MoneyUtils.stringToMilliunits(boxes[l.id]!.text.trim()) ?? 0)
                    .clamp(0, _left(l));
            if (milli == 0) continue;
            quantities[l.id] = milli;
            worth += BulkOrderMath.cancelValue(l, milli);
          }
          final restFits = worth <= _order.balance;
          if (choice.method == 'REST' && !restFits) choice.method = 'CASH';
          return KitDialog(
            title: 'Refund ቀሪ እቃ',
            badge: StatusChip(_order.numberLabel, tone: StatusTone.blue),
            body: [
              for (final l in lines)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: LineItemCell(
                          l.productNameSnapshot,
                          sub: 'Up to ${_qty(l, _left(l))}',
                        ),
                      ),
                      QtyStepper(
                        controller: boxes[l.id]!,
                        fieldKey: ValueKey('faktur_refund_${l.id}'),
                        max: _left(l),
                        onChanged: (_) => setLocal(() {}),
                      ),
                    ],
                  ),
                ),
              if (lines.length > 1)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () => setLocal(() {
                      for (final l in lines) {
                        boxes[l.id]!.text = _q(_left(l));
                      }
                    }),
                    child: const Text('All items'),
                  ),
                ),
              if (boxes.values.any(quantityUnreadable))
                _quantityWarning(quantityHelp),
              const KitDivider(),
              SummaryRow('Value of the items', formatMoney(worth)),
              SummaryRow(
                'Money back',
                formatMoney(choice.method == 'REST' ? 0 : worth),
                bold: true,
              ),
              if (worth > 0) ...[
                const SizedBox(height: 6),
                MoneyBackPicker(
                  choice: choice,
                  total: worth,
                  allowRest: restFits,
                  onChanged: () => setLocal(() {}),
                ),
              ],
            ],
            actions: [
              BusyButton(
                label: 'Back',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(false),
              ),
              BusyButton(
                key: const Key('faktur_refund_confirm'),
                label: 'Refund',
                onPressed:
                    quantities.isEmpty ||
                        boxes.values.any(quantityUnreadable) ||
                        (worth > 0 && !choice.ready(worth))
                    ? null
                    : () async => Navigator.of(ctx).pop(true),
              ),
            ],
          );
        },
      ),
    );
    if (go != true || !mounted) return;
    setState(() => _busy = true);
    final way = choice.way;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.cancelLines(
          orderId: _order.id,
          quantitiesMilliunits: quantities,
          refundMethod: worth > 0 ? way.method : null,
          refundCashMinor: way.cashMinor,
          bankName: way.bankName,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Refunded',
      successDetail: (_) => worth > 0 && way.method != 'REST'
          ? 'Refund ${MoneyUtils.formatBr(worth)}'
          : 'Stock is back on the shelf',
      failTitle: 'Not refunded',
    );
    if (!mounted) return;
    if (ok != true) {
      setState(() => _busy = false);
      return;
    }
    widget.onChanged?.call();
    await _showFresh();
  }

  void _all() {
    setState(() {
      for (final l in _lines) {
        _controllers[l.id]!.text = _q(_left(l));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final later = _order.takes.where((t) => t.isLater).toList()
      ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    String lineText(BulkOrderTake t) {
      final l = _order.lines.where((l) => l.id == t.lineId).firstOrNull;
      return l == null
          ? _q(t.quantityMilliunits)
          : '${l.productNameSnapshot} ${_qty(l, t.quantityMilliunits)}';
    }
    final history = <({DateTime time, String text})>[];
    for (final t in _order.takes.where((t) => t.isTake)) {
      final name = (t.createdByName ?? '').trim();
      history.add((
        time: t.createdAt,
        text: '● ${isPickupTake(_order, t) ? 'Handed over' : 'Given by warehouse'}: '
            '${lineText(t)} ${formatAddisDateTime(t.createdAt)}'
            '${name.isEmpty ? '' : ' · $name'}',
      ));
    }
    final laterGroups = <DateTime, List<BulkOrderTake>>{};
    for (final t in later) {
      laterGroups.putIfAbsent(t.createdAt, () => []).add(t);
    }
    for (final group in laterGroups.entries) {
      history.add((
        time: group.key,
        text: '● Sent to ቀሪ እቃ: ${group.value.map(lineText).join(', ')} '
            '${formatAddisDateTime(group.key)}',
      ));
    }
    for (final refund in _refunds) {
      if (refund.saleId != _order.id) continue;
      final items = [
        for (final l in refund.lines) '${l.productName} ${l.qtyText}',
      ];
      history.add((
        time: refund.createdAt,
        text: '● Refund${refund.refundMinorUnits > 0
            ? ' ${formatMoney(refund.refundMinorUnits)}'
            : ''}: ${items.isEmpty ? (refund.note ?? 'No money back') : items.join(', ')} '
            '${formatAddisDateTime(refund.createdAt)}',
      ));
    }
    history.sort((a, b) => b.time.compareTo(a.time));

    Widget stepper(BulkOrderLine l) => _left(l) <= 0
        ? const SizedBox.shrink()
        : QtyStepper(
            controller: _controllers[l.id]!,
            max: _left(l),
            onChanged: (_) => setState(() {}),
          );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: _order.customerName ?? _order.numberLabel,
        actions: [
          RoundIconButton(
            icon: CupertinoIcons.printer,
            tooltip: 'Print',
            onTap: () => printDocument(
              context,
              _print,
              printFileName('Faktur', _order.numberLabel),
            ),
          ),
        ],
      ),
      body: AppBackground(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_refundError != null) Text(_refundError!),
            KitCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text([widget.phone.trim(), widget.city.trim()]
                      .where((s) => s.isNotEmpty).join(' · ')),
                  const SizedBox(height: 8),
                  Text(
                    [
                      '${_order.numberLabel} left ${formatAddisDateTime(later.first.createdAt)}',
                      if (widget.store != '—') widget.store,
                    ].join(' · '),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            LinesTable(
              rowCount: _lines.length,
              phoneBreakpoint: 780,
              columns: const [
                LinesTableColumn('Item', flex: 4),
                LinesTableColumn('Bought', width: 90, align: TextAlign.right),
                LinesTableColumn('Given', width: 90, align: TextAlign.right),
                LinesTableColumn('Left', width: 90, align: TextAlign.right),
                LinesTableColumn(
                  'Sold price',
                  width: 130,
                  align: TextAlign.right,
                ),
                LinesTableColumn(
                  'Hand over now',
                  width: 180,
                  align: TextAlign.right,
                ),
              ],
              cells: (i) {
                final l = _lines[i];
                return [
                  _named(
                    l,
                    LineItemCell(
                      l.productNameSnapshot,
                      sub: l.cancelledMilliunits > 0
                          ? '${_qty(l, l.cancelledMilliunits)} refunded'
                          : null,
                    ),
                  ),
                  LineAmountCell(_qty(l, l.quantityMilliunits), bold: false),
                  LineAmountCell(_qty(l, _given(l)), bold: false),
                  LineAmountCell(_qty(l, _left(l))),
                  LineAmountCell(_sold(l)),
                  if (_canGive) stepper(l) else const SizedBox.shrink(),
                ];
              },
              phoneRow: (i) {
                final l = _lines[i];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _named(
                      l,
                      LineItemCell(
                        '${i + 1}. ${l.productNameSnapshot}',
                        sub: [
                          'Bought ${_qty(l, l.quantityMilliunits)}',
                          'Given ${_qty(l, _given(l))}',
                          if (l.cancelledMilliunits > 0)
                            'Refunded ${_qty(l, l.cancelledMilliunits)}',
                          'Left ${_qty(l, _left(l))}',
                          'Sold price ${_sold(l)}',
                        ].join(' · '),
                      ),
                    ),
                    if (_canGive) stepper(l),
                  ],
                );
              },
            ),
            if (_canGive && _controllers.values.any(quantityUnreadable))
              _quantityWarning(quantityHelp),
            if (_canGive || _canRefund) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  if (_canGive) ...[
                    BusyButton(
                      label: 'All',
                      style: BusyButtonStyle.outline,
                      onPressed: _busy ? null : () async => _all(),
                    ),
                    const SizedBox(width: 10),
                    Flexible(
                      child: BusyButton(
                        label: 'Hand over',
                        onPressed:
                            !_busy &&
                                !_controllers.values.any(quantityUnreadable) &&
                                _lines.any((l) => _value(l) > 0)
                            ? _handOver
                            : null,
                      ),
                    ),
                    const SizedBox(width: 10),
                  ],
                  if (_canRefund)
                    Flexible(
                      child: BusyButton(
                        key: const Key('faktur_refund'),
                        label: 'Refund',
                        style: BusyButtonStyle.danger,
                        onPressed: !_busy && _lines.any((l) => _left(l) > 0)
                            ? _refund
                            : null,
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _orderKey(WaitingPickupOrder o) => [
  o.saleId,
  for (final l in o.lines)
    '${l.collectedMilliunits}/${l.cancelledMilliunits}/'
        '${l.waitingMilliunits}/${l.atWarehouseMilliunits}',
].join('|');

/// Phone / pushed detail of one waiting sale. Reloads the order after each
/// change and closes when nothing is left waiting.
class PickupDetailScreen extends StatefulWidget {
  final WaitingPickupOrder order;
  final PickupRepository repository;
  final User currentUser;
  final PickupSwapLauncher? swapLauncher;
  final VoidCallback? onChanged;

  const PickupDetailScreen({
    super.key,
    required this.order,
    required this.repository,
    required this.currentUser,
    this.swapLauncher,
    this.onChanged,
  });

  @override
  State<PickupDetailScreen> createState() => _PickupDetailScreenState();
}

class _PickupDetailScreenState extends State<PickupDetailScreen> {
  late WaitingPickupOrder _order = widget.order;

  Future<void> _reload() async {
    widget.onChanged?.call();
    try {
      final all = await widget.repository.listWaiting();
      if (!mounted) return;
      final fresh = all.where((o) => o.saleId == _order.saleId).firstOrNull;
      if (fresh == null) {
        closeOnce(context);
        return;
      }
      setState(() => _order = fresh);
    } catch (_) {
      // The panel keeps the last known numbers; the list reloads on pop.
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(title: _order.customerName),
      body: AppBackground(
        child: PickupDetailPanel(
          key: ValueKey(_orderKey(_order)),
          order: _order,
          repository: widget.repository,
          currentUser: widget.currentUser,
          swapLauncher: widget.swapLauncher,
          onChanged: _reload,
          showTitle: false,
        ),
      ),
    );
  }
}

/// The selected sale: header, items table with "Hand over now" steppers
/// (start at 0, max = waiting here), the default bottom button —
/// "Send to warehouse" for sales from a warehouse store, else "Hand over"
/// (the other action stays in the 3-dot menu) — and the history timeline.
class PickupDetailPanel extends StatefulWidget {
  final WaitingPickupOrder order;
  final PickupRepository repository;
  final User currentUser;
  final PickupSwapLauncher? swapLauncher;
  final VoidCallback onChanged;
  final bool showTitle;

  const PickupDetailPanel({
    super.key,
    required this.order,
    required this.repository,
    required this.currentUser,
    this.swapLauncher,
    required this.onChanged,
    this.showTitle = true,
  });

  @override
  State<PickupDetailPanel> createState() => _PickupDetailPanelState();
}

class _PickupDetailPanelState extends State<PickupDetailPanel> {
  final Map<String, TextEditingController> _handOver = {};
  List<PickupWarehouseStore> _warehouseStores = const [];

  WaitingPickupOrder get _order => widget.order;

  String _lineQty(String saleItemId, int milli) => _order.lines
      .where((l) => l.saleItemId == saleItemId)
      .firstOrNull?.qtyText(milli) ?? _q(milli);

  String _lineName(String saleItemId) => _order.lines
      .where((line) => line.saleItemId == saleItemId)
      .firstOrNull?.productName ?? 'Item';

  @override
  void initState() {
    super.initState();
    for (final line in _order.lines) {
      _handOver[line.saleItemId] = TextEditingController(text: '0');
    }
    _loadWarehouseStores();
  }

  @override
  void dispose() {
    for (final c in _handOver.values) {
      c.dispose();
    }
    super.dispose();
  }


  Future<void> _loadWarehouseStores() async {
    try {
      final stores = await widget.repository.listWarehouseStores();
      if (mounted) setState(() => _warehouseStores = stores);
    } catch (_) {
      // No store access: Send to warehouse stays disabled.
    }
  }

  int _handOverOf(WaitingPickupLine line) =>
      MoneyUtils.stringToMilliunits(_handOver[line.saleItemId]!.text.trim()) ??
      -1;

  Map<String, int>? get _handOverMap {
    final out = <String, int>{};
    for (final line in _order.lines) {
      final q = _handOverOf(line);
      if (q < 0 || q > line.freeMilliunits) return null;
      if (q > 0) out[line.saleItemId] = q;
    }
    return out;
  }


  Future<void> _handOverNow() async {
    final map = _handOverMap;
    if (map == null || map.isEmpty) return;
    final detail = [
      for (final e in map.entries) '${_lineName(e.key)} ${_lineQty(e.key, e.value)}',
    ].join(' · ');
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.recordPickup(
          saleId: _order.saleId,
          quantitiesMilliunits: map,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Handed over',
      successDetail: (_) => detail,
      failTitle: 'Not handed over',
    );
    if (ok != true || !mounted) return;
    final print = await confirmAction(
      context,
      title: 'Print a ቀሪ እቃ slip?',
      message: detail,
      confirmLabel: 'Print slip',
    );
    if (print && mounted) {
      await printDocument(
        context,
        () => _slip(collected: map),
        printFileName('PickupSlip', _order.receiptNumber),
      );
    }
    widget.onChanged();
  }

  Future<pw.Document> _slip({Map<String, int> collected = const {}}) async {
    final model = PickupSlipModel(
      receiptNumber: _order.receiptNumber,
      customerName: _order.customerName,
      date: _order.saleDate,
      collected: [
        for (final e in collected.entries)
          PickupSlipLine(item: _lineName(e.key), qty: _lineQty(e.key, e.value)),
      ],
      waiting: [
        for (final l in _order.lines)
          if (l.waitingMilliunits - (collected[l.saleItemId] ?? 0) > 0)
            PickupSlipLine(
              item: l.productName,
              qty: l.qtyText(
                l.waitingMilliunits - (collected[l.saleItemId] ?? 0),
              ),
            ),
      ],
    );
    return buildPickupSlipPrint(model: model, header: await loadPrintHeader());
  }

  /// What is left, at the price it was sold for.
  String _sold(WaitingPickupLine l) =>
      formatMoney(_previewRefund({l.saleItemId: l.waitingMilliunits}));

  /// These are still left, but the warehouse hands them over, not this page.
  String? _atWarehouse(WaitingPickupLine l) => l.atWarehouseMilliunits > 0
      ? '${l.qtyText(l.atWarehouseMilliunits)} at the warehouse'
      : null;

  int _previewRefund(Map<String, int> cancel) {
    final selected =
        _order.lines
            .where((line) => (cancel[line.saleItemId] ?? 0) > 0)
            .toList()
          ..sort((a, b) => a.saleItemId.compareTo(b.saleItemId));
    final shares = CollectLaterMath.cancelRefundShares([
      for (final line in selected)
        (
          revenueMinor: line.revenueMinorUnits,
          qtyMilliunits: cancel[line.saleItemId]!,
          orderedMilliunits: line.orderedMilliunits,
        ),
    ]);
    return shares.fold<int>(0, (sum, share) => sum + share);
  }

  /// Per-line quantity dialog shared by Send / Cancel / Swap. Steppers
  /// start at [start] and stop at [maxOf]; returns the non-zero map.
  Future<
    ({Map<String, int> qty, String? storeId, RefundWay way})?
  >
  _qtyDialog({
    required String title,
    required String confirmLabel,
    required int Function(WaitingPickupLine) maxOf,
    required int Function(WaitingPickupLine) start,
    bool pickStore = false,
    bool refund = false,
    bool danger = false,
  }) async {
    final lines = [
      for (final l in _order.lines)
        if (maxOf(l) > 0) l,
    ];
    final controllers = {
      for (final l in lines)
        l.saleItemId: TextEditingController(text: _q(start(l))),
    };
    // Preselect the sale's own warehouse store when the directory
    // knows it — the primary action opens the dialog for exactly this sale.
    String? storeId = _warehouseStores.any((s) => s.id == _order.saleStoreId)
        ? _order.saleStoreId
        : _warehouseStores.firstOrNull?.id;
    final hasLoan = refund && _order.loanMinorUnits > 0;
    final choice = MoneyBackChoice(
      method: hasLoan && _order.loanAvailableMinorUnits > 0 ? 'LOAN' : 'CASH',
    );
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final map = <String, int>{};
          var invalid = false;
          for (final l in lines) {
            final v =
                MoneyUtils.stringToMilliunits(
                  controllers[l.saleItemId]!.text.trim(),
                ) ??
                -1;
            if (v < 0 || v > maxOf(l)) invalid = true;
            if (v > 0) map[l.saleItemId] = v;
          }
          final refundMinor = refund && !invalid ? _previewRefund(map) : 0;
          final loanFits =
              hasLoan &&
              refundMinor <= _order.loanAvailableMinorUnits;
          if (choice.method == 'LOAN' && !loanFits) choice.method = 'CASH';

          return KitDialog(
            title: title,
            badge: StatusChip(_order.receiptNumber, tone: StatusTone.blue),
            body: [
              if (pickStore) ...[
                const KitLabel('Warehouse store'),
                KitSelect<String>(
                  value: storeId,
                  options: [
                    for (final s in _warehouseStores) KitOption(s.id, s.name),
                  ],
                  onChanged: (v) => setLocal(() => storeId = v),
                ),
                const SizedBox(height: 12),
              ],
              for (final l in lines)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: LineItemCell(
                          l.productName,
                          sub: 'Up to ${l.qtyText(maxOf(l))}',
                        ),
                      ),
                      QtyStepper(
                        controller: controllers[l.saleItemId]!,
                        fieldKey: ValueKey('pickup_dialog_${l.saleItemId}'),
                        max: maxOf(l),
                        onChanged: (_) => setLocal(() {}),
                      ),
                    ],
                  ),
                ),
              if (refund && lines.length > 1)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: () => setLocal(() {
                      for (final l in lines) {
                        controllers[l.saleItemId]!.text = _q(maxOf(l));
                      }
                    }),
                    child: const Text('All items'),
                  ),
                ),
              if (refund) ...[
                const KitDivider(),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Refund',
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    Text(
                      formatMoney(refundMinor),
                      style: AppDesign.data(
                        fontSize: 18,
                        weight: FontWeight.w700,
                        color: AppDesign.textStrong,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                MoneyBackPicker(
                  choice: choice,
                  total: refundMinor,
                  loanMinor: hasLoan ? _order.loanMinorUnits : 0,
                  loanFits: loanFits,
                  onChanged: () => setLocal(() {}),
                ),
              ],
              if (invalid)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _quantityWarning('Check the quantities.'),
                ),
            ],
            actions: [
              BusyButton(
                label: 'Back',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(false),
              ),
              BusyButton(
                key: const Key('pickup_dialog_confirm'),
                label: confirmLabel,
                style: danger
                    ? BusyButtonStyle.danger
                    : BusyButtonStyle.primary,
                onPressed:
                    invalid ||
                        map.isEmpty ||
                        (pickStore && storeId == null) ||
                        (refund && !choice.ready(refundMinor))
                    ? null
                    : () async => Navigator.of(ctx).pop(true),
              ),
            ],
          );
        },
      ),
    );
    final map = <String, int>{};
    for (final l in lines) {
      final v =
          MoneyUtils.stringToMilliunits(
            controllers[l.saleItemId]!.text.trim(),
          ) ??
          0;
      if (v > 0) map[l.saleItemId] = v;
    }
    if (result != true) return null;
    return (
      qty: map,
      storeId: storeId,
      way: choice.way,
    );
  }

  Future<void> _send() async {
    final picked = await _qtyDialog(
      title: 'Send to warehouse',
      confirmLabel: 'Send',
      maxOf: (l) => l.freeMilliunits,
      start: (_) => 0,
      pickStore: true,
    );
    if (picked == null || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.sendToWarehouse(
          saleId: _order.saleId,
          quantitiesMilliunits: picked.qty,
          warehouseStoreId: picked.storeId!,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Sent to warehouse',
      successDetail: (_) => [
        for (final e in picked.qty.entries)
          '${_lineName(e.key)} ${_lineQty(e.key, e.value)}',
      ].join(' · '),
      failTitle: 'Not sent',
    );
    if (ok == true) widget.onChanged();
  }

  Future<void> _cancel() async {
    final picked = await _qtyDialog(
      title: 'Refund ቀሪ እቃ',
      confirmLabel: 'Refund',
      maxOf: (l) => l.waitingMilliunits,
      start: (_) => 0,
      refund: true,
    );
    if (picked == null || !mounted) return;
    final ok = await runAction<int>(
      context,
      action: () => widget.repository.cancelRemainder(
        saleId: _order.saleId,
        cancelMilliunits: picked.qty,
        refundMethod: picked.way.method,
        refundCashMinor: picked.way.cashMinor,
        bankName: picked.way.bankName,
        userId: widget.currentUser.id,
      ),
      successTitle: 'Refunded',
      successDetail: (refund) => refund > 0
          ? 'Refund ${MoneyUtils.formatBr(refund)}'
          : 'Stock is back on the shelf',
      failTitle: 'Not refunded',
      instead: (e) async =>
          await offerToAsk(
            context,
            e,
            action: 'pickup_refund',
            targetId: _order.saleId,
            wanted: cancelRemainderBody(
              saleId: _order.saleId,
              cancelMilliunits: picked.qty,
              refundMethod: picked.way.method,
              refundCashMinor: picked.way.cashMinor,
              bankName: picked.way.bankName,
            ),
            line: 'Refund goods waiting for ${_order.customerName}',
            userId: widget.currentUser.id,
          )
          ? 0
          : null,
    );
    if (ok != null) widget.onChanged();
  }

  Future<void> _undoHandOver() async {
    final picked = await _qtyDialog(
      title: 'Undo hand-over',
      confirmLabel: 'Undo hand-over',
      maxOf: (l) => l.collectedMilliunits,
      start: (_) => 0,
    );
    if (picked == null || !mounted) return;
    final what = [
      for (final e in picked.qty.entries)
        '${_lineQty(e.key, e.value)} of ${_lineName(e.key)}',
    ].join(', ');
    final yes = await confirmAction(
      context,
      title: 'Undo giving $what?',
      message: 'The list opens again.',
      confirmLabel: 'Undo give',
      danger: true,
    );
    if (!yes || !mounted) return;
    await runAction<bool>(
      context,
      action: () async {
        for (final e in picked.qty.entries) {
          await widget.repository.undoPickup(
            saleId: _order.saleId,
            saleItemId: e.key,
            quantityMilliunits: e.value,
            userId: widget.currentUser.id,
          );
        }
        return true;
      },
      successTitle: 'Give undone',
      successDetail: (_) => what,
      failTitle: 'Not undone',
    );
    widget.onChanged();
  }

  Future<void> _swap() async {
    final launcher = widget.swapLauncher;
    if (launcher == null) return;
    final picked = await _qtyDialog(
      title: 'Swap item',
      confirmLabel: 'Continue to sale',
      maxOf: (l) => l.waitingMilliunits,
      start: (l) => l.waitingMilliunits,
    );
    if (picked == null || !mounted) return;
    await launcher(
      context,
      order: _order,
      cancelMilliunits: picked.qty,
      refundMinor: _previewRefund(picked.qty),
    );
    if (mounted) widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final freeAny = _order.lines.any((l) => l.freeMilliunits > 0);
    final waitingAny = _order.lines.any((l) => l.waitingMilliunits > 0);
    final map = _handOverMap;
    // A sale from a warehouse (auto_picklist) store defaults to sending
    // its goods to that warehouse — "Send to warehouse" becomes the primary
    // bottom button and "Hand over now" moves into the 3-dot menu. Sellable
    // stores keep today's behaviour.
    final fromWarehouse = _order.saleFromWarehouseStore;
    final canSend = freeAny && _warehouseStores.isNotEmpty;
    final handOverReady = map != null && map.isNotEmpty;
    final menu = MoreMenu(
      items: [
        if (!fromWarehouse)
          MoreMenuItem(
            label: 'Send to warehouse…',
            enabled: canSend,
            onTap: _send,
          )
        else
          MoreMenuItem(
            label: 'Hand over now…',
            enabled: handOverReady,
            onTap: _handOverNow,
          ),
        if (widget.currentUser.mayDo('pickup_swap') &&
            widget.swapLauncher != null)
          MoreMenuItem(label: 'Swap item…', enabled: waitingAny, onTap: _swap),
        if (widget.currentUser.mayDo('give_undo') &&
            _order.lines.any((l) => l.collectedMilliunits > 0))
          MoreMenuItem(label: 'Undo hand-over…', onTap: _undoHandOver),
        MoreMenuItem(
          label: 'Print slip',
          onTap: () => printDocument(
            context,
            _slip,
            printFileName('PickupSlip', _order.receiptNumber),
          ),
        ),
      ],
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
      children: [
        RequestsCard(
          userId: widget.currentUser.id,
          targetId: _order.saleId,
          onAnswered: widget.onChanged,
        ),
        KitCard(
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (widget.showTitle)
                      Text(
                        _order.customerName,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    Text(
                      '${_order.receiptNumber} · '
                      '${formatAddisDateTime(_order.saleDate)}',
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 12.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                ),
              ),
              RoundIconButton(
                icon: CupertinoIcons.printer,
                tooltip: 'Print slip',
                onTap: () => printDocument(
                  context,
                  _slip,
                  printFileName('PickupSlip', _order.receiptNumber),
                ),
              ),
              const SizedBox(width: 6),
              menu,
            ],
          ),
        ),
        const SizedBox(height: 14),
        LinesTable(
          rowCount: _order.lines.length,
          phoneBreakpoint: 760,
          columns: const [
            LinesTableColumn('Item', flex: 4),
            LinesTableColumn('Left', width: 110, align: TextAlign.right),
            LinesTableColumn('Sold price', width: 130, align: TextAlign.right),
            LinesTableColumn(
              'Hand over now',
              width: 164,
              align: TextAlign.right,
            ),
          ],
          cells: (i) {
            final l = _order.lines[i];
            return [
              LineItemCell(
                l.productName,
                sub: _atWarehouse(l),
              ),
              LineAmountCell(
                l.qtyText(l.waitingMilliunits),
                color: l.waitingMilliunits > 0 ? AppDesign.amountAmber : null,
              ),
              LineAmountCell(_sold(l)),
              Align(alignment: Alignment.centerRight, child: _stepper(l)),
            ];
          },
          phoneRow: (i) {
            final l = _order.lines[i];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LineItemCell(
                  '${i + 1}. ${l.productName}',
                  sub: [
                    'Left ${l.qtyText(l.waitingMilliunits)}',
                    'Sold price ${_sold(l)}',
                    ?_atWarehouse(l),
                  ].join(' · '),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Hand over now',
                        style: TextStyle(
                          color: AppDesign.textSecondary,
                          fontSize: 12.5,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                    _stepper(l),
                  ],
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: isPhone(context) ? double.infinity : 430,
            ),
            child: Row(
              children: [
                if (widget.currentUser.mayDo('pickup_refund') ||
                    widget.currentUser.mayAsk('pickup_refund')) ...[
                  Expanded(
                    flex: 2,
                    child: BusyButton(
                      key: const Key('pickup_refund'),
                      label: widget.currentUser.mayAsk('pickup_refund')
                          ? 'Ask to refund'
                          : 'Refund',
                      style: BusyButtonStyle.danger,
                      big: true,
                      onPressed: waitingAny ? _cancel : null,
                    ),
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  flex: 3,
                  child: BusyButton(
                    key: Key(
                      fromWarehouse
                          ? 'pickup_send_primary'
                          : 'pickup_hand_over',
                    ),
                    label: fromWarehouse ? 'Send to warehouse' : 'Hand over',
                    big: true,
                    onPressed: fromWarehouse
                        ? (canSend ? _send : null)
                        : (handOverReady ? _handOverNow : null),
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 18),
      ],
    );
  }

  Widget _stepper(WaitingPickupLine l) {
    if (l.freeMilliunits <= 0) {
      return Text(
        '—',
        style: TextStyle(color: AppDesign.textMuted, fontSize: 13),
      );
    }
    return QtyStepper(
      controller: _handOver[l.saleItemId]!,
      fieldKey: ValueKey('pickup_hand_${l.saleItemId}'),
      max: l.freeMilliunits,
      onChanged: (_) => setState(() {}),
    );
  }
}

/// Read-only detail of a fully collected/cancelled sale:
/// header card, the final Bought | Collected | Cancelled split and the
/// pickup history. No steppers, no actions.
class _DonePickupDetail extends StatefulWidget {
  final WaitingPickupOrder order;
  final PickupRepository repository;
  final User? currentUser;

  const _DonePickupDetail({
    required this.order,
    required this.repository,
    this.currentUser,
  });

  @override
  State<_DonePickupDetail> createState() => _DonePickupDetailState();
}

class _DonePickupDetailState extends State<_DonePickupDetail> {
  WaitingPickupOrder get _order => widget.order;
  List<PickupHistoryRow> _history = const [];

  String _lineQty(String saleItemId, int milli) => _order.lines
      .where((l) => l.saleItemId == saleItemId)
      .firstOrNull?.qtyText(milli) ?? _q(milli);

  String _lineName(String saleItemId) =>
      _order.lines
          .where((l) => l.saleItemId == saleItemId)
          .firstOrNull
          ?.productName ??
      'Item';

  @override
  void initState() {
    super.initState();
    _loadHistory();
  }

  Widget _named(WaitingPickupLine l, Widget cell) {
    if (!(widget.currentUser?.mayDo('give_undo') ?? false) ||
        l.collectedMilliunits <= 0) {
      return cell;
    }
    return Row(
      children: [
        Expanded(child: cell),
        MoreMenu(
          items: [
            MoreMenuItem(label: 'Undo hand-over', onTap: () => _undo(l)),
          ],
        ),
      ],
    );
  }

  Future<void> _undo(WaitingPickupLine l) async {
    var undone = false;
    await showTakeQuantitySheet(
      context,
      title: l.productName,
      unitLabel: '',
      maxMilli: l.collectedMilliunits,
      confirmLabel: 'Undo hand-over',
      onConfirm: (milli) async {
        final yes = await confirmAction(
          context,
          title: 'Undo giving ${l.qtyText(milli)} of ${l.productName}?',
          message: 'The list opens again.',
          confirmLabel: 'Undo give',
          danger: true,
        );
        if (!yes || !mounted) return false;
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.undoPickup(
              saleId: _order.saleId,
              saleItemId: l.saleItemId,
              quantityMilliunits: milli,
              userId: widget.currentUser!.id,
            );
            return true;
          },
          successTitle: 'Give undone',
          successDetail: (_) => l.productName,
          failTitle: 'Not undone',
        );
        undone = ok == true;
        return undone;
      },
    );
    if (undone && mounted) Navigator.of(context).pop(true);
  }

  Future<void> _loadHistory() async {
    try {
      final rows = await widget.repository.listHistory(saleId: _order.saleId);
      if (mounted) setState(() => _history = rows);
    } catch (_) {
      // History is informational; the table still shows the final split.
    }
  }

  @override
  Widget build(BuildContext context) {
    final o = _order;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: o.customerName,
        chips: [const StatusChip('Done', tone: StatusTone.green)],
      ),
      body: AppBackground(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
          children: [
            KitCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SummaryRow('Customer', o.customerName),
                  SummaryRow('Receipt', o.receiptNumber),
                  SummaryRow('Date', formatAddisDateTime(o.saleDate)),
                ],
              ),
            ),
            const SizedBox(height: 14),
            LinesTable(
              rowCount: o.lines.length,
              phoneBreakpoint: 640,
              emptyText: 'No items on this sale',
              columns: const [
                LinesTableColumn('Item', flex: 5),
                LinesTableColumn('Bought', width: 90, align: TextAlign.right),
                LinesTableColumn(
                  'Collected',
                  width: 90,
                  align: TextAlign.right,
                ),
                LinesTableColumn(
                  'Cancelled',
                  width: 90,
                  align: TextAlign.right,
                ),
              ],
              cells: (i) {
                final l = o.lines[i];
                return [
                  _named(l, LineItemCell(l.productName)),
                  LineAmountCell(l.qtyText(l.orderedMilliunits), bold: false),
                  LineAmountCell(l.qtyText(l.collectedMilliunits), bold: false),
                  LineAmountCell(
                    l.qtyText(l.cancelledMilliunits),
                    bold: false,
                    color: l.cancelledMilliunits > 0
                        ? AppDesign.amountRed
                        : null,
                  ),
                ];
              },
              phoneRow: (i) {
                final l = o.lines[i];
                return _named(
                  l,
                  LineItemCell(
                    '${i + 1}. ${l.productName}',
                    sub:
                        'Bought ${l.qtyText(l.orderedMilliunits)} · '
                        'Collected ${l.qtyText(l.collectedMilliunits)} · '
                        'Cancelled ${l.qtyText(l.cancelledMilliunits)}',
                  ),
                );
              },
            ),
            const SizedBox(height: 18),
            PickupHistoryCard(
              rows: _history,
              nameOf: _lineName,
              qtyOf: _lineQty,
            ),
          ],
        ),
      ),
    );
  }
}

/// The pickup history timeline shared by the waiting and Done details.
class PickupHistoryCard extends StatelessWidget {
  final List<PickupHistoryRow> rows;
  final String Function(String saleItemId) nameOf;
  final String Function(String saleItemId, int milli) qtyOf;

  const PickupHistoryCard({
    super.key,
    required this.rows,
    required this.nameOf,
    required this.qtyOf,
  });

  String _method(PickupHistoryRow row) => switch (row.refundMethod) {
    'BANK' => row.bankName == null ? 'bank' : 'bank, ${row.bankName}',
    'LOAN' => 'loan',
    _ => 'cash',
  };

  @override
  Widget build(BuildContext context) {
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('History'),
          const SizedBox(height: 6),
          if (rows.isEmpty)
            Text(
              'Nothing collected yet',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 13,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          for (final row in rows.reversed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    margin: const EdgeInsets.only(top: 4),
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: row.kind == 'CANCEL'
                          ? (row.note != null && row.note!.startsWith('SWAP:')
                                ? AppDesign.amountAmber
                                : AppDesign.amountRed)
                          : row.kind == 'UNDO_PICKUP'
                          ? AppDesign.amountAmber
                          : AppDesign.amountGreen,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${row.kind == 'CANCEL' ? (row.note != null && row.note!.startsWith('SWAP:') ? 'Swapped' : 'Cancelled') : row.kind == 'UNDO_PICKUP' ? 'Undone' : 'Handed over'} '
                          '${nameOf(row.saleItemId)} '
                          // The bank part of a refund that was paid both ways
                          // is a row without goods.
                          '${row.quantityMilliunits > 0 ? qtyOf(row.saleItemId, row.quantityMilliunits) : ''}'
                          '${row.refundMinorUnits > 0 ? ' · refund ${formatMoney(row.refundMinorUnits)} ${_method(row)}' : ''}',
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        Text(
                          '${formatAddisDateTime(row.createdAt)}'
                          '${row.actorName == null ? '' : ' · ${row.actorName}'}',
                          style: TextStyle(
                            color: AppDesign.textMuted,
                            fontSize: 11.5,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

Widget _quantityWarning(String text) => Text(
  text,
  style: TextStyle(
    color: AppDesign.amountAmber,
    fontSize: 12,
    fontFamily: AppDesign.fontBody,
  ),
);
