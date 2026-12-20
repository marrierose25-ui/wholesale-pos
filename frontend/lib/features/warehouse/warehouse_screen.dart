import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/auth/features.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'picklist_detail_screen.dart';
import 'warehouse_alerts.dart';
import 'warehouse_history_screen.dart';

/// Warehouse (Round 4, F1): the To give list. Picklists and released bulk
/// orders with untaken lines sit side by side as history-style cards —
/// customer + phone, doc no, date, the first two "item · left qty" lines and
/// a green "n items left" chip. Tap opens the detail; Give ticks quantity off
/// (bulk lines through [BulkOrderRepository.take]). Pills "To give (n)" /
/// "Given today". Give all / Print list / Delete list live on the detail's ⋮.
class WarehouseScreen extends StatefulWidget {
  final PicklistRepository repository;
  final User currentUser;

  /// Released bulk orders whose lines still have something to give. Null on
  /// seams without bulk orders (tests, reduced backends).
  final BulkOrderRepository? bulkOrders;

  /// Credit customer directory — the phone numbers shown under the card
  /// names. Optional; cards render without a phone when absent.
  final CreditRepository? credit;

  /// Store directory, used to name the bulk order's store on the detail.
  final PosInventoryRepository? posInventory;

  /// Reports the To give count so the shell can badge the Warehouse nav.
  final ValueChanged<int>? onToGiveCountChanged;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;

  const WarehouseScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.bulkOrders,
    this.credit,
    this.posInventory,
    this.onToGiveCountChanged,
    this.onDataChanged,
  });

  @override
  State<WarehouseScreen> createState() => WarehouseScreenState();
}

class _FillList {
  final Picklist picklist;
  final List<PicklistItem> items;

  _FillList(this.picklist, this.items);

  int get left => items.where((i) => !i.isFulfilled).length;
}

/// Pure data behind one To give card so picklists and bulk orders share the
/// same list rendering.
class _GiveCard {
  final bool isBulk;
  final String id;
  final HistoryEntry entry;
  final DateTime time;
  final _FillList? picklistEntry;
  final BulkOrder? order;

  const _GiveCard({
    required this.isBulk,
    required this.id,
    required this.entry,
    required this.time,
    this.picklistEntry,
    this.order,
  });
}

