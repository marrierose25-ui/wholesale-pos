import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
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
import '../../core/utils/plural.dart';
import 'picklist_detail_screen.dart';
import 'salesman_give_screen.dart';
import 'warehouse_alerts.dart';
import 'warehouse_history_screen.dart';
import '../pickups/pickups_screen.dart' as pickups_ui;
import '../sales/history/sale_edit_flows.dart';
import '../sales/history/sale_edit_items_screen.dart';
import '../sales/history/sale_history_source.dart';

String _stepLabel(BulkOrder o) {
  if (o.step == BulkOrderStep.finished) return 'Finished';
  if (o.lines.any(
    (l) =>
        !l.isDeleted &&
        BulkOrderMath.activeQty(l) > 0 &&
        BulkOrderMath.taken(l, o.takes) > 0,
  )) {
    return 'Loading';
  }
  return 'Released';
}

/// Warehouse: the To give list. Picklists and released bulk
/// orders with untaken lines sit side by side as history-style cards —
/// customer + phone, doc no, date, the first two "item · left qty" lines and
/// a green "n items left" chip. Tap opens the detail; Give ticks quantity off
/// (bulk lines through [BulkOrderRepository.take]). Lists "To give (n)" /
/// "Given today". Give all / Print list / Delete list live on the detail's ⋮.
class WarehouseScreen extends StatefulWidget {
  final bool embedded;
  final PicklistRepository repository;
  final User currentUser;

  /// Released bulk orders whose lines still have something to give. Null on
  /// seams without bulk orders (tests, reduced backends).
  final BulkOrderRepository? bulkOrders;

  /// Released Salesman sales, given all at once. Null hides the choice.
  final SalesmanRepository? salesman;

  /// Credit customer directory — the phone numbers shown under the card
  /// names. Optional; cards render without a phone when absent.
  final CreditRepository? credit;

  /// Store directory, used to name the bulk order's store on the detail.
  final PosInventoryRepository? posInventory;
  final PickupRepository? pickupRepository;

  /// Deleting the list of a sale goes through that sale (void / return).
  final SaleRepository? sales;
  final pickups_ui.PickupSwapLauncher? swapLauncher;

  /// Reports the To give count so the shell can badge the Warehouse nav.
  final ValueChanged<int>? onToGiveCountChanged;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;
  final VoidCallback? onCityChanged;

