import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/payments/bank_picker.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/printing/templates/pickup_slip_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';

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

/// ቀሪ እቃ: a history list. Pills "Waiting (n)" /
/// "Done" over history-style cards — customer + phone, receipt no on the
/// right, sale date, the first two "item · qty waiting" lines and an amber
/// "n items waiting" chip. Tap pushes the detail: the lines with "Hand over
/// now" steppers starting at 0, the history card and the actions. "Done"
/// lists sales with nothing waiting in the last 30 days (read-only detail).
class PickupsScreen extends StatefulWidget {
  final PickupRepository repository;
  final BulkOrderRepository? bulkOrders;
  final PosInventoryRepository? posInventory;
  final User currentUser;
  final VoidCallback? onDataChanged;

  /// Owner-only swap entry point. Null hides Swap.
  final PickupSwapLauncher? swapLauncher;
  final bool embedded;
  final VoidCallback? onCityChanged;

  const PickupsScreen({
    super.key,
    required this.repository,
    this.bulkOrders,
    this.posInventory,
    required this.currentUser,
    this.onDataChanged,
    this.swapLauncher,
    this.embedded = false,
    this.onCityChanged,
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
  int _tab = 0;
  String? _selectedCity;

  bool get hasOpenCity => _selectedCity != null;

  bool closeCity() {
    if (!hasOpenCity) return false;
    setState(() => _selectedCity = null);
    widget.onCityChanged?.call();
    return true;
  }
  bool _loading = true;
  String? _error;
  String? _fakturError;
  bool _citiesLoaded = true;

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
    try {
      final orders = await widget.repository.listWaiting();
      if (!mounted) return;
      setState(() {
        _waiting = orders;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
    final bulk = _bulk;
    if (bulk == null) return;
    final cities = <String, String>{};
    final phones = <String, String>{};
    var citiesLoaded = true;
    try {
      final names = {for (final c in await bulk.listCities()) c.id: c.name};
      for (final c in await bulk.listBulkCustomers()) {
        cities[c.customer.id] = names[c.cityId] ?? '—';
        phones[c.customer.id] = c.customer.phone ?? '';
      }
    } catch (_) {
      citiesLoaded = false;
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
        if (_selectedCity != null && !fakturs.any((order) => _cityFor(order) == _selectedCity)) {
          _selectedCity = null;
        }
        _cities = cities;
        _phones = phones;
        _stores = stores;
        _citiesLoaded = citiesLoaded;
        _fakturError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _fakturs = const [];
        _fakturError = friendlyError(e);
      });
    }
  }

  DateTime _firstLater(BulkOrder o) => o.takes
      .where((t) => t.isLater)
      .map((t) => t.createdAt)
      .reduce((a, b) => a.isBefore(b) ? a : b);

  String _cityFor(BulkOrder order) {
    final name = _cities[order.customerId]?.trim();
    return name == null || name.isEmpty || name == '—' ? 'No city' : name;
  }

  Future<void> _openFaktur(BulkOrder order) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => FakturPickupDetail(
          order: order,
          repository: widget.bulkOrders!,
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
            widget.repository,
            bulkOrders: _bulk,
          ),
          emptyText: 'No ቀሪ እቃ in this period',
        ),
      ),
    );
    if (mounted) await _load();
  }

  List<WaitingPickupOrder> _filtered(List<WaitingPickupOrder> orders) {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return orders;
    return [
      for (final o in orders)
        if (o.customerName.toLowerCase().contains(q) ||
            o.customerPhone?.toLowerCase().contains(q) == true ||
            o.receiptNumber.toLowerCase().contains(q) ||
            o.lines.any((l) => l.productName.toLowerCase().contains(q)))
          o,
    ];
  }

  Future<void> _open(WaitingPickupOrder o, {required bool readOnly}) async {
    if (readOnly) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) =>
              _DonePickupDetail(order: o, repository: widget.repository),
        ),
      );
    } else {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => PickupDetailScreen(
            order: o,
            repository: widget.repository,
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
    return PopScope<void>(
      canPop: _selectedCity == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _selectedCity != null) setState(() => _selectedCity = null);
      },
      child: Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'ቀሪ እቃ',
        showBack: Navigator.of(context).canPop(),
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
      ),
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
    final orders = _filtered(_waiting);
    final query = _search.text.trim().toLowerCase();
    final fakturs = _fakturs
        .where(
          (o) =>
              (_selectedCity == null || _cityFor(o) == _selectedCity) &&
              (query.isEmpty ||
                  (o.customerName ?? '').toLowerCase().contains(query) ||
                  o.numberLabel.toLowerCase().contains(query) ||
                  _cityFor(o).toLowerCase().contains(query) ||
                  o.lines.any(
                    (l) => l.productNameSnapshot.toLowerCase().contains(query),
                  )),
        )
        .toList();
    final cityCounts = <String, int>{};
    for (final order in _fakturs) {
      final city = _cityFor(order);
      cityCounts[city] = (cityCounts[city] ?? 0) + 1;
    }
    final cityList = cityCounts.keys.toList()..sort((a, b) {
      if (a == 'No city') return 1;
      if (b == 'No city') return -1;
      return a.toLowerCase().compareTo(b.toLowerCase());
    });
    final showCityList =
        _tab == 1 && query.isEmpty && _selectedCity == null && _citiesLoaded;
    return RefreshIndicator(
      onRefresh: () => refreshNow(context, _load),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AppPillBar(
                      items: [
                        AppPillItem('Orders', count: _waiting.length),
                        if (_bulk != null)
                          AppPillItem('Faktur', count: _fakturs.length),
                      ],
                      selectedIndex: _tab,
                      onSelect: (i) => setState(() { _tab = i; _selectedCity = null; }),
                      padding: EdgeInsets.zero,
                    ),
                    const SizedBox(height: 10),
                    SearchBox(
                      controller: _search,
                      hint: 'Customer, faktur no. or item',
                      onChanged: (_) => setState(() {}),
                      onClear: () => setState(_search.clear),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (showCityList)
            for (final city in cityList)
              Center(child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Padding(padding: const EdgeInsets.only(bottom: 8),
                  child: KitCard(child: Material(color: AppDesign.card, child: ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: CircleAvatar(child: Text(city == 'No city' ? '?' : city.characters.first.toUpperCase())),
                    title: Text(city),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      StatusChip('${cityCounts[city]}'), const SizedBox(width: 8),
                      const Icon(CupertinoIcons.chevron_right, size: 16),
                    ]),
                    onTap: () {
                      setState(() => _selectedCity = city);
                      widget.onCityChanged?.call();
                    },
                  )))),
              )),
          if (_tab == 1 && _selectedCity != null)
            Center(child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Container(
                alignment: Alignment.centerLeft,
                margin: const EdgeInsets.only(bottom: 8),
                child: TextButton(
                  onPressed: () => setState(() => _selectedCity = null),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text('‹ $_selectedCity'),
                    const SizedBox(width: 8),
                    StatusChip('${cityCounts[_selectedCity] ?? 0}'),
                  ]),
                ),
              ),
            )),
          if (_tab == 0
              ? orders.isEmpty
              : (showCityList ? cityList.isEmpty : fakturs.isEmpty))
            SizedBox(
              height: 180,
              child: EmptyState(
                _tab == 0
                    ? 'No customers waiting to collect'
                    : _fakturError ?? 'No fakturs waiting to collect',
              ),
            ),
          if (_tab == 0)
            for (final o in orders)
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: HistoryCard(
                      key: ValueKey('pickup_${o.saleId}'),
                      entry: _waitingEntry(o),
                      onTap: () => _open(o, readOnly: false),
                    ),
                  ),
                ),
              ),
          if (_tab == 1 && !showCityList)
            for (final o in fakturs)
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 520),
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: KitCard(
                      child: InkWell(
                        onTap: () => _openFaktur(o),
                        child: ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            (o.customerName ?? '').trim().isEmpty
                                ? o.numberLabel
                                : o.customerName!,
                          ),
                          subtitle: Text(
                            '${o.numberLabel} · ${_cities[o.customerId] ?? '—'}\n'
                            '${plural(o.lines.where((l) => !l.isDeleted && BulkOrderMath.leftForPickup(l, o.takes) > 0).length, 'item')} left · since ${formatAddisDate(_firstLater(o))}',
                          ),
                          trailing: const Icon(CupertinoIcons.chevron_right, size: 16),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
        ],
      ),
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
          qtyText: '${l.qtyText(l.collectedMilliunits)} collected',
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

