import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/credit/customer_balances.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/pickers/customer_type_ahead.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'bulk_order_editor_screen.dart';

/// Bulk orders (Round 4 I3): the owner's bulk-order customer list first.
/// Tap a customer to see their orders, prices and actions.
class BulkOrdersScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final SaleRepository? saleRepository;
  final ProductRepository? productRepository;
  final VoidCallback? onDataChanged;

  /// Opened as a pushed screen (back button) instead of a nav tab.
  final bool showBack;

  const BulkOrdersScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.creditRepository,
    this.posInventory,
    this.saleRepository,
    this.productRepository,
    this.onDataChanged,
    this.showBack = false,
  });

  @override
  State<BulkOrdersScreen> createState() => _BulkOrdersScreenState();
}

class _BulkOrdersScreenState extends State<BulkOrdersScreen>
    with RefreshableTab<BulkOrdersScreen> {
  @override
  void refreshTab() {
    _load();
  }

  final TextEditingController _search = TextEditingController();
  List<BulkCustomer> _customers = const [];
  bool _loading = true;
  String? _error;

  bool get _isOwner => widget.currentUser.role == 'OWNER';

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
    try {
      final list = await widget.repository.listBulkCustomers();
      if (!mounted) return;
      setState(() {
        _customers = list;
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
  }

  List<BulkCustomer> get _visible {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return _customers;
    return [
      for (final b in _customers)
        if (b.customer.name.toLowerCase().contains(q) ||
            (b.customer.phone ?? '').toLowerCase().contains(q) ||
            b.customer.matchesNumberQuery(q))
          b,
    ];
  }

  Future<void> _addCustomer() async {
    final credit = widget.creditRepository;
    if (credit == null) return;
    final allCustomers = await credit.listCustomers();
    if (!mounted) return;
    PosCustomer? selected;
    var customers = allCustomers;
    final added = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => KitDialog(
          title: 'Add customer',
          body: [
            CustomerTypeAhead(
              credit: credit,
              customers: customers,
              selected: selected,
              onChanged: (c) => setLocal(() => selected = c),
              onCreated: (c) => setLocal(() {
                customers = [...customers, c];
                selected = c;
              }),
            ),
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(ctx).pop(false),
            ),
            BusyButton(
              key: const Key('bulk_add_customer_confirm'),
              label: 'Add',
              onPressed: selected == null
                  ? null
                  : () async {
                      try {
                        await widget.repository.addBulkCustomer(
                          selected!.id,
                          userId: widget.currentUser.id,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      } catch (e) {
                        if (!ctx.mounted) return;
                        await showResult(
                          ctx,
                          ok: false,
                          title: 'Customer not added',
                          detail: friendlyError(e),
                        );
                      }
                    },
            ),
          ],
        ),
      ),
    );
    if (added == true && mounted) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  Future<void> _openCustomer(BulkCustomer bulk) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _BulkCustomerOrdersScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          customer: bulk.customer,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          saleRepository: widget.saleRepository,
          productRepository: widget.productRepository,
          onChanged: widget.onDataChanged,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Widget _avatar(PosCustomer c) => Container(
    width: 32,
    height: 32,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: AppDesign.accent.withValues(alpha: 0.12),
      shape: BoxShape.circle,
    ),
    child: Text(
      c.name.trim().isEmpty ? '?' : c.name.trim()[0].toUpperCase(),
      style: TextStyle(
        color: AppDesign.accent,
        fontSize: 13,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  Widget _owes(int owed) => Text(
    formatMoney(owed),
    textAlign: TextAlign.right,
    style: TextStyle(
      color: owed > 0 ? AppDesign.amountRed : AppDesign.textMuted,
      fontSize: 13,
      fontWeight: owed > 0 ? FontWeight.w700 : FontWeight.w500,
    ),
  );

  Widget _table(List<BulkCustomer> rows) {
    return LinesTable(
      key: const Key('bulk_customers_table'),
      columns: const [
        LinesTableColumn('No.', width: 46),
        LinesTableColumn('Customer', flex: 4),
        LinesTableColumn(
          'Open orders',
          width: 110,
          align: TextAlign.right,
        ),
        LinesTableColumn('Owes', width: 140, align: TextAlign.right),
      ],
      rowCount: rows.length,
      emptyText: 'No bulk-order customers yet.',
      cells: (i) {
        final b = rows[i];
        return [
          Text(
            '${i + 1}',
            style: TextStyle(color: AppDesign.textMuted, fontSize: 12.5),
          ),
          InkWell(
            key: ValueKey('bulk_customer_row_${b.customer.id}'),
            onTap: () => _openCustomer(b),
            child: Row(
              children: [
                _avatar(b.customer),
                const SizedBox(width: 10),
                Expanded(
                  child: LineItemCell(
                    b.customer.name,
                    sub: b.customer.phone ?? '',
                  ),
                ),
              ],
            ),
          ),
          Text(
            '${b.openOrders}',
            textAlign: TextAlign.right,
            style: TextStyle(color: AppDesign.textStrong, fontSize: 13),
          ),
          _owes(b.owed),
        ];
      },
      phoneRow: (i) {
        final b = rows[i];
        final c = b.customer;
        return InkWell(
          key: ValueKey('bulk_customer_row_${c.id}'),
          onTap: () => _openCustomer(b),
          child: Row(
            children: [
              _avatar(c),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      c.name,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${b.openOrders} open · '
                      '${formatMoney(b.owed)}',
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _owes(b.owed),
            ],
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = _loading ? const <BulkCustomer>[] : _visible;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Bulk orders',
        showBack: widget.showBack,
        actions: [
          if (_isOwner)
            TopBarPill(
              key: const Key('bulk_add_customer'),
              icon: CupertinoIcons.add,
              label: 'Add customer',
              onTap: _addCustomer,
            ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          children: [
            SearchBox(
              controller: _search,
              hint: 'Search customer or phone',
              onChanged: (_) => setState(() {}),
              onClear: () => setState(_search.clear),
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CupertinoActivityIndicator()),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.danger),
                ),
              )
            else
              _table(visible),
          ],
        ),
      ),
    );
  }
}

/// Level 2: one bulk-order customer's orders, prices and list actions.
class _BulkCustomerOrdersScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final PosCustomer customer;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final SaleRepository? saleRepository;
  final ProductRepository? productRepository;
  final VoidCallback? onChanged;

  const _BulkCustomerOrdersScreen({
    required this.repository,
    required this.currentUser,
    required this.customer,
    this.creditRepository,
    this.posInventory,
    this.saleRepository,
    this.productRepository,
    this.onChanged,
  });

  @override
  State<_BulkCustomerOrdersScreen> createState() =>
      _BulkCustomerOrdersScreenState();
}

class _BulkCustomerOrdersScreenState extends State<_BulkCustomerOrdersScreen> {
  List<BulkOrder> _orders = const [];
  Map<String, int> _remaining = const {};
  bool _loading = true;
  String? _error;
  int _pill = 0;
  final TextEditingController _search = TextEditingController();

  bool get _isOwner => widget.currentUser.role == 'OWNER';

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
    try {
      final all = await widget.repository.list();
      final mine = [
        for (final o in all)
          if (o.customerId == widget.customer.id) o,
      ];
      var remaining = <String, int>{};
      final credit = widget.creditRepository;
      if (credit != null) {
        try {
          remaining = await CustomerBalances(
            credit: credit,
            bulkOrders: widget.repository,
            sales: widget.saleRepository,
            userId: widget.currentUser.id,
          ).remainingByDocument(widget.customer.id);
        } catch (_) {
          remaining = const {};
        }
      }
      if (!mounted) return;
      setState(() {
        _orders = mine;
        _remaining = remaining;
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
  }

  bool _isFinished(BulkOrder o) =>
      o.isCancelled || o.step == BulkOrderStep.finished;

  List<BulkOrder> get _visible {
    final q = _search.text.trim().toLowerCase();
    final list = [
      for (final o in _orders)
        if ((_pill == 0 || (_pill == 1 && !_isFinished(o)) ||
                (_pill == 2 && _isFinished(o))) &&
            (q.isEmpty ||
                o.numberLabel.toLowerCase().contains(q) ||
                (o.customerName ?? '').toLowerCase().contains(q)))
          o,
    ];
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  int get _owedTotal {
    var sum = 0;
    for (final o in _orders) {
      if (o.isCancelled) continue;
      final left = _remaining[o.id] ?? o.balance;
      if (left > 0) sum += left;
    }
    return sum;
  }

  int get _openCount => _orders.where((o) => !_isFinished(o)).length;

  int? get _lastOrderMillis {
    DateTime? last;
    for (final o in _orders) {
      if (last == null || o.createdAt.isAfter(last)) last = o.createdAt;
    }
    return last?.millisecondsSinceEpoch;
  }

  Future<void> _newOrder() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => BulkOrderEditorScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          customer: widget.customer,
        ),
      ),
    );
    if (saved == true && mounted) {
      widget.onChanged?.call();
      await _load();
    }
  }

  Future<void> _openPrices() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _BulkCustomerPricesScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          customer: widget.customer,
          productRepository: widget.productRepository,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _removeFromList() async {
    final ok = await confirmAction(
      context,
      title: 'Remove ${widget.customer.name}?',
      message: 'This customer can no longer get bulk orders.',
      confirmLabel: 'Remove from list',
      danger: true,
    );
    if (!ok || !mounted) return;
    try {
      await widget.repository.removeBulkCustomer(
        widget.customer.id,
        userId: widget.currentUser.id,
      );
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Not removed',
        detail: friendlyError(e),
      );
      return;
    }
    if (!mounted) return;
    await showResult(
      context,
      ok: true,
      title: 'Removed from list',
      detail: widget.customer.name,
    );
    if (mounted) {
      widget.onChanged?.call();
      Navigator.of(context).pop(true);
    }
  }

  Future<void> _openOrder(BulkOrder order) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => BulkOrderEditorScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          order: order,
        ),
      ),
    );
    if (mounted) {
      widget.onChanged?.call();
      await _load();
    }
  }

  Widget _kpi(String label, String value, {bool danger = false}) => Expanded(
    child: KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppDesign.textMuted,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: danger ? AppDesign.amountRed : AppDesign.textStrong,
              fontSize: 15,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final visible = _loading ? const <BulkOrder>[] : _visible;
    final last = _lastOrderMillis;
    final lastOrder = last == null
        ? '—'
        : formatAddisDateTime(DateTime.fromMillisecondsSinceEpoch(last));
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.customer.name,
        actions: [
          TopBarPill(
            key: const Key('bulk_new_order'),
            icon: CupertinoIcons.add,
            label: 'New bulk order',
            onTap: _newOrder,
          ),
          if (_isOwner)
            MoreMenu(
              items: [
                MoreMenuItem(
                  label: 'Prices for ${widget.customer.name}',
                  onTap: _openPrices,
                ),
                MoreMenuItem(
                  label: 'Remove from list',
                  danger: true,
                  onTap: _removeFromList,
                ),
              ],
            ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          children: [
            Row(
              children: [
                _kpi('Owes', formatMoney(_owedTotal), danger: _owedTotal > 0),
                const SizedBox(width: 10),
                _kpi('Open orders', '$_openCount'),
                const SizedBox(width: 10),
                _kpi('Last order', lastOrder),
              ],
            ),
            const SizedBox(height: 12),
            SearchBox(
              controller: _search,
              hint: 'Search order number',
              onChanged: (_) => setState(() {}),
              onClear: () => setState(_search.clear),
            ),
            const SizedBox(height: 10),
            AppPillBar(
              items: [
                AppPillItem('All', count: _orders.length),
                AppPillItem('Open', count: _orders.where((o) => !_isFinished(o)).length),
                AppPillItem('Finished', count: _orders.where(_isFinished).length),
              ],
              selectedIndex: _pill,
              onSelect: (i) => setState(() => _pill = i),
            ),
            const SizedBox(height: 12),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CupertinoActivityIndicator()),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.danger),
                ),
              )
            else if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.all(32),
                child: Text(
                  'No orders yet.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppDesign.textMuted,
                    fontSize: 13.5,
                  ),
                ),
              )
            else
              for (final o in visible)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: HistoryCard(
                    entry: BulkOrderHistorySource.entryFor(
                      o,
                      widget.customer,
                      remaining: _remaining,
                    ),
                    onTap: () => _openOrder(o),
                  ),
                ),
          ],
        ),
      ),
    );
  }
}