  const WarehouseScreen({
    super.key,
    this.embedded = false,
    required this.repository,
    required this.currentUser,
    this.bulkOrders,
    this.salesman,
    this.credit,
    this.posInventory,
    this.pickupRepository,
    this.sales,
    this.swapLauncher,
    this.onToGiveCountChanged,
    this.onDataChanged,
    this.onCityChanged,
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
  final SalesmanSale? salesmanSale;

  /// The choice it sits under: Orders, Faktur, Salesman.
  int get tab => isBulk ? 1 : salesmanSale != null ? 2 : 0;

  const _GiveCard({
    required this.isBulk,
    required this.id,
    required this.entry,
    required this.time,
    this.picklistEntry,
    this.order,
    this.salesmanSale,
  });
}

class WarehouseScreenState extends State<WarehouseScreen>
    with RefreshableTab<WarehouseScreen> {
  @override
  void refreshTab() {
    refresh(silent: true);
  }

  List<_FillList> _open = const [];
  String _search = "";
  Map<String, String> _cityNames = const {};
  bool _citiesLoaded = true;
  final GlobalKey<pickups_ui.PickupsScreenState> _pickupsKey =
      GlobalKey<pickups_ui.PickupsScreenState>();

  /// Released bulk orders (hydrated with lines + takes) that still have
  /// something to give.
  List<BulkOrder> _bulkGive = const [];
  List<SalesmanSale> _salesmanGive = const [];
  Map<String, String> _phonesById = const {};
  Map<String, String> _phonesByName = const {};
  Map<String, String> _storeNames = const {};

  bool _loading = true;
  String? _error;
  int _tab = 0;
  int? _pickupCount;
  String? _selectedCity;

  Timer? _pollTimer;
  Set<String>? _knownOpenIds;
  final Set<String> _newIds = {};

  /// On a device this reads the local database. In the browser every tick is a
  /// server call, and those are counted.
  static const Duration _pollInterval = Duration(seconds: kIsWeb ? 60 : 20);

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _canCreate => widget.currentUser.can(FeatureDef.warehouse);
  bool get _canFill => widget.currentUser.can(FeatureDef.warehouseFill);
  bool get _canTake => _isOwner || _canFill;
  bool get _canSeeMoney => _canCreate || _canFill;
  bool get _hasPickups => widget.pickupRepository != null && widget.currentUser.can('pickups');
  /// ቀሪ እቃ is the last choice, after Orders, Faktur and Salesman.
  int get _pickupsTab => widget.salesman != null ? 3 : 2;
  bool get _showPickups =>
      _hasPickups && (!_hasOrders || _tab == _pickupsTab);
  bool get _hasOrders => _canCreate || _canFill || _canBulkTake;

  /// Only the owner or a `bulk_orders_take` tick can give bulk lines; other
  /// users still see the card, but Give is disabled.
  bool get _canBulkTake =>
      _isOwner || widget.currentUser.can('bulk_orders_take');

  String _cityFor(BulkOrder order) {
    final name = _cityNames[order.customerId]?.trim();
    return name == null || name.isEmpty || name == '—' ? 'No city' : name;
  }

  @override
  void initState() {
    super.initState();
    refresh();
    if (_canFill) {
      _pollTimer = Timer.periodic(_pollInterval, (_) => _pollQueue());
    }
  }

  void openPickups() {
    if (!_hasPickups) return;
    setState(() {
      _tab = _pickupsTab;
      _selectedCity = null;
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  /// Re-runs the queue fetch. Called by the shell on tab-select and after a
  /// give returns.
  Future<void> refresh({bool silent = false}) async {
    unawaited(_countPickups());
    if (!_hasOrders) {
      // A user with only 'pickups' sees ቀሪ እቃ and must not load picklists.
      if (mounted) {
        setState(() {
          _loading = false;
          _error = null;
          _open = const [];
          _bulkGive = const [];
          _salesmanGive = const [];
        });
      }
      widget.onToGiveCountChanged?.call(0);
      await _pickupsKey.currentState?.reload();
      return;
    }
    if (!silent && _open.isEmpty && _bulkGive.isEmpty) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final lists = await widget.repository.getPicklists();
      final open = lists.where((p) => !p.isCompleted).toList();
      _knownOpenIds ??= open.map((p) => p.id).toSet();
      final openItems = await Future.wait(
        open.map((p) => widget.repository.getItems(p.id)),
      );
      final bulk = await _loadBulkGive();
      final salesmanGive = await _loadSalesmanGive();
      await _loadLookups();
      if (!mounted) return;
      setState(() {
        _open = [
          for (var i = 0; i < open.length; i++)
            _FillList(open[i], openItems[i]),
        ]..sort((a, b) => a.picklist.createdAt.compareTo(b.picklist.createdAt));
        _bulkGive = bulk;
        _salesmanGive = salesmanGive;
        if (_selectedCity != null && !bulk.any((order) => _cityFor(order) == _selectedCity)) {
          _selectedCity = null;
        }
        _loading = false;
        _error = null;
      });
      widget.onToGiveCountChanged?.call(
        _open.length + _bulkGive.length + _salesmanGive.length,
      );
      await _pickupsKey.currentState?.reload();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  /// The ቀሪ እቃ number before its tab is opened: what [pickups_ui.PickupsScreen]
  /// counts once it is. An open tab reports its own.
  Future<void> _countPickups() async {
    if (!_hasPickups || _showPickups) return;
    try {
      final sales = await widget.pickupRepository!.listWaiting();
      final fakturs = await widget.bulkOrders?.list() ?? const <BulkOrder>[];
      if (!mounted) return;
      setState(() {
        _pickupCount = sales.length +
            fakturs.where((o) => !o.isCancelled && o.hasPickupLeft).length;
      });
    } catch (_) {
      // No number rather than a wrong one.
      if (mounted) setState(() => _pickupCount = null);
    }
  }

  /// Silent for the same reason as [_loadBulkGive]: the orders still have to
  /// show when this part cannot load.
  Future<List<SalesmanSale>> _loadSalesmanGive() async {
    try {
      return await widget.salesman?.toGive(userId: widget.currentUser.id) ??
          const [];
    } catch (_) {
      return const [];
    }
  }

  /// Released, open bulk orders with at least one untaken line. Failures stay
  /// silent — bulk cards are a convenience on top of the picklist queue.
  Future<List<BulkOrder>> _loadBulkGive() async {
    final bulkOrders = widget.bulkOrders;
    if (bulkOrders == null) return const [];
    try {
      final orders = await bulkOrders.list(status: 'OPEN');
      return [
        for (final o in orders)
          if (o.isReleased && o.lines.any(
            (l) =>
                !l.isDeleted &&
                !BulkOrderMath.isLeftForPickup(l, o.takes) &&
                BulkOrderMath.untaken(l, o.takes) > 0,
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
    final cityNames = <String, String>{};
    var citiesLoaded = true;
    try {
      final bulk = widget.bulkOrders;
      if (bulk != null) {
        final cities = {for (final c in await bulk.listCities()) c.id: c.name};
        for (final c in await bulk.listBulkCustomers()) {
          cityNames[c.customer.id] = cities[c.cityId] ?? '—';
        }
      }
    } catch (_) {
      citiesLoaded = false;
    }
    _cityNames = cityNames;
    _citiesLoaded = citiesLoaded;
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

  /// The live sale a list belongs to; null when it is not theirs to see.
  Future<Sale?> _saleOf(Picklist list) async {
    try {
      // A list has the sale's own time; goods sent from ቀሪ እቃ come later, so
      // look further back when the sale is not there.
      for (final days in const [1, 60, 3650]) {
        final found = await widget.sales?.getSales(
          userId: widget.currentUser.id,
          period: DateRange(
            start: list.createdAt.subtract(Duration(days: days)),
            end: list.createdAt.add(const Duration(days: 1)),
          ),
        );
        final sale = found?.where((s) => s.id == list.saleId).firstOrNull;
        if (sale != null) return sale.status == 'VOIDED' ? null : sale;
      }
    } catch (_) {
      // Not theirs to see.
    }
    return null;
  }

  SaleScreensDeps get _saleDeps => SaleScreensDeps(
    sales: widget.sales!,
    currentUser: widget.currentUser,
    pickups: widget.pickupRepository,
    credit: widget.credit,
    bulkOrders: widget.bulkOrders,
    inventory: widget.posInventory,
    onChanged: widget.onDataChanged,
  );

  Future<bool?> _takeOffSale(
    BuildContext context,
    Picklist list, {
    required bool wholeList,
  }) async {
    final sale = await _saleOf(list);
    // Not theirs to see: the repository then explains what to do.
    if (sale == null || sale.collectLater || !context.mounted) return null;
    return wholeList
        ? showVoidSaleDialog(context, deps: _saleDeps, sale: sale)
        : showReturnItemsDialog(context, deps: _saleDeps, sale: sale);
  }

  Future<bool> _editSale(BuildContext context, Picklist list) async {
    final sale = await _saleOf(list);
    if (!context.mounted) return false;
    final problem = switch (sale) {
      null => 'You can not open this sale. Ask the owner.',
      Sale(customerId: 'giveaway') => 'Goods given away can not be edited.',
      Sale(hasPendingVoidRequest: true) => 'This sale waits for a void.',
      _ => null,
    };
    if (problem != null) {
      await showResult(context, ok: false, title: 'Not opened', detail: problem);
      return false;
    }
    return await Navigator.of(context).push<bool>(
          MaterialPageRoute<bool>(
            builder: (_) => SaleEditItemsScreen(sale: sale!, deps: _saleDeps),
          ),
        ) ??
        false;
  }

  Future<void> _openList(_FillList entry) async {
    setState(() => _newIds.remove(entry.picklist.id));
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => PicklistDetailScreen(
          repository: widget.repository,
          picklist: entry.picklist,
          userId: widget.currentUser.id,
          canEdit: _canCreate || _isOwner,
          canDeleteList: widget.currentUser.mayDo('list_delete'),
          canTake: _canTake,
          canUndoGive: widget.currentUser.mayDo('give_undo'),
          onTakeOffSale: (context, {required wholeList}) =>
              _takeOffSale(context, entry.picklist, wholeList: wholeList),
          onEditSale:
              entry.picklist.saleId != null &&
                  widget.sales != null &&
                  widget.posInventory != null &&
                  widget.currentUser.can('pos') &&
                  widget.currentUser.can('history')
              ? (context) => _editSale(context, entry.picklist)
              : null,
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
          cityName: _cityNames[order.customerId],
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    if (changed == true) widget.onDataChanged?.call();
    if (mounted) await refresh(silent: true);
  }

  Future<void> _openSalesman(SalesmanSale sale) async {
    final given = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SalesmanGiveScreen(
          repository: widget.salesman!,
          sale: sale,
          userId: widget.currentUser.id,
          canGive: _canBulkTake,
        ),
      ),
    );
    if (given == true) widget.onDataChanged?.call();
    if (mounted) await refresh(silent: true);
  }

  Future<void> _openHistory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => WarehouseHistoryScreen(
          repository: widget.repository,
          bulkOrders:
              widget.currentUser.can('bulk_orders') ||
                  widget.currentUser.can('bulk_orders_take')
              ? widget.bulkOrders
              : null,
          showMoney: _canSeeMoney,
          currentUser: widget.currentUser,
        ),
      ),
    );
    if (mounted) await refresh(silent: true);
  }

  Future<void> _openPickupHistory() async {
    final pickups = widget.pickupRepository;
    if (pickups == null) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => HistoryScreen(
          title: 'ቀሪ እቃ history',
          source: pickups_ui.PickupHistorySource(
            pickups,
            // Whoever sees the ቀሪ እቃ list sees its fakturs in history too.
            bulkOrders: widget.bulkOrders,
          ),
          emptyText: 'No ቀሪ እቃ in this period',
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
              qtyText: _qtyText(i.formatQty(i.requestedQty), i.unit),
            )
        else
          for (final i in entry.items)
            if (!i.isFulfilled)
              HistoryLine(
                label: i.productName,
                qtyText: _qtyText(i.formatQty(i.requestedQty - i.takenQty), i.unit),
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
          if (left > 0)
            StatusChipData(
              '${plural(left, 'item')} left',
              tone: StatusTone.green,
            ),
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
        .where(
          (l) =>
              !l.isDeleted &&
              !BulkOrderMath.isLeftForPickup(l, order.takes) &&
              BulkOrderMath.untaken(l, order.takes) > 0,
        )
        .length;
    return HistoryEntry(
      id: 'bo_${order.id}',
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub:
          '${_cityNames[order.customerId] ?? '—'} · ${_storeNames[order.storeId] ?? '—'}',
      docNo: order.numberLabel,
      time: time,
      lines: [
        for (final l in order.lines)
          if (!l.isDeleted && BulkOrderMath.activeQty(l) > 0)
            HistoryLine(
              label:
                  '${l.productNameSnapshot} ${_milliText(BulkOrderMath.activeQty(l), l.unitLabel)}',
              qtyText:
                  '${_milliText(BulkOrderMath.taken(l, order.takes), l.unitLabel)} given',
            ),
      ],
      chips: [
        StatusChipData(_stepLabel(order), tone: StatusTone.blue),
        if (left > 0)
          StatusChipData(
            '${plural(left, 'item')} left',
            tone: StatusTone.green,
          ),
      ],
      searchText: [
        name,
        _phonesById[order.customerId] ?? '',
        order.numberLabel,
        _cityFor(order),
        for (final l in order.lines) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }

  HistoryEntry _salesmanEntry(SalesmanSale sale) {
    final time = toAddisAbabaTime(sale.createdAt);
    return HistoryEntry(
      id: 'sm_${sale.id}',
      partyName: sale.customerName,
      partyInitial: sale.customerName.characters.first.toUpperCase(),
      partySub: 'Salesman',
      docNo: sale.numberLabel,
      time: time,
      lines: [
        HistoryLine(
          label: sale.itemName,
          qtyText: formatQty(sale.quantityMilliunits, sale.unit),
        ),
      ],
      chips: const [
        StatusChipData('Salesman', tone: StatusTone.green),
        StatusChipData('Released', tone: StatusTone.blue),
      ],
      searchText: '${sale.customerName} ${sale.numberLabel} ${sale.itemName}'
          .toLowerCase(),
      day: DateTime(time.year, time.month, time.day),
    );
  }

  String _qtyText(String n, String? unit) =>
      (unit == null || unit.isEmpty) ? n : '$n $unit';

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
    for (final sale in _salesmanGive)
      _GiveCard(
        isBulk: false,
        id: 'sm_${sale.id}',
        entry: _salesmanEntry(sale),
        time: sale.createdAt,
        salesmanSale: sale,
      ),
  ]..sort((a, b) => a.time.compareTo(b.time));

  bool get hasOpenCity => _selectedCity != null;

  bool closeCity() {
    if (_selectedCity == null) return false;
    setState(() => _selectedCity = null);
    widget.onCityChanged?.call();
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<void>(
      canPop: widget.embedded || !hasOpenCity,
      onPopInvokedWithResult: (didPop, _) {
        if (!widget.embedded && !didPop) closeCity();
      },
      child: Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Warehouse',
        showBack: openedOverAPage(context),
        chips: [
          if (!_loading && !_showPickups)
            StatusChip(plural(_toGive.length, 'list'), tone: StatusTone.blue),
        ],
        actions: [
          RefreshButton(onRefresh: refresh),
          MoreMenu(
            tooltip: 'Warehouse options',
            items: [
              MoreMenuItem(label: 'Warehouse history', onTap: _openHistory),
              if (_hasPickups)
                MoreMenuItem(
                  label: 'ቀሪ እቃ history',
                  onTap: _openPickupHistory,
                ),
            ],
          ),
        ],
      ),
      body: AppBackground(child: _body()),
      ),
    );
  }

  /// The switch stays in one place above every list.
  Widget _body() {
    if (!_hasOrders) return _list();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 14, 12, 0),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Align(
              alignment: Alignment.centerLeft,
              heightFactor: 1,
              child: AppSegmented(
                tabs: [
                  'Orders',
                  'Faktur',
                  if (widget.salesman != null) 'Salesman',
                  if (_hasPickups) 'ቀሪ እቃ',
                ],
                counts: [
                  _open.length,
                  _bulkGive.length,
                  if (widget.salesman != null) _salesmanGive.length,
                  if (_hasPickups) _pickupCount,
                ],
                selectedIndex: _tab,
                onSelect: (i) {
                  setState(() {
                    _tab = i;
                    _selectedCity = null;
                  });
                  widget.onCityChanged?.call();
                },
              ),
            ),
          ),
        ),
        Expanded(child: _list()),
      ],
    );
  }

  Widget _list() {
    if (_showPickups) {
      return pickups_ui.PickupsScreen(
          key: _pickupsKey,
          repository: widget.pickupRepository!,
          bulkOrders: widget.bulkOrders,
          posInventory: widget.posInventory,
          currentUser: widget.currentUser,
          onDataChanged: widget.onDataChanged,
          swapLauncher: widget.swapLauncher,
          embedded: true,
          onCountChanged: (n) => setState(() => _pickupCount = n),
        );
    }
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
    final cityCounts = <String, int>{};
    for (final order in _bulkGive) {
      final city = _cityFor(order);
      cityCounts[city] = (cityCounts[city] ?? 0) + 1;
    }
    final cityList = cityCounts.keys.toList()..sort((a, b) {
      if (a == 'No city') return 1;
      if (b == 'No city') return -1;
      return a.toLowerCase().compareTo(b.toLowerCase());
    });
    final showCityList =
        _tab == 1 && _search.isEmpty && _selectedCity == null && _citiesLoaded;
    final cards = _toGive
        .where(
          (c) =>
              c.tab == _tab && c.entry.searchText.contains(_search) &&
              (_tab != 1 || _selectedCity == null || _cityFor(c.order!) == _selectedCity),
        )
        .toList();
    return RefreshIndicator(
      onRefresh: () => refreshNow(context, refresh),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SearchBox(
                hint: 'Search customer, faktur no. or item',
                onChanged: (v) =>
                    setState(() => _search = v.trim().toLowerCase()),
              ),
            ),
          ),
          const SizedBox(height: 14),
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
                      StatusChip('${cityCounts[city]}'),
                      const SizedBox(width: 8),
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
                  onPressed: () {
                    setState(() => _selectedCity = null);
                    widget.onCityChanged?.call();
                  },
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text('‹ $_selectedCity'),
                    const SizedBox(width: 8),
                    StatusChip('${cityCounts[_selectedCity] ?? 0}'),
                  ]),
                ),
              ),
            )),
          if ((!showCityList && cards.isEmpty) ||
              (showCityList && cityList.isEmpty))
            SizedBox(
              height: 220,
              child: EmptyState(
                const [
                  'No orders to give',
                  'No fakturs to give',
                  'No Salesman sales to give',
                ][_tab],
              ),
            ),
          if (!showCityList)
          for (final card in cards)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: _WarehouseGiveCard(
                    key: ValueKey('give_${card.id}'),
                    card: card,
                    onTap: () {
                      if (card.isBulk) {
                        _openBulk(card.order!);
                      } else if (card.salesmanSale != null) {
                        _openSalesman(card.salesmanSale!);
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

class _WarehouseGiveCard extends StatelessWidget {
  final _GiveCard card;
  final VoidCallback onTap;

  const _WarehouseGiveCard({
    super.key,
    required this.card,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    if (!card.isBulk) {
      return HistoryCard(entry: card.entry, onTap: onTap);
    }
    final entry = card.entry;
    return KitCard(
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                CircleAvatar(child: Text(entry.partyInitial)),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.partyName,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        entry.partySub,
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
                Text(entry.docNo, style: TextStyle(color: AppDesign.link)),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              formatAddisDateTime(card.time),
              style: TextStyle(color: AppDesign.textMuted, fontSize: 12),
            ),
            const SizedBox(height: 8),
            for (final line in entry.lines)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: [
                    Expanded(child: Text(line.label)),
                    const SizedBox(width: 8),
                    Text(
                      line.qtyText,
                      style: TextStyle(color: AppDesign.textSecondary),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final chip in entry.chips) StatusChip.fromData(chip),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Detail of a released bulk order on the To give list: header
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
  final String? cityName;
  final VoidCallback? onDataChanged;

  const _BulkGiveDetail({
    required this.repository,
    required this.order,
    required this.currentUser,
    required this.canTake,
    this.storeName,
    this.cityName,
    this.onDataChanged,
  });

  @override
  State<_BulkGiveDetail> createState() => _BulkGiveDetailState();
}

class _BulkGiveDetailState extends State<_BulkGiveDetail> {
  late BulkOrder _order = widget.order;
  bool _changed = false;

  List<BulkOrderLine> get _lines => _order.lines
      .where((l) => !l.isDeleted && BulkOrderMath.activeQty(l) > 0)
      .toList();

  int _given(BulkOrderLine l) => BulkOrderMath.taken(l, _order.takes);

  Future<void> _undoGiveLine(BulkOrderLine l) async {
    final given = _given(l);
    if (given <= 0 || _order.archivedAt != null) return;
    await showTakeQuantitySheet(
      context,
      title: l.productNameSnapshot,
      unitLabel: l.unitLabel ?? '',
      maxMilli: given,
      confirmLabel: 'Undo give',
      onConfirm: (milli) async {
        final qty = _qty(milli, l.unitLabel);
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
          _changed = true;
          widget.onDataChanged?.call();
          await _reload();
        }
        return done == true;
      },
    );
  }

  Future<void> _undoAllGives() async {
    final given = _lines.where((l) => _given(l) > 0).toList();
    if (given.isEmpty || _order.archivedAt != null) return;
    final yes = await confirmAction(
      context,
      title: 'Undo all gives of this list?',
      message: 'The list opens again.',
      confirmLabel: 'Undo give',
      danger: true,
    );
    if (!yes || !mounted) return;
    await runAction<bool>(
      context,
      action: () async {
        for (final l in given) {
          await widget.repository.untake(
            lineId: l.id,
            quantityMilliunits: _given(l),
            userId: widget.currentUser.id,
          );
        }
        return true;
      },
      successTitle: 'Give undone',
      failTitle: 'Could not undo give',
    );
    _changed = true;
    widget.onDataChanged?.call();
    if (mounted) await _reload();
  }

  Widget? _lineMenu(BulkOrderLine l) {
    final items = <MoreMenuItem>[
      if (widget.canTake && _left(l) > 0 && !_later(l))
        MoreMenuItem(label: 'Send this to ቀሪ እቃ', onTap: () => _leave(l)),
      if (widget.currentUser.mayDo('give_undo') &&
          _given(l) > 0 &&
          _order.archivedAt == null)
        MoreMenuItem(label: 'Undo give', onTap: () => _undoGiveLine(l)),
    ];
    return items.isEmpty ? null : MoreMenu(items: items);
  }

  int _left(BulkOrderLine l) => BulkOrderMath.untaken(l, _order.takes);
  int _ordered(BulkOrderLine l) => BulkOrderMath.activeQty(l);

  bool _later(BulkOrderLine l) =>
      BulkOrderMath.isLeftForPickup(l, _order.takes);
  bool get _anyLeft => _lines.any((l) => _left(l) > 0 && !_later(l));
  int get _givenLines => _lines.where((l) => _given(l) >= _ordered(l)).length;

  Future<void> _leave([BulkOrderLine? line]) async {
    final pending = _lines
        .where(
          (l) =>
              _left(l) > 0 && !_later(l) && (line == null || l.id == line.id),
        )
        .toList();
    if (!widget.canTake || pending.isEmpty) return;
    final quantities = pending
        .map((l) => '${l.productNameSnapshot} ${_qty(_left(l), l.unitLabel)}')
        .join(', ');
    final ok = await confirmAction(
      context,
      title: 'Send to ቀሪ እቃ',
      message: 'Send $quantities to ቀሪ እቃ?',
      confirmLabel: 'Send to ቀሪ እቃ',
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.leaveForPickup(
          orderId: _order.id,
          lineIds: line == null ? null : [line.id],
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Sent to ቀሪ እቃ',
      successDetail: (_) => _order.numberLabel,
      failTitle: 'Could not send to ቀሪ እቃ',
    );
    if (done == true) {
      _changed = true;
      widget.onDataChanged?.call();
      if (mounted) await _reload();
    }
  }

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
                      '${MoneyUtils.milliunitsToString(milli)} $unit'
                  .trim(),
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
    final pending = _lines.where((l) => _left(l) > 0 && !_later(l)).toList();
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
      successTitle: 'Faktur given',
      successDetail: (_) => _order.numberLabel,
      failTitle: 'Faktur not given',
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
      title: 'Faktur ${_order.numberLabel}',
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
        title: (_order.customerName ?? '').trim().isEmpty
            ? _order.numberLabel
            : '${_order.numberLabel} · $name',
        chips: [StatusChip(_stepLabel(_order), tone: StatusTone.blue)],
        onBack: () => Navigator.of(context).pop(_changed ? true : null),
        actions: [
          RefreshButton(onRefresh: _reload),
          MoreMenu(
            tooltip: 'Faktur options',
            items: [
              if (widget.canTake && _anyLeft)
                MoreMenuItem(label: 'Give all', onTap: _giveAll),
              if (widget.currentUser.mayDo('give_undo') &&
                  _order.archivedAt == null &&
                  _lines.any((l) => _given(l) > 0))
                MoreMenuItem(label: 'Undo all gives', onTap: _undoAllGives),
              MoreMenuItem(
                label: 'Print list',
                onTap: () => printDocument(
                  context,
                  _printList,
                  printFileName('Faktur', _order.numberLabel),
                ),
              ),
            ],
          ),
        ],
      ),
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: () => refreshNow(context, _reload),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(14, 16, 14, 28),
            children: [
              KitCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SummaryRow('Customer', name),
                    SummaryRow('City', widget.cityName ?? '—'),
                    SummaryRow('Store', widget.storeName ?? '—'),
                    SummaryRow(
                      'Items given',
                      '$_givenLines of ${_lines.length}',
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              _table(),
              if (widget.canTake && _anyLeft) ...[
                const SizedBox(height: 14),
                BusyButton(
                  label: 'Send to ቀሪ እቃ',
                  onPressed: () => _leave(),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _giveCell(BulkOrderLine line, {Key? key}) {
    if (!widget.canTake || _left(line) <= 0 || _later(line)) {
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
      emptyText: 'No items on this faktur',
      columns: [
        const LinesTableColumn('Item', flex: 5),
        const LinesTableColumn('Ordered', width: 100, align: TextAlign.right),
        const LinesTableColumn('Given', width: 90, align: TextAlign.right),
        const LinesTableColumn('Left', width: 90, align: TextAlign.right),
        const LinesTableColumn('', width: 70),
        const LinesTableColumn('', width: 44),
      ],
      cells: (i) {
        final l = _lines[i];
        final left = _left(l);
        return [
          LineItemCell(
            l.productNameSnapshot,
            sub: left <= 0
                ? 'Done ✓'
                : _later(l)
                ? 'Sent to ቀሪ እቃ'
                : '${_qty(left, l.unitLabel)} left',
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
          _lineMenu(l) ?? const SizedBox.shrink(),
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
                    '${left <= 0
                        ? ' · Done ✓'
                        : _later(l)
                        ? ' · Sent to ቀሪ እቃ'
                        : ' · ${_qty(left, l.unitLabel)} left'}',
                subColor: left <= 0 ? AppDesign.amountGreen : null,
              ),
            ),
            _giveCell(l),
            ?_lineMenu(l),
          ],
        );
      },
    );
  }
}