bool _pickupTake(BulkOrder order, BulkOrderTake take) =>
    take.isTake &&
    order.takes.any(
      (later) =>
          later.isLater &&
          later.lineId == take.lineId &&
          !take.createdAt.isBefore(later.createdAt),
    );

class PickupHistorySource implements HistorySource {
  final PickupRepository repository;
  final BulkOrderRepository? bulkOrders;
  final Map<String, WaitingPickupOrder> _sales = {};

  PickupHistorySource(this.repository, {this.bulkOrders});

  @override
  List<HistoryFilter> get filters => bulkOrders == null
      ? const []
      : const [
          HistoryFilter('normal', 'Normal'),
          HistoryFilter('faktur', 'Faktur'),
        ];

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    _sales.clear();
    final entries = <HistoryEntry>[];
    for (final sale in await repository.listDone(from: range.start)) {
      if (sale.saleDate.isBefore(range.start) ||
          !sale.saleDate.isBefore(range.end)) {
        continue;
      }
      _sales[sale.saleId] = sale;
      entries.add(_doneEntry(sale));
    }
    final bulk = bulkOrders;
    if (bulk == null) return entries;
    for (final order in await bulk.list()) {
      final days = <DateTime, List<BulkOrderTake>>{};
      for (final take in order.takes) {
        if (!_pickupTake(order, take) ||
            take.createdAt.isBefore(range.start) ||
            !take.createdAt.isBefore(range.end)) {
          continue;
        }
        final t = toAddisAbabaTime(take.createdAt);
        days.putIfAbsent(DateTime(t.year, t.month, t.day), () => []).add(take);
      }
      for (final day in days.entries) {
        final qty = <String, int>{};
        for (final t in day.value) {
          qty.update(
            t.lineId,
            (n) => n + t.quantityMilliunits,
            ifAbsent: () => t.quantityMilliunits,
          );
        }
        final name = (order.customerName ?? '').trim().isEmpty
            ? order.numberLabel
            : order.customerName!.trim();
        entries.add(
          HistoryEntry(
            id: 'faktur_${order.id}_${day.key.toIso8601String()}',
            partyName: name,
            partyInitial: name.characters.first.toUpperCase(),
            partySub: '',
            docNo: order.numberLabel,
            day: day.key,
            time: toAddisAbabaTime(day.value.last.createdAt),
            lines: [
              for (final l in order.lines)
                if (qty.containsKey(l.id))
                  HistoryLine(
                    label: l.productNameSnapshot,
                    qtyText: '${_q(qty[l.id]!)} ${l.unitLabel ?? ''}'.trim(),
                  ),
            ],
            chips: const [StatusChipData('Faktur', tone: StatusTone.purple)],
            filterKeys: const {'faktur'},
            searchText: [
              name,
              order.numberLabel,
              for (final l in order.lines)
                if (qty.containsKey(l.id)) l.productNameSnapshot,
            ].join(' ').toLowerCase(),
          ),
        );
      }
    }
    return entries;
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) =>
      HistorySummary([HistorySummaryItem('${visible.length} ቀሪ እቃ', '')]);

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    final sale = _sales[entry.id];
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => sale != null
            ? _DonePickupDetail(order: sale, repository: repository)
            : HistoryPreviewScaffold(
                title: entry.docNo,
                chips: entry.chips,
                details: [
                  HistoryDetail('Customer', entry.partyName),
                  HistoryDetail('Date', formatHistoryDay(entry.day)),
                ],
                tabs: [
                  HistoryTab(
                    'Items',
                    (_) => KitCard(
                      child: Column(
                        children: [
                          for (final line in entry.lines)
                            SummaryRow(line.label, line.qtyText),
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

class FakturPickupDetail extends StatefulWidget {
  final BulkOrder order;
  final BulkOrderRepository repository;
  final User currentUser;
  final String city;
  final String phone;
  final String store;
  final VoidCallback? onChanged;

  const FakturPickupDetail({
    super.key,
    required this.order,
    required this.repository,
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
  bool _busy = false;
  bool get _canGive =>
      widget.currentUser.role == 'OWNER' ||
      widget.currentUser.can('bulk_orders_take') || widget.currentUser.can('pickups');
  bool get _canRefund => widget.currentUser.role == 'OWNER' ||
      widget.currentUser.can('bulk_orders') || widget.currentUser.can('pickups');
  List<BulkOrderLine> get _lines => [
    for (final l in _order.lines)
      if (!l.isDeleted && BulkOrderMath.isLeftForPickup(l, _order.takes)) l,
  ];
  int _left(BulkOrderLine l) => BulkOrderMath.leftForPickup(l, _order.takes);
  int _given(BulkOrderLine l) => BulkOrderMath.taken(l, _order.takes);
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
    headers: const ['Item', 'Bought', 'Given', 'Left'],
    rightAligned: const {1, 2, 3},
    rows: [
      for (final l in _lines)
          [
            l.productNameSnapshot,
            _qty(l, BulkOrderMath.activeQty(l)),
            _qty(l, _given(l)),
            _qty(l, _left(l)),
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
      Navigator.of(context).pop();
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

  /// What taking [milli] of [line] off the faktur is worth, workers' part
  /// included, the way the faktur itself counts it.
  int _worth(BulkOrderLine line, int milli) {
    int value(int qty) =>
        (qty * line.unitPriceMinorUnits + 500) ~/ 1000 +
        (qty * line.workersPriceMinorUnits + 500) ~/ 1000;
    final active = BulkOrderMath.activeQty(line);
    return value(active) - value(active - milli);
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
    // Starts with what was chosen on the page, or with everything left.
    final chosen = lines.any((l) => _value(l) > 0);
    final boxes = {
      for (final l in lines)
        l.id: TextEditingController(text: _q(chosen ? _value(l) : _left(l))),
    };
    final paid = _order.totals.paid;
    final bankChoice = BankChoice();
    var method = 'CASH';
    var quantities = <String, int>{};
    var back = 0;
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          quantities = {};
          var worth = 0;
          for (final l in lines) {
            final milli =
                (MoneyUtils.stringToMilliunits(boxes[l.id]!.text.trim()) ?? 0)
                    .clamp(0, _left(l));
            if (milli == 0) continue;
            quantities[l.id] = milli;
            worth += _worth(l, milli);
          }
          back = worth < paid ? worth : paid;
          // Money is owed on this faktur still: the goods can come off that.
          final restFits = back > 0 && worth <= _order.balance;
          if (method == 'REST' && !restFits) method = 'CASH';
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
              const KitDivider(),
              SummaryRow('Value of the items', formatMoney(worth)),
              SummaryRow(
                'Money back',
                formatMoney(method == 'REST' ? 0 : back),
                bold: true,
              ),
              if (back > 0) ...[
                const SizedBox(height: 6),
                const KitLabel('How?'),
                ..._moneyBackWays(
                  method: method,
                  onSelect: (m) => setLocal(() => method = m),
                  bankChoice: bankChoice,
                  onBank: () => setLocal(() {}),
                ),
                if (restFits)
                  _RefundWay(
                    value: 'REST',
                    selected: method == 'REST',
                    label: 'Off what remains',
                    sub:
                        '${formatMoney(_order.balance)} is not paid yet. '
                        'No money goes back.',
                    onTap: () => setLocal(() => method = 'REST'),
                  ),
              ] else if (quantities.isNotEmpty)
                Text(
                  paid == 0
                      ? 'Nothing is paid yet, so no money goes back.'
                      : 'No money goes back.',
                  style: AppDesign.body(
                    color: AppDesign.textMuted,
                    fontSize: 12.5,
                  ),
                ),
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
                        (back > 0 && method == 'BANK' && bankChoice.missing)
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
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.cancelLines(
          orderId: _order.id,
          quantitiesMilliunits: quantities,
          refundMethod: back > 0 ? method : null,
          bankName: bankChoice.name,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Refunded',
      successDetail: (_) => back > 0 && method != 'REST'
          ? 'Refund ${MoneyUtils.formatBr(back)}'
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
        text: '● ${_pickupTake(_order, t) ? 'Handed over' : 'Given by warehouse'}: '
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
              columns: const [
                LinesTableColumn('Item', flex: 4),
                LinesTableColumn('Bought', width: 85, align: TextAlign.right),
                LinesTableColumn('Given', width: 85, align: TextAlign.right),
                LinesTableColumn('Left', width: 85, align: TextAlign.right),
                LinesTableColumn(
                  'Hand over now',
                  width: 180,
                  align: TextAlign.right,
                ),
              ],
              cells: (i) {
                final l = _lines[i];
                return [
                  LineItemCell(l.productNameSnapshot),
                  LineAmountCell(
                    _qty(l, BulkOrderMath.activeQty(l)),
                    bold: false,
                  ),
                  LineAmountCell(_qty(l, _given(l)), bold: false),
                  LineAmountCell(_qty(l, _left(l))),
                  if (_canGive) stepper(l) else const SizedBox.shrink(),
                ];
              },
              phoneRow: (i) {
                final l = _lines[i];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    LineItemCell(
                      '${i + 1}. ${l.productNameSnapshot}',
                      sub:
                          'Bought ${_qty(l, BulkOrderMath.activeQty(l))} · Given ${_qty(l, _given(l))} · Left ${_qty(l, _left(l))}',
                    ),
                    if (_canGive) stepper(l),
                  ],
                );
              },
            ),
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
                        onPressed: !_busy && _lines.any((l) => _value(l) > 0)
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

/// Cash or Bank for money that goes back, asking which bank.
List<Widget> _moneyBackWays({
  required String method,
  required ValueChanged<String> onSelect,
  required BankChoice bankChoice,
  required VoidCallback onBank,
}) => [
  _RefundWay(
    value: 'CASH',
    selected: method == 'CASH',
    label: 'Cash',
    sub: 'Money goes back from the drawer',
    onTap: () => onSelect('CASH'),
  ),
  _RefundWay(
    value: 'BANK',
    selected: method == 'BANK',
    label: 'Bank',
    sub: 'Money goes back by bank',
    onTap: () => onSelect('BANK'),
  ),
  if (method == 'BANK') BankPicker(choice: bankChoice, onChanged: onBank),
];

/// One way to give money back; grey when [onTap] is null.
class _RefundWay extends StatelessWidget {
  final String value;
  final bool selected;
  final String label;
  final String sub;
  final VoidCallback? onTap;

  const _RefundWay({
    required this.value,
    required this.selected,
    required this.label,
    required this.sub,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Opacity(
    opacity: onTap == null ? 0.45 : 1,
    child: InkWell(
      key: ValueKey('pickup_refund_$value'),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                selected
                    ? CupertinoIcons.checkmark_circle_fill
                    : CupertinoIcons.circle,
                size: 22,
                color: selected ? AppDesign.primary : AppDesign.textMuted,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      color: AppDesign.textStrong,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    sub,
                    style: AppDesign.body(
                      color: AppDesign.textMuted,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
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
        Navigator.of(context).pop();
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

  bool get _isOwner => widget.currentUser.role == 'OWNER';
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
    ({Map<String, int> qty, String? storeId, String method, String? bankName})?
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
    final initialQty = <String, int>{
      for (final l in lines)
        if (start(l) > 0) l.saleItemId: start(l),
    };
    final initialRefund = refund ? _previewRefund(initialQty) : 0;
    final hasLoan = refund && _order.loanMinorUnits > 0;
    var method =
        hasLoan &&
            initialRefund > 0 &&
            initialRefund <= _order.loanAvailableMinorUnits
        ? 'LOAN'
        : 'CASH';
    final bankChoice = BankChoice();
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
              refundMinor > 0 &&
              refundMinor <= _order.loanAvailableMinorUnits;
          if (method == 'LOAN' && !loanFits) method = 'CASH';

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
                const KitLabel('How?'),
                ..._moneyBackWays(
                  method: method,
                  onSelect: (m) => setLocal(() => method = m),
                  bankChoice: bankChoice,
                  onBank: () => setLocal(() {}),
                ),
                if (hasLoan)
                  _RefundWay(
                    value: 'LOAN',
                    selected: method == 'LOAN',
                    label: 'Off the loan',
                    sub: 'This sale has a loan of '
                        '${formatMoney(_order.loanMinorUnits)}. '
                        'No money goes back.',
                    onTap: loanFits
                        ? () => setLocal(() => method = 'LOAN')
                        : null,
                  ),
              ],
              if (invalid)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'Check the quantities.',
                    style: TextStyle(
                      color: AppDesign.amountAmber,
                      fontSize: 12,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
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
                        (refund && method == 'BANK' && bankChoice.missing)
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
      method: method,
      bankName: bankChoice.name,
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
      start: (l) => l.waitingMilliunits,
      refund: true,
    );
    if (picked == null || !mounted) return;
    final ok = await runAction<int>(
      context,
      action: () => widget.repository.cancelRemainder(
        saleId: _order.saleId,
        cancelMilliunits: picked.qty,
        refundMethod: picked.method,
        bankName: picked.bankName,
        userId: widget.currentUser.id,
      ),
      successTitle: 'Refunded',
      successDetail: (refund) => refund > 0
          ? 'Refund ${MoneyUtils.formatBr(refund)}'
          : 'Stock is back on the shelf',
      failTitle: 'Not refunded',
    );
    if (ok != null) widget.onChanged();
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
        if (_isOwner && widget.swapLauncher != null)
          MoreMenuItem(label: 'Swap item…', enabled: waitingAny, onTap: _swap),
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
            LinesTableColumn('Bought', width: 70, align: TextAlign.right),
            LinesTableColumn('Collected', width: 80, align: TextAlign.right),
            LinesTableColumn('At warehouse', width: 96, align: TextAlign.right),
            LinesTableColumn('Waiting here', width: 96, align: TextAlign.right),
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
                sub: l.cancelledMilliunits > 0
                    ? '${l.qtyText(l.cancelledMilliunits)} cancelled'
                    : null,
              ),
              LineAmountCell(l.qtyText(l.orderedMilliunits), bold: false),
              LineAmountCell(l.qtyText(l.collectedMilliunits), bold: false),
              LineAmountCell(
                l.qtyText(l.atWarehouseMilliunits),
                bold: false,
                color: l.atWarehouseMilliunits > 0 ? AppDesign.blue : null,
              ),
              LineAmountCell(
                l.qtyText(l.freeMilliunits),
                color: l.freeMilliunits > 0 ? AppDesign.amountAmber : null,
              ),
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
                  sub:
                      'Bought ${l.qtyText(l.orderedMilliunits)} · '
                      'Collected ${l.qtyText(l.collectedMilliunits)} · '
                      'At warehouse ${l.qtyText(l.atWarehouseMilliunits)} · '
                      'Waiting here ${l.qtyText(l.freeMilliunits)}',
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
                if (widget.currentUser.can('pickups')) ...[
                  Expanded(
                    flex: 2,
                    child: BusyButton(
                      key: const Key('pickup_refund'),
                      label: 'Refund',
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

  const _DonePickupDetail({required this.order, required this.repository});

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
                  LineItemCell(l.productName),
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
                return LineItemCell(
                  '${i + 1}. ${l.productName}',
                  sub:
                      'Bought ${l.qtyText(l.orderedMilliunits)} · '
                      'Collected ${l.qtyText(l.collectedMilliunits)} · '
                      'Cancelled ${l.qtyText(l.cancelledMilliunits)}',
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
                          ? AppDesign.amountRed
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
                          '${row.kind == 'CANCEL' ? 'Cancelled' : 'Handed over'} '
                          '${nameOf(row.saleItemId)} '
                          '${qtyOf(row.saleItemId, row.quantityMilliunits)}'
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