/// Owner price list for one bulk-order customer (I1/I3).
class _BulkCustomerPricesScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final PosCustomer customer;
  final ProductRepository? productRepository;

  const _BulkCustomerPricesScreen({
    required this.repository,
    required this.currentUser,
    required this.customer,
    this.productRepository,
  });

  @override
  State<_BulkCustomerPricesScreen> createState() =>
      _BulkCustomerPricesScreenState();
}

class _BulkCustomerPricesScreenState
    extends State<_BulkCustomerPricesScreen> {
  final TextEditingController _search = TextEditingController();
  final Map<String, TextEditingController> _priceControllers = {};
  List<Product> _products = const [];
  bool _loading = true;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    for (final c in _priceControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final repo = widget.productRepository;
      final products = repo == null
          ? const <Product>[]
          : await repo.getAllActive();
      final prices = await widget.repository.customerPrices(
        widget.customer.id,
      );
      if (!mounted) return;
      for (final entry in prices.entries) {
        _priceControllers[entry.key] = TextEditingController(
          text: MoneyUtils.minorUnitsToString(entry.value),
        );
      }
      setState(() {
        _products = products;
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
  }

  List<Product> get _visible {
    final q = _search.text.trim().toLowerCase();
    if (q.isEmpty) return _products;
    return [
      for (final p in _products)
        if (p.name.toLowerCase().contains(q) ||
            p.code.toLowerCase().contains(q))
          p,
    ];
  }

  TextEditingController _controllerFor(String productId) =>
      _priceControllers.putIfAbsent(productId, TextEditingController.new);

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    final prices = <String, int>{};
    for (final p in _products) {
      final text = _priceControllers[p.id]?.text.trim() ?? '';
      if (text.isEmpty) continue;
      final value = MoneyUtils.stringToMinorUnits(text);
      if (value == null) {
        setState(() => _saving = false);
        await showResult(
          context,
          ok: false,
          title: 'Prices not saved',
          detail: 'Enter amounts like 1500 or 1500.50.',
        );
        return;
      }
      prices[p.id] = value;
    }
    try {
      await widget.repository.saveCustomerPrices(
        widget.customer.id,
        prices,
        userId: widget.currentUser.id,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      await showResult(
        context,
        ok: false,
        title: 'Prices not saved',
        detail: friendlyError(e),
      );
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    await showResult(
      context,
      ok: true,
      title: 'Prices saved',
      detail: widget.customer.name,
    );
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final visible = _loading ? const <Product>[] : _visible;
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Prices for ${widget.customer.name}',
        actions: [
          TopBarPill(
            key: const Key('bulk_prices_save'),
            label: 'Save',
            onTap: _saving ? () async {} : _save,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        children: [
          SearchBox(
            controller: _search,
            hint: 'Search product',
            onChanged: (_) => setState(() {}),
            onClear: () => setState(_search.clear),
          ),
          const SizedBox(height: 12),
          if (_loading)
            const Padding(
              padding: EdgeInsets.all(40),
              child: Center(child: CupertinoActivityIndicator()),
            )
          else if (_error != null)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.danger),
              ),
            )
          else
            LinesTable(
              key: const Key('bulk_prices_table'),
              columns: const [
                LinesTableColumn('Item', flex: 4),
                LinesTableColumn('Unit', width: 100),
                LinesTableColumn(
                  'Normal price',
                  width: 130,
                  align: TextAlign.right,
                ),
                LinesTableColumn(
                  'Customer price',
                  width: 150,
                  align: TextAlign.right,
                ),
              ],
              rowCount: visible.length,
              emptyText: 'No products yet',
              cells: (i) {
                final p = visible[i];
                return [
                  LineItemCell(p.name, sub: p.code),
                  Text(
                    p.unitLabelAt(0),
                    style: TextStyle(color: AppDesign.textMuted, fontSize: 13),
                  ),
                  Text(
                    formatMoney(p.priceForUnitIndex(0)),
                    textAlign: TextAlign.right,
                    style: TextStyle(color: AppDesign.textStrong, fontSize: 13),
                  ),
                  KitTextField(
                    fieldKey: ValueKey('bulk_price_${p.id}'),
                    controller: _controllerFor(p.id),
                    numeric: true,
                    alignRight: true,
                    hint: 'Normal',
                  ),
                ];
              },
              phoneRow: (i) {
                final p = visible[i];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LineItemCell(p.name, sub: p.code),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${p.unitLabelAt(0)} · '
                            '${formatMoney(p.priceForUnitIndex(0))}',
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 12.5,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 130,
                          child: KitTextField(
                            fieldKey: ValueKey('bulk_price_${p.id}'),
                            controller: _controllerFor(p.id),
                            numeric: true,
                            alignRight: true,
                            hint: 'Normal',
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

/// History entry builder for bulk orders (shared with the customer page).
class BulkOrderHistorySource {
  static HistoryEntry entryFor(
    BulkOrder o,
    PosCustomer? customer, {
    Map<String, int>? remaining,
  }) {
    final name = (customer?.name ?? o.customerName ?? '').trim().isEmpty
        ? 'Customer'
        : (customer?.name ?? o.customerName)!.trim();
    final live = o.lines.where((l) => !l.isDeleted).toList()
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    final totals = o.totals;
    final takenCount = live
        .where(
          (l) =>
              BulkOrderMath.activeQty(l) > 0 &&
              BulkOrderMath.untaken(l, o.takes) <= 0,
        )
        .length;
    final step = o.step;
    final balance = remaining?[o.id] ?? o.balance;
    final keys = <String>{
      if (o.isOpen && balance > 0) 'to_pay',
      if (step == BulkOrderStep.released) 'taking',
      if (step == BulkOrderStep.finished) 'finished',
      if (step == BulkOrderStep.cancelled) 'cancelled',
    };
    final paidSoFar = o.itemsPaid + o.workersPaid;
    final moneyChip = balance == 0
        ? const StatusChipData('Paid', tone: StatusTone.blue)
        : paidSoFar > 0
        ? const StatusChipData('Part paid', tone: StatusTone.amber)
        : const StatusChipData('Payment due', tone: StatusTone.amber);
    final chips = <StatusChipData>[
      switch (step) {
        BulkOrderStep.created => const StatusChipData(
          'Created',
          tone: StatusTone.amber,
        ),
        BulkOrderStep.checked => moneyChip,
        BulkOrderStep.paid => moneyChip,
        BulkOrderStep.released => const StatusChipData(
          'Released',
          tone: StatusTone.purple,
        ),
        BulkOrderStep.finished => const StatusChipData(
          'Finished',
          tone: StatusTone.green,
        ),
        BulkOrderStep.cancelled => const StatusChipData(
          'Cancelled',
          tone: StatusTone.red,
        ),
      },
    ];
    final time = toAddisAbabaTime(o.createdAt);
    return HistoryEntry(
      id: o.id,
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: customer == null ? '' : customerSubline(customer),
      docNo: o.orderNo == null ? 'Not synced yet' : o.numberLabel,
      time: time,
      lines: [
        for (final l in live)
          HistoryLine(
            label: l.productNameSnapshot,
            qtyText:
                '${MoneyUtils.milliunitsToString(BulkOrderMath.activeQty(l))} '
                        '${l.unitLabel ?? ''}'
                    .trim(),
            amountMinor: BulkOrderMath.lineItemsTotal(l),
          ),
      ],
      chips: chips,
      totalMinor: totals.grandTotal,
      totalTone: o.isCancelled
          ? HistoryTotalTone.greyStruck
          : balance > 0 && o.isChecked
          ? HistoryTotalTone.amber
          : HistoryTotalTone.green,
      progress: o.isReleased && live.isNotEmpty
          ? takenCount / live.length
          : null,
      progressLabel: o.isReleased && live.isNotEmpty
          ? '$takenCount of ${live.length} taken'
          : null,
      searchText: [
        name,
        customer?.phone ?? '',
        if (customer != null) customerSubline(customer),
        o.orderNo == null ? '' : o.numberLabel,
        for (final l in live) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      filterKeys: keys,
      day: DateTime(time.year, time.month, time.day),
    );
  }
}