class WarehouseScreenState extends State<WarehouseScreen>
    with RefreshableTab<WarehouseScreen> {
  @override
  void refreshTab() {
    refresh(silent: true);
  }

  List<_FillList> _open = const [];
  List<_FillList> _doneToday = const [];

  /// Released bulk orders (hydrated with lines + takes) that still have
  /// something to give.
  List<BulkOrder> _bulkGive = const [];
  Map<String, String> _phonesById = const {};
  Map<String, String> _phonesByName = const {};
  Map<String, String> _storeNames = const {};

  bool _loading = true;
  String? _error;
  int _tab = 0;

  Timer? _pollTimer;
  Set<String>? _knownOpenIds;
  final Set<String> _newIds = {};

  static const Duration _pollInterval = Duration(seconds: 20);

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _canCreate => widget.currentUser.can(FeatureDef.warehouse);
  bool get _canFill => widget.currentUser.can(FeatureDef.warehouseFill);
  bool get _canTake => _isOwner || _canFill || _canCreate;
  bool get _canSeeMoney => _canCreate || _canFill;

  /// Only the owner or a `bulk_orders_take` tick can give bulk lines; other
  /// users still see the card, but Give is disabled.
  bool get _canBulkTake =>
      _isOwner || widget.currentUser.can('bulk_orders_take');

  @override
  void initState() {
    super.initState();
    refresh();
    if (_canFill) {
      _pollTimer = Timer.periodic(_pollInterval, (_) => _pollQueue());
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  /// Re-runs the queue fetch. Called by the shell on tab-select and after a
  /// give returns.
  Future<void> refresh({bool silent = false}) async {
    if (!silent && _open.isEmpty && _doneToday.isEmpty && _bulkGive.isEmpty) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final lists = await widget.repository.getPicklists();
      final open = lists.where((p) => !p.isCompleted).toList();
      _knownOpenIds ??= open.map((p) => p.id).toSet();
      final now = toAddisAbabaTime(DateTime.now());
      final done = lists.where((p) {
        if (!p.isCompleted) return false;
        final t = toAddisAbabaTime(p.updatedAt);
        return t.year == now.year && t.month == now.month && t.day == now.day;
      }).toList();
      final openItems = await Future.wait(
        open.map((p) => widget.repository.getItems(p.id)),
      );
      final doneItems = await Future.wait(
        done.map((p) => widget.repository.getItems(p.id)),
      );
      final bulk = await _loadBulkGive();
      await _loadLookups();
      if (!mounted) return;
      setState(() {
        _open = [
          for (var i = 0; i < open.length; i++)
            _FillList(open[i], openItems[i]),
        ]..sort((a, b) => a.picklist.createdAt.compareTo(b.picklist.createdAt));
        _doneToday = [
          for (var i = 0; i < done.length; i++)
            _FillList(done[i], doneItems[i]),
        ]..sort((a, b) => b.picklist.updatedAt.compareTo(a.picklist.updatedAt));
        _bulkGive = bulk;
        _loading = false;
        _error = null;
      });
      widget.onToGiveCountChanged?.call(_open.length + _bulkGive.length);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  /// Released, open bulk orders with at least one untaken line. Failures stay
  /// silent — bulk cards are a convenience on top of the picklist queue.
  Future<List<BulkOrder>> _loadBulkGive() async {
    final bulkOrders = widget.bulkOrders;
    if (bulkOrders == null) return const [];
    try {
      final orders = await bulkOrders.list(status: 'OPEN');
      final released = orders.where((o) => o.isOpen && o.isReleased).toList();
      final hydrated = await Future.wait(
        released.map((o) => bulkOrders.get(o.id)),
      );
      return [
        for (final o in hydrated)
          if (o.lines.any(
            (l) => !l.isDeleted && BulkOrderMath.untaken(l, o.takes) > 0,
          ))
            o,
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Phone numbers (by customer id and by picklist-directory name) and store
  /// names for the card subtitles and bulk detail. Optional lookups; they
  /// never fail the screen.
  Future<void> _loadLookups() async {
    final phonesById = <String, String>{};
    final phonesByName = <String, String>{};
    try {
      final credit = widget.credit;
      if (credit != null) {
        for (final c in await credit.listCustomers()) {
          final phone = (c.phone ?? '').trim();
          if (phone.isEmpty) continue;
          phonesById[c.id] = phone;
        }
      }
    } catch (_) {}
    try {
      for (final c in await widget.repository.getCustomers()) {
        final phone = (c.phone ?? '').trim();
        final name = c.name.trim().toLowerCase();
        if (phone.isEmpty || name.isEmpty) continue;
        phonesByName.putIfAbsent(name, () => phone);
      }
    } catch (_) {}
    final storeNames = <String, String>{};
    try {
      final inv = widget.posInventory;
      if (inv != null) {
        for (final s in await inv.getSellableStores()) {
          storeNames[s.id] = s.name;
        }
      }
    } catch (_) {}
    _phonesById = phonesById;
    _phonesByName = phonesByName;
    _storeNames = storeNames;
  }

  /// One poll: alert the picker about lists not seen before. Failures stay
  /// silent — polling is a convenience.
  Future<void> _pollQueue() async {
    try {
      final lists = await widget.repository.getPicklists();
      if (!mounted) return;
      final open = lists.where((p) => !p.isCompleted).toList();
      final ids = open.map((p) => p.id).toSet();
      final known = _knownOpenIds;
      _knownOpenIds = ids;
      if (known == null) return;
      final fresh = open.where((p) => !known.contains(p.id)).toList();
      if (fresh.isEmpty) return;
      setState(() => _newIds.addAll(fresh.map((p) => p.id)));
      WarehouseAlerts.playNewList();
      HapticFeedback.mediumImpact();
      await refresh(silent: true);
    } catch (_) {
      // Offline: try again on the next tick.
    }
  }

  Future<void> _openList(_FillList entry) async {
    setState(() => _newIds.remove(entry.picklist.id));
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => PicklistDetailScreen(
          repository: widget.repository,
          picklist: entry.picklist,
          canEdit: _canCreate || _isOwner,
          canTake: _canTake,
        ),
      ),
    );
    if (changed == true) widget.onDataChanged?.call();
    if (mounted) await refresh(silent: true);
  }

  Future<void> _openBulk(BulkOrder order) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => _BulkGiveDetail(
          repository: widget.bulkOrders!,
          order: order,
          currentUser: widget.currentUser,
          canTake: _canBulkTake,
          storeName: _storeNames[order.storeId],
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    if (changed == true) widget.onDataChanged?.call();
    if (mounted) await refresh(silent: true);
  }

  Future<void> _openHistory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => WarehouseHistoryScreen(
          repository: widget.repository,
          showMoney: _canSeeMoney,
        ),
      ),
    );
    if (mounted) await refresh(silent: true);
  }

  // ---------------------------------------------------------------------
  // Cards
  // ---------------------------------------------------------------------

  HistoryEntry _picklistEntry(_FillList entry, {required bool done}) {
    final p = entry.picklist;
    final name = p.customerName.trim().isEmpty
        ? 'Store refill'
        : p.customerName.trim();
    final phone = _phonesByName[name.toLowerCase()];
    final time = toAddisAbabaTime(p.createdAt);
    final left = entry.left;
    return HistoryEntry(
      id: p.id,
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: phone ?? '',
      docNo: '',
      time: time,
      lines: [
        if (done)
          for (final i in entry.items)
            HistoryLine(
              label: i.productName,
              qtyText: _qtyText(i.requestedQty, i.unit),
            )
        else
          for (final i in entry.items)
            if (!i.isFulfilled)
              HistoryLine(
                label: i.productName,
                qtyText: _qtyText(i.requestedQty - i.takenQty, i.unit),
              ),
      ],
      chips: [
        if (!done && _newIds.contains(p.id))
          const StatusChipData('New', tone: StatusTone.red),
        if (done)
          const StatusChipData('Done', tone: StatusTone.green)
        else ...[
          if (entry.items.any((i) => i.takenQty > 0))
            const StatusChipData('Partly given', tone: StatusTone.blue),
          if (left > 0) StatusChipData('$left items left', tone: StatusTone.green),
        ],
      ],
      searchText: [
        name,
        for (final i in entry.items) i.productName,
      ].join(' ').toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }

  HistoryEntry _bulkEntry(BulkOrder order) {
    final name = (order.customerName ?? '').trim().isEmpty
        ? order.numberLabel
        : order.customerName!.trim();
    final time = toAddisAbabaTime(order.createdAt);
    final left = order.lines
        .where((l) => !l.isDeleted && BulkOrderMath.untaken(l, order.takes) > 0)
        .length;
    return HistoryEntry(
      id: 'bo_${order.id}',
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: _phonesById[order.customerId] ?? '',
      docNo: order.numberLabel,
      time: time,
      lines: [
        for (final l in order.lines)
          if (!l.isDeleted && BulkOrderMath.untaken(l, order.takes) > 0)
            HistoryLine(
              label: l.productNameSnapshot,
              qtyText: _milliText(
                BulkOrderMath.untaken(l, order.takes),
                l.unitLabel,
              ),
            ),
      ],
      chips: [
        const StatusChipData('Bulk order', tone: StatusTone.purple),
        if (left > 0) StatusChipData('$left items left', tone: StatusTone.green),
      ],
      searchText: [
        name,
        order.numberLabel,
        for (final l in order.lines) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }

  String _qtyText(int n, String? unit) =>
      (unit == null || unit.isEmpty) ? '$n' : '$n $unit';

  String _milliText(int milli, String? unit) {
    final text = MoneyUtils.milliunitsToString(milli);
    final u = (unit ?? '').trim();
    return u.isEmpty ? text : '$text $u';
  }

  /// The To give cards: open picklists and released bulk orders with
  /// something left, oldest first.
  List<_GiveCard> get _toGive => [
    for (final entry in _open)
      _GiveCard(
        isBulk: false,
        id: entry.picklist.id,
        entry: _picklistEntry(entry, done: false),
        time: entry.picklist.createdAt,
        picklistEntry: entry,
      ),
    for (final order in _bulkGive)
      _GiveCard(
        isBulk: true,
        id: 'bo_${order.id}',
        entry: _bulkEntry(order),
        time: order.createdAt,
        order: order,
      ),
  ]..sort((a, b) => a.time.compareTo(b.time));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Warehouse',
        showBack: Navigator.of(context).canPop(),
        chips: [
          if (!_loading)
            StatusChip(
              '${_toGive.length} ${_toGive.length == 1 ? 'list' : 'lists'}',
              tone: StatusTone.blue,
            ),
        ],
        actions: [
          MoreMenu(
            tooltip: 'Warehouse options',
            items: [
              MoreMenuItem(label: 'History', onTap: _openHistory),
              MoreMenuItem(label: 'Refresh', onTap: refresh),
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
                onPressed: refresh,
              ),
            ],
          ),
        ),
      );
    }
    final cards = _tab == 0
        ? _toGive
        : [
            for (final entry in _doneToday)
              _GiveCard(
                isBulk: false,
                id: entry.picklist.id,
                entry: _picklistEntry(entry, done: true),
                time: entry.picklist.createdAt,
                picklistEntry: entry,
              ),
          ];
    return RefreshIndicator(
      onRefresh: refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Align(
                alignment: Alignment.centerLeft,
                child: AppPillBar(
                  items: [
                    AppPillItem('To give', count: _toGive.length),
                    AppPillItem('Given today', count: _doneToday.length),
                  ],
                  selectedIndex: _tab,
                  onSelect: (i) => setState(() => _tab = i),
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (cards.isEmpty)
            SizedBox(
              height: 220,
              child: EmptyState(
                _tab == 0 ? 'Nothing to give' : 'Nothing given today yet',
              ),
            ),
          for (final card in cards)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: HistoryCard(
                    key: ValueKey('give_${card.id}'),
                    entry: card.entry,
                    onTap: () {
                      if (card.isBulk) {
                        _openBulk(card.order!);
                      } else {
                        _openList(card.picklistEntry!);
                      }
                    },
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Detail of a released bulk order on the To give list (Round 4, F1): header
/// card (customer, order no, store, date), then Item | Ordered | Given | Left
/// | [Give]. Give opens the quantity sheet starting at 0 and moves stock
/// through [BulkOrderRepository.take]. The ⋮ has Give all and Print list;
/// without the bulk-orders tick the table renders read-only.
class _BulkGiveDetail extends StatefulWidget {
  final BulkOrderRepository repository;
  final BulkOrder order;
  final User currentUser;

  /// Owner or bulk_orders_take; without it every Give control is hidden.
  final bool canTake;
  final String? storeName;
  final VoidCallback? onDataChanged;

  const _BulkGiveDetail({
    required this.repository,
    required this.order,
    required this.currentUser,
    required this.canTake,
    this.storeName,
    this.onDataChanged,
  });

  @override
  State<_BulkGiveDetail> createState() => _BulkGiveDetailState();
}

class _BulkGiveDetailState extends State<_BulkGiveDetail> {
  late BulkOrder _order = widget.order;
  bool _changed = false;

  List<BulkOrderLine> get _lines =>
      _order.lines.where((l) => !l.isDeleted).toList();

  int _given(BulkOrderLine l) => BulkOrderMath.taken(l, _order.takes);
  int _left(BulkOrderLine l) => BulkOrderMath.untaken(l, _order.takes);
  int _ordered(BulkOrderLine l) => BulkOrderMath.activeQty(l);

  bool get _anyLeft => _lines.any((l) => _left(l) > 0);

  String _qty(int milli, String? unit) {
    final text = MoneyUtils.milliunitsToString(milli);
    final u = (unit ?? '').trim();
    return u.isEmpty ? text : '$text $u';
  }

  Future<void> _reload() async {
    try {
      final fresh = await widget.repository.get(widget.order.id);
      if (!mounted) return;
      setState(() => _order = fresh);
    } catch (_) {
      // Keep showing what we have; the next pull corrects it.
    }
  }

  Future<void> _give(BulkOrderLine line) async {
    final left = _left(line);
    if (left <= 0 || !widget.canTake) return;
    final unit = line.unitLabel ?? '';
    await showTakeQuantitySheet(
      context,
      title: 'Give ${line.productNameSnapshot}',
      unitLabel: unit,
      maxMilli: left,
      startMilli: 0,
      onConfirm: (milli) async {
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.take(
              lineId: line.id,
              quantityMilliunits: milli,
              userId: widget.currentUser.id,
            );
            return true;
          },
          successTitle: 'Given',
          successDetail: (_) =>
              '${line.productNameSnapshot} '
              '${MoneyUtils.milliunitsToString(milli)} $unit'.trim(),
          failTitle: 'Not given',
        );
        return ok == true;
      },
    );
    _changed = true;
    widget.onDataChanged?.call();
    if (mounted) await _reload();
  }

  /// Gives the remaining quantity of every line (one take per line).
  Future<void> _giveAll() async {
    if (!widget.canTake || !_anyLeft) return;
    final pending = _lines.where((l) => _left(l) > 0).toList();
    final ok = await confirmAction(
      context,
      title: 'Give all remaining items?',
      message:
          '${pending.length} ${pending.length == 1 ? 'item is' : 'items are'} '
          'not given yet. The remaining quantity of every line is given.',
      confirmLabel: 'Give all',
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        for (final l in pending) {
          await widget.repository.take(
            lineId: l.id,
            quantityMilliunits: _left(l),
            userId: widget.currentUser.id,
          );
        }
        return true;
      },
      successTitle: 'Order given',
      successDetail: (_) => _order.numberLabel,
      failTitle: 'Order not given',
    );
    if (done == true) {
      _changed = true;
      widget.onDataChanged?.call();
      if (mounted) await _reload();
    }
  }

  Future<pw.Document> _printList() async {
    final name = (_order.customerName ?? '').trim().isEmpty
        ? _order.numberLabel
        : _order.customerName!.trim();
    return buildTablePrint(
      title: 'Bulk order ${_order.numberLabel}',
      subtitle: name,
      header: await loadPrintHeader(),
      headers: const ['Item', 'Ordered', 'Given', 'Left'],
      rightAligned: const {1, 2, 3},
      rows: [
        for (final l in _lines)
          [
            l.productNameSnapshot,
            _qty(_ordered(l), l.unitLabel),
            _qty(_given(l), l.unitLabel),
            _qty(_left(l), l.unitLabel),
          ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final name = (_order.customerName ?? '').trim().isEmpty
        ? _order.numberLabel
        : _order.customerName!.trim();
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: name,
        chips: [const StatusChip('Bulk order', tone: StatusTone.purple)],
        onBack: () => Navigator.of(context).pop(_changed ? true : null),
        actions: [
          MoreMenu(
            tooltip: 'Order options',
            items: [
              if (widget.canTake && _anyLeft)
                MoreMenuItem(label: 'Give all', onTap: _giveAll),
              MoreMenuItem(
                label: 'Print list',
                onTap: () => printDocument(
                  context,
                  _printList,
                  printFileName('BulkOrder', _order.numberLabel),
                ),
              ),
            ],
          ),
        ],
      ),
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: _reload,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
            children: [
              KitCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SummaryRow('Customer', name),
                    SummaryRow('Order', _order.numberLabel),
                    SummaryRow('Store', widget.storeName ?? '—'),
                    SummaryRow('Date', formatAddisDateTime(_order.createdAt)),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _table(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _giveCell(BulkOrderLine line, {Key? key}) {
    if (!widget.canTake || _left(line) <= 0) {
      return const SizedBox(width: 70);
    }
    return GiveButton(
      key: key ?? ValueKey('give_${line.id}'),
      onTap: () => _give(line),
    );
  }

  Widget _table() {
    return LinesTable(
      rowCount: _lines.length,
      emptyText: 'No items on this order',
      columns: [
        const LinesTableColumn('Item', flex: 5),
        const LinesTableColumn('Ordered', width: 100, align: TextAlign.right),
        const LinesTableColumn('Given', width: 90, align: TextAlign.right),
        const LinesTableColumn('Left', width: 90, align: TextAlign.right),
        const LinesTableColumn('', width: 70),
      ],
      cells: (i) {
        final l = _lines[i];
        final left = _left(l);
        return [
          LineItemCell(
            l.productNameSnapshot,
            sub: left <= 0 ? 'Done ✓' : '$left left',
            subColor: left <= 0 ? AppDesign.amountGreen : null,
          ),
          LineAmountCell(_qty(_ordered(l), l.unitLabel), bold: false),
          LineAmountCell(
            _qty(_given(l), l.unitLabel),
            color: left <= 0 ? AppDesign.amountGreen : null,
          ),
          LineAmountCell(
            _qty(left, l.unitLabel),
            color: left <= 0 ? AppDesign.amountGreen : null,
          ),
          _giveCell(l),
        ];
      },
      phoneRow: (i) {
        final l = _lines[i];
        final left = _left(l);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: LineItemCell(
                '${i + 1}. ${l.productNameSnapshot}',
                sub:
                    '${_qty(_given(l), l.unitLabel)} of '
                    '${_qty(_ordered(l), l.unitLabel)} given'
                    '${left > 0 ? ' · ${_qty(left, l.unitLabel)} left' : ''}',
                subColor: left <= 0 ? AppDesign.amountGreen : null,
              ),
            ),
            _giveCell(l),
          ],
        );
      },
    );
  }
}
