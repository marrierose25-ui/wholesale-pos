import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/payments/bank_picker.dart';
import '../../core/pickers/customer_type_ahead.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import '../pickups/faktur_give_history.dart';
import '../pickups/pickups_screen.dart';
import 'bulk_order_editor_screen.dart';

/// The one name of a faktur's step, for the customer page and the history.
String fakturStepLabel(BulkOrder o) {
  if (o.step == BulkOrderStep.finished) return 'Finished';
  if (o.step == BulkOrderStep.cancelled) return 'Cancelled';
  if (o.step == BulkOrderStep.created) return 'Created';
  final anyTaken = o.lines.any((l) =>
      !l.isDeleted &&
      BulkOrderMath.activeQty(l) > 0 &&
      BulkOrderMath.taken(l, o.takes) > 0);
  return anyTaken ? 'Loading' : 'Released';
}

/// Faktur sale: level 0 = cities, each with its customers and
/// faktur debt. Owed amounts and counts come from BulkOrderMath on the
/// faktur list, never from Customers credit.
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
  void refreshTab() => _reload();

  Future<void> _reload() async {
    await _load();
    await _pickupsKey.currentState?.reload();
  }

  final _pickupsKey = GlobalKey<PickupsScreenState>();
  bool _showPickups = false;

  /// Fakturs with goods waiting in ቀሪ እቃ. Null until they are loaded.
  int? _pickupCount;

  final TextEditingController _search = TextEditingController();
  List<FakturCity> _cities = const [];
  List<BulkCustomer> _customers = const [];
  List<BulkOrder> _orders = const [];
  bool _loading = true;
  String? _error;

  bool get _isOwner => widget.currentUser.mayDo('faktur_customers');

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
      final cities = await widget.repository.listCities();
      final customers = await widget.repository.listBulkCustomers();
      final orders = await widget.repository.list();
      if (!mounted) return;
      setState(() {
        _cities = cities;
        _customers = customers;
        _orders = orders;
        _pickupCount = orders
            .where((o) => !o.isCancelled && o.hasPickupLeft)
            .length;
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

  List<BulkOrder> _ordersFor(String customerId) => [
    for (final o in _orders)
      if (o.customerId == customerId) o,
  ];

  int _openCount(String customerId) => _ordersFor(customerId)
      .where((o) => !o.isCancelled && o.archivedAt == null)
      .length;

  Map<String?, List<BulkCustomer>> _grouped() {
    final liveIds = {for (final c in _cities) c.id};
    final out = <String?, List<BulkCustomer>>{};
    for (final c in _cities) {
      out[c.id] = [];
    }
    for (final b in _customers) {
      final key = b.cityId != null && liveIds.contains(b.cityId)
          ? b.cityId
          : null;
      out.putIfAbsent(key, () => []).add(b);
    }
    return out;
  }

  bool _cityMatches(String? cityId, String cityName, List<BulkCustomer> cs,
      String q) {
    if (q.isEmpty) return true;
    if (cityName.toLowerCase().contains(q)) return true;
    for (final b in cs) {
      final c = b.customer;
      if (c.name.toLowerCase().contains(q) ||
          (c.phone ?? '').toLowerCase().contains(q) ||
          c.matchesNumberQuery(q)) {
        return true;
      }
      for (final o in _ordersFor(c.id)) {
        if (o.numberLabel.toLowerCase().contains(q) ||
            o.id.toLowerCase().contains(q)) {
          return true;
        }
      }
    }
    return false;
  }

  Future<void> _addCity() async {
    final name = TextEditingController();
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => KitDialog(
          title: 'New city',
          body: [
            const KitLabel('City name'),
            KitTextField(
              fieldKey: const Key('faktur_city_name'),
              controller: name,
              autofocus: true,
              onChanged: (_) => setLocal(() {}),
            ),
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(ctx).pop(false),
            ),
            BusyButton(
              key: const Key('faktur_city_save'),
              label: 'Save',
              onPressed: name.text.trim().isEmpty
                  ? null
                  : () async {
                      try {
                        await widget.repository.saveCity(
                          name: name.text.trim(),
                          userId: widget.currentUser.id,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      } catch (e) {
                        if (!ctx.mounted) return;
                        await showResult(
                          ctx,
                          ok: false,
                          title: 'City not saved',
                          detail: friendlyError(e),
                        );
                      }
                    },
            ),
          ],
        ),
      ),
    );
    // No dispose: the window still draws its field while it closes.
    if (saved == true && mounted) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  Future<void> _renameCity(FakturCity city) async {
    final name = TextEditingController(text: city.name);
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => KitDialog(
          title: 'Rename city',
          body: [
            const KitLabel('City name'),
            KitTextField(
              fieldKey: const Key('faktur_city_name'),
              controller: name,
              autofocus: true,
              onChanged: (_) => setLocal(() {}),
            ),
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(ctx).pop(false),
            ),
            BusyButton(
              label: 'Save',
              onPressed: name.text.trim().isEmpty
                  ? null
                  : () async {
                      try {
                        await widget.repository.saveCity(
                          id: city.id,
                          name: name.text.trim(),
                          userId: widget.currentUser.id,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      } catch (e) {
                        if (!ctx.mounted) return;
                        await showResult(
                          ctx,
                          ok: false,
                          title: 'City not saved',
                          detail: friendlyError(e),
                        );
                      }
                    },
            ),
          ],
        ),
      ),
    );
    // No dispose: the window still draws its field while it closes.
    if (saved == true && mounted) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  Future<void> _deleteCity(FakturCity city) async {
    final ok = await confirmAction(
      context,
      title: 'Delete ${city.name}?',
      message: 'A city with customers cannot be deleted.',
      confirmLabel: 'Delete',
      danger: true,
    );
    if (!ok || !mounted) return;
    try {
      await widget.repository.deleteCity(
        city.id,
        userId: widget.currentUser.id,
      );
    } catch (e) {
      if (!mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'City not deleted',
        detail: friendlyError(e),
      );
      return;
    }
    if (!mounted) return;
    widget.onDataChanged?.call();
    await _load();
  }

  Future<void> _newFaktur() async {
    if (_customers.isEmpty) return;
    final search = TextEditingController();
    final picked = await showDialog<BulkCustomer>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final q = search.text.trim().toLowerCase();
          final list = [
            for (final b in _customers)
              if (q.isEmpty ||
                  b.customer.name.toLowerCase().contains(q) ||
                  (b.customer.phone ?? '').toLowerCase().contains(q) ||
                  b.customer.matchesNumberQuery(q))
                b,
          ];
          return KitDialog(
            title: 'New faktur',
            body: [
              SearchBox(
                controller: search,
                hint: 'Search customer or phone',
                onChanged: (_) => setLocal(() {}),
                onClear: () => setLocal(search.clear),
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 300),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final b in list)
                      ListTile(
                        key: ValueKey('new_faktur_customer_${b.customer.id}'),
                        dense: true,
                        title: Text(b.customer.name),
                        subtitle: Text(
                          [
                            if ((b.customer.phone ?? '').trim().isNotEmpty)
                              b.customer.phone!.trim(),
                            b.customer.numberLabel,
                          ].join(' · '),
                        ),
                        onTap: () => Navigator.of(ctx).pop(b),
                      ),
                  ],
                ),
              ),
            ],
            actions: [
              BusyButton(
                label: 'Cancel',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(),
              ),
            ],
          );
        },
      ),
    );
    // No dispose: the window still draws its field while it closes.
    if (picked == null || !mounted) return;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => BulkOrderEditorScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          customer: picked.customer,
        ),
      ),
    );
    if (mounted) {
      widget.onDataChanged?.call();
      await _load();
    }
  }

  Future<void> _openCity(String? cityId, String cityName) async {
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _CityCustomersScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          saleRepository: widget.saleRepository,
          productRepository: widget.productRepository,
          onChanged: widget.onDataChanged,
          cityId: cityId,
          cityName: cityName,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Widget _avatar(String name) => Container(
    width: 36,
    height: 36,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: AppDesign.accent.withValues(alpha: 0.12),
      shape: BoxShape.circle,
    ),
    child: Text(
      name.trim().isEmpty ? '?' : name.trim().characters.first.toUpperCase(),
      style: TextStyle(
        color: AppDesign.accent,
        fontSize: 14,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  Widget _cityCard(String? cityId, String name, List<BulkCustomer> cs) {
    var open = 0;
    for (final b in cs) {
      open += _openCount(b.customer.id);
    }
    final city = cityId == null
        ? null
        : _cities.where((c) => c.id == cityId).firstOrNull;
    return KitCard(
      child: InkWell(
        key: ValueKey('faktur_city_${cityId ?? 'none'}'),
        onTap: () => _openCity(cityId, name),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _avatar(name),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${plural(cs.length, 'customer')} · '
                        '${plural(open, 'open faktur')}',
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ],
                  ),
                ),
                if (_isOwner && city != null)
                  MoreMenu(
                    items: [
                      MoreMenuItem(
                        label: 'Rename',
                        onTap: () => _renameCity(city),
                      ),
                      MoreMenuItem(
                        label: 'Delete',
                        danger: true,
                        onTap: () => _deleteCity(city),
                      ),
                    ],
                  )
                else
                  Icon(
                    CupertinoIcons.chevron_right,
                    size: 16,
                    color: AppDesign.textMuted,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final grouped = _grouped();
    final q = _search.text.trim().toLowerCase();
    final visibleCities = <(String?, String, List<BulkCustomer>)>[];
    for (final c in _cities) {
      final cs = grouped[c.id] ?? const <BulkCustomer>[];
      if (_cityMatches(c.id, c.name, cs, q)) {
        visibleCities.add((c.id, c.name, cs));
      }
    }
    final noCity = grouped[null] ?? const <BulkCustomer>[];
    if (noCity.isNotEmpty && _cityMatches(null, 'No city', noCity, q)) {
      visibleCities.add((null, 'No city', noCity));
    }
    final customerCount = visibleCities.fold<int>(
      0,
      (s, c) => s + c.$3.length,
    );
    final newFaktur = [
      if (_customers.isNotEmpty && !_showPickups)
        TopBarPill(
          key: const Key('bulk_new_order'),
          icon: CupertinoIcons.add,
          label: 'New faktur',
          onTap: _newFaktur,
        ),
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Faktur',
        showBack: widget.showBack,
        actions: [
          if (_isOwner && !_showPickups && !isPhone(context))
            TopBarPill(
              key: const Key('bulk_add_city'),
              icon: CupertinoIcons.add,
              label: 'City',
              onTap: _addCity,
            ),
          if (!isPhone(context)) ...newFaktur,
          RefreshButton(onRefresh: _reload),
          MoreMenu(
            items: [
              MoreMenuItem(
                label: 'History',
                onTap: () async {
                  await Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => _showPickups
                          ? HistoryScreen(
                              title: 'ቀሪ እቃ history',
                              emptyText: 'No ቀሪ እቃ in this period',
                              source: PickupHistorySource(
                                null,
                                bulkOrders: widget.repository,
                              ),
                            )
                          : HistoryScreen(
                              title: 'Faktur history',
                              emptyText: 'No finished fakturs in this period',
                              source: _ArchivedFakturSource(
                                widget.repository,
                                widget.currentUser,
                                widget.creditRepository,
                                widget.posInventory,
                              ),
                            ),
                    ),
                  );
                },
              ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, newFaktur),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 14, 12, 0),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Align(
                alignment: Alignment.centerLeft,
                heightFactor: 1,
                child: AppSegmented(
                  tabs: const ['Fakturs', 'ቀሪ እቃ'],
                  counts: [null, _pickupCount],
                  selectedIndex: _showPickups ? 1 : 0,
                  onSelect: (i) => setState(() => _showPickups = i == 1),
                ),
              ),
            ),
          ),
          Expanded(
            child: _showPickups
                ? PickupsScreen(
                    key: _pickupsKey,
                    // Null: fakturs only, sales stay in Warehouse.
                    repository: null,
                    bulkOrders: widget.repository,
                    posInventory: widget.posInventory,
                    currentUser: widget.currentUser,
                    onDataChanged: widget.onDataChanged,
                    embedded: true,
                    onCountChanged: (n) => setState(() => _pickupCount = n),
                  )
                : _fakturList(visibleCities, customerCount),
          ),
        ],
      ),
    );
  }

  Widget _fakturList(
    List<(String?, String, List<BulkCustomer>)> visibleCities,
    int customerCount,
  ) => RefreshIndicator(
    onRefresh: () => refreshNow(context, _load),
    child: ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
      children: [
        SearchBox(
          controller: _search,
          hint: 'Search city, customer, phone or faktur no.',
          onChanged: (_) => setState(() {}),
          onClear: () => setState(_search.clear),
        ),
        const SizedBox(height: 10),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            Text(
              '${plural(visibleCities.where((c) => c.$1 != null).length, 'city', 'cities')} · '
              '${plural(customerCount, 'customer')}',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 12.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),

          ],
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
        else if (visibleCities.isEmpty)
          Padding(
            padding: const EdgeInsets.all(32),
            child: Text(
              'No faktur cities yet.',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppDesign.textMuted, fontSize: 13.5),
            ),
          )
        else
          Wrap(
            spacing: 14,
            runSpacing: 14,
            children: [
              for (final c in visibleCities)
                LayoutBuilder(
                  builder: (context, constraints) {
                    final width = constraints.maxWidth;
                    final cardWidth = width >= 900
                        ? (width - 28) / 3
                        : width >= 600
                        ? (width - 14) / 2
                        : width;
                    return SizedBox(
                      width: cardWidth,
                      child: _cityCard(c.$1, c.$2, c.$3),
                    );
                  },
                ),
            ],
          ),
        if (_isOwner && !_loading && isPhone(context))
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: TextButton.icon(
              key: const Key('bulk_add_city'),
              onPressed: _addCity,
              icon: const Icon(CupertinoIcons.add, size: 16),
              label: const Text('Add a city'),
            ),
          ),
      ],
    ),
  );
}

/// Customers of one city.
class _CityCustomersScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final SaleRepository? saleRepository;
  final ProductRepository? productRepository;
  final VoidCallback? onChanged;
  final String? cityId;
  final String cityName;

  const _CityCustomersScreen({
    required this.repository,
    required this.currentUser,
    required this.cityName,
    this.cityId,
    this.creditRepository,
    this.posInventory,
    this.saleRepository,
    this.productRepository,
    this.onChanged,
  });

  @override
  State<_CityCustomersScreen> createState() => _CityCustomersScreenState();
}

class _CityCustomersScreenState extends State<_CityCustomersScreen> {
  final TextEditingController _search = TextEditingController();
  List<BulkCustomer> _customers = const [];
  List<FakturCity> _cities = const [];
  List<BulkOrder> _orders = const [];
  bool _loading = true;
  String? _error;

  bool get _isOwner => widget.currentUser.mayDo('faktur_customers');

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
      final customers = await widget.repository.listBulkCustomers();
      final cities = await widget.repository.listCities();
      final orders = await widget.repository.list();
      final liveIds = {for (final c in cities) c.id};
      final mine = [
        for (final b in customers)
          if (widget.cityId != null
              ? b.cityId == widget.cityId
              : (b.cityId == null || !liveIds.contains(b.cityId)))
            b,
      ];
      if (!mounted) return;
      setState(() {
        _customers = mine;
        _cities = cities;
        _orders = orders;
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

  List<BulkOrder> _ordersFor(String customerId) => [
    for (final o in _orders)
      if (o.customerId == customerId) o,
  ];

  int _openCount(String customerId) => _ordersFor(customerId)
      .where((o) => !o.isCancelled && o.archivedAt == null)
      .length;

  DateTime? _lastFaktur(String customerId) {
    DateTime? last;
    for (final o in _ordersFor(customerId)) {
      if (o.isCancelled) continue;
      if (last == null || o.createdAt.isAfter(last)) last = o.createdAt;
    }
    return last;
  }

  List<BulkCustomer> get _visible {
    final q = _search.text.trim().toLowerCase();
    final list = [
      for (final b in _customers)
        if (q.isEmpty ||
            b.customer.name.toLowerCase().contains(q) ||
            (b.customer.phone ?? '').toLowerCase().contains(q) ||
            b.customer.matchesNumberQuery(q))
          b,
    ];
    list.sort(
      (a, b) => a.customer.name.toLowerCase().compareTo(
        b.customer.name.toLowerCase(),
      ),
    );
    return list;
  }

  Future<void> _addCustomer() async {
    final credit = widget.creditRepository;
    if (credit == null) return;
    final all = await credit.listCustomers();
    final withoutWalkIn = [
      for (final c in all)
        if (c.id != 'walk-in' && c.id != 'giveaway') c,
    ];
    final allBulk = await widget.repository.listBulkCustomers();
    final cityNames = {for (final c in _cities) c.id: c.name};
    final onList = {
      for (final b in allBulk)
        b.customer.id: (b.cityId == null
            ? 'No city'
            : cityNames[b.cityId] ?? 'No city'),
    };
    if (!mounted) return;
    PosCustomer? selected;
    String cityId = widget.cityId ?? (_cities.isEmpty ? '' : _cities.first.id);
    var customers = withoutWalkIn;
    final added = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => KitDialog(
          title: 'Add customer to faktur',
          body: [
            const KitLabel('City'),
            KitSelect<String>(
              value: cityId.isEmpty ? null : cityId,
              hint: 'Choose a city',
              options: [for (final c in _cities) KitOption(c.id, c.name)],
              onChanged: (v) => setLocal(() => cityId = v),
            ),
            const SizedBox(height: 12),
            const KitLabel('Customer'),
            CustomerTypeAhead(
              credit: mayAddCustomer(widget.currentUser) ? credit : null,
              customers: customers,
              selected: selected,
              disabledReasons: onList,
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
              onPressed: selected == null || cityId.isEmpty
                  ? null
                  : () async {
                      try {
                        await widget.repository.addBulkCustomer(
                          selected!.id,
                          cityId: cityId,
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
      widget.onChanged?.call();
      await _load();
    }
  }

  Widget _customerMenu(BulkCustomer b) => MoreMenu(
    items: [
      MoreMenuItem(
        label: b.discountOn ? 'Turn discount off' : 'Turn discount on',
        onTap: () => _setDiscount(b, !b.discountOn),
      ),
      MoreMenuItem(
        label: 'Move to another city',
        onTap: () => _moveCustomer(b),
      ),
      MoreMenuItem(
        label: 'Remove from faktur',
        danger: true,
        onTap: () => _removeCustomer(b),
      ),
    ],
  );

  Future<void> _setDiscount(BulkCustomer b, bool on) async {
    final saved = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.setBulkCustomerDiscount(
          b.customer.id,
          on: on,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: on ? 'Discount is on' : 'Discount is off',
      successDetail: (_) => on
          ? "New fakturs of ${b.customer.name} use each item's discount price."
          : 'New fakturs of ${b.customer.name} use the normal price.',
      failTitle: 'Discount not changed',
    );
    if (saved == true && mounted) {
      await _repriceFakturs(b, on);
      widget.onChanged?.call();
      if (mounted) await _load();
    }
  }

  /// Offers the new prices to the fakturs already filled. Nothing changes
  /// before the old and new totals are shown and agreed to; a faktur with
  /// money or goods on it, a typed price and an item without a discount price
  /// stay as they are.
  Future<void> _repriceFakturs(BulkCustomer b, bool on) async {
    final user = widget.currentUser;
    final changes = <(BulkOrder, int)>[];
    final left = <String>[];
    try {
      final mine = (await widget.repository.list()).where(
        (o) => o.customerId == b.customer.id && o.discountOn != on,
      );
      for (final header in mine) {
        if (header.isCancelled || header.archivedAt != null) continue;
        final order = await widget.repository.get(header.id);
        final label = order.numberLabel;
        if (order.keepsPrices) {
          left.add('$label: it has money or goods on it');
        } else if (!user.can('bulk_orders') || !user.mayDo('faktur_price')) {
          left.add('$label: you may not change its prices');
        } else if (order.isReleased && !user.mayDo('faktur_edit_released')) {
          left.add('$label: it is released');
        } else {
          final total = BulkOrderMath.totalWithDiscount(
            order,
            on,
            await _productsOf(order),
          );
          if (total == null) {
            left.add('$label: its items could not be read');
          } else {
            // Also when the total stays: items added later follow the switch.
            changes.add((order, total));
          }
        }
      }
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Filled fakturs not changed',
          detail: friendlyError(e),
        );
      }
      return;
    }
    if (!mounted || (changes.isEmpty && left.isEmpty)) return;
    final staying = left.isEmpty ? '' : 'Left as they are:\n${left.join('\n')}';
    final moved = [
      for (final c in changes)
        if (c.$2 != c.$1.grandTotal) c,
    ];
    final agreed = moved.isEmpty || await confirmAction(
      context,
      title: 'Change prices on filled fakturs too?',
      message: [
        for (final (order, total) in moved)
          '${order.numberLabel}: ${formatMoney(order.grandTotal)} → ${formatMoney(total)}',
        if (staying.isNotEmpty) '\n$staying',
      ].join('\n'),
      confirmLabel: 'Change prices',
    );
    if (!agreed || !mounted) return;
    var done = 0;
    final failed = <String>[];
    for (final (seen, total) in changes) {
      try {
        // Read again: someone may have changed it while the question was up.
        final order = await widget.repository.get(seen.id);
        if (order.updatedAt != seen.updatedAt || order.keepsPrices) {
          failed.add('${seen.numberLabel}: it changed meanwhile');
          continue;
        }
        await widget.repository.save(
          order: order.withDiscount(on),
          userId: user.id,
        );
        if (total != seen.grandTotal) done++;
      } catch (e) {
        failed.add('${seen.numberLabel}: ${friendlyError(e)}');
      }
    }
    final detail = [
      ...failed,
      if (moved.isEmpty && staying.isNotEmpty) staying,
    ].join('\n');
    if (!mounted || (moved.isEmpty && detail.isEmpty)) return;
    await showResult(
      context,
      ok: failed.isEmpty,
      title: done == 0
          ? 'Filled fakturs not changed'
          : 'Prices changed on ${plural(done, 'faktur')}',
      detail: detail,
    );
  }

  /// The items of [order], as the editor reads them.
  Future<Map<String, Product>> _productsOf(BulkOrder order) async {
    final products = <String, Product>{};
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final matches = await widget.posInventory?.searchProducts(
        storeId: order.storeId,
        query: line.productNameSnapshot,
        // The name also matches longer names, sorted before or after it.
        limit: 200,
      );
      for (final m in matches ?? const <PosInventoryProductMatch>[]) {
        if (m.product.id == line.productId) products[line.productId] = m.product;
      }
    }
    return products;
  }

  Future<void> _moveCustomer(BulkCustomer b) async {
    String? target = _cities
        .where((c) => c.id != b.cityId)
        .map((c) => c.id)
        .firstOrNull;
    final moved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => KitDialog(
          title: 'Move ${b.customer.name}',
          body: [
            const KitLabel('City'),
            KitSelect<String>(
              value: target,
              hint: 'Choose a city',
              options: [
                for (final c in _cities)
                  if (c.id != b.cityId) KitOption(c.id, c.name),
              ],
              onChanged: (v) => setLocal(() => target = v),
            ),
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(ctx).pop(false),
            ),
            BusyButton(
              label: 'Move',
              onPressed: target == null
                  ? null
                  : () async {
                      try {
                        await widget.repository.moveBulkCustomer(
                          b.customer.id,
                          cityId: target!,
                          userId: widget.currentUser.id,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      } catch (e) {
                        if (!ctx.mounted) return;
                        await showResult(
                          ctx,
                          ok: false,
                          title: 'Not moved',
                          detail: friendlyError(e),
                        );
                      }
                    },
            ),
          ],
        ),
      ),
    );
    if (moved == true && mounted) {
      widget.onChanged?.call();
      await _load();
    }
  }

  Future<void> _removeCustomer(BulkCustomer b) async {
    final ok = await confirmAction(
      context,
      title: 'Remove ${b.customer.name}?',
      message: 'This customer can no longer get fakturs.',
      confirmLabel: 'Remove from faktur',
      danger: true,
    );
    if (!ok || !mounted) return;
    try {
      await widget.repository.removeBulkCustomer(
        b.customer.id,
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
    widget.onChanged?.call();
    await _load();
  }

  Future<void> _openCustomer(BulkCustomer b) async {
    List<BulkOrder> open = const [];
    try {
      open = (await widget.repository.list()).where((o) =>
        o.customerId == b.customer.id && !o.isCancelled && o.archivedAt == null).toList();
    } catch (_) {
      // The customer page can retry loading the orders.
    }
    if (!mounted) return;
    if (open.length == 1) {
      await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => BulkOrderEditorScreen(
        repository: widget.repository, currentUser: widget.currentUser, order: open.single,
        creditRepository: widget.creditRepository, posInventory: widget.posInventory,
        onOpenCustomer: () {
          Navigator.of(context).push<bool>(
            MaterialPageRoute(
              builder: (_) => _CustomerFakturScreen(
                repository: widget.repository,
                currentUser: widget.currentUser,
                customer: b.customer,
                cityName: widget.cityName == 'No city' ? '' : widget.cityName,
                creditRepository: widget.creditRepository,
                posInventory: widget.posInventory,
                saleRepository: widget.saleRepository,
                productRepository: widget.productRepository,
                onChanged: widget.onChanged,
              ),
            ),
          );
        },
      )));
      widget.onChanged?.call();
      if (mounted) await _load();
      return;
    }
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _CustomerFakturScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          customer: b.customer,
          cityName: widget.cityName == 'No city' ? '' : widget.cityName,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
          saleRepository: widget.saleRepository,
          productRepository: widget.productRepository,
          onChanged: widget.onChanged,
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
      c.name.trim().isEmpty ? '?' : c.name.trim().characters.first.toUpperCase(),
      style: TextStyle(
        color: AppDesign.accent,
        fontSize: 13,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final visible = _loading ? const <BulkCustomer>[] : _visible;
    final addCustomer = [
      if (_isOwner)
        TopBarPill(
          key: const Key('bulk_add_customer'),
          icon: CupertinoIcons.add,
          label: 'Add customer',
          onTap: () => once(this, _addCustomer),
        ),
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.cityName,
        chips: [StatusChip(plural(_customers.length, 'customer'))],
        actions: [
          if (!isPhone(context)) ...addCustomer,
          RefreshButton(onRefresh: _load),
          MoreMenu(
            items: [
              MoreMenuItem(
                label: 'History',
                onTap: () async {
                  await Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => HistoryScreen(
                        title: 'Faktur history',
                        emptyText: 'No finished fakturs in this period',
                        source: _ArchivedFakturSource(
                          widget.repository,
                          widget.currentUser,
                          widget.creditRepository,
                          widget.posInventory,
                          null,
                          _customers.map((c) => c.customer.id).toSet(),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, addCustomer),
      body: RefreshIndicator(
        onRefresh: () => refreshNow(context, _load),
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
            else ...[
              LinesTable(
                key: const Key('bulk_customers_table'),
                columns: const [
                  LinesTableColumn('Customer', flex: 4),
                  LinesTableColumn('Number', width: 100),
                  LinesTableColumn(
                    'Open fakturs',
                    width: 110,
                    align: TextAlign.right,
                  ),
                  LinesTableColumn('Last faktur', width: 120),
                  LinesTableColumn('', width: 48),
                ],
                rowCount: visible.length,
                emptyText: 'No faktur customers yet.',
                cells: (i) {
                  final b = visible[i];
                  final c = b.customer;
                  final last = _lastFaktur(c.id);
                  return [
                    InkWell(
                      key: ValueKey('bulk_customer_row_${c.id}'),
                      onTap: () => once(this, () => _openCustomer(b)),
                      child: Row(
                        children: [
                          _avatar(c),
                          const SizedBox(width: 10),
                          Expanded(
                            child: LineItemCell(
                              c.name,
                              sub: [
                                c.phone ?? '',
                                if (b.discountOn) 'Discount on',
                              ].where((t) => t.isNotEmpty).join(' · '),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      c.numberLabel,
                      style: TextStyle(
                        color: AppDesign.blue,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      '${_openCount(c.id)}',
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 13,
                      ),
                    ),
                    Text(
                      last == null ? '—' : formatDayShort(last),
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (_isOwner)
                          _customerMenu(b),
                      ],
                    ),
                  ];
                },
                phoneRow: (i) {
                  final b = visible[i];
                  final c = b.customer;
                  return InkWell(
                    key: ValueKey('bulk_customer_row_${c.id}'),
                    onTap: () => once(this, () => _openCustomer(b)),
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
                                '${c.numberLabel} · ${_openCount(c.id)} open'
                                '${b.discountOn ? ' · Discount on' : ''}',
                                style: TextStyle(
                                  color: AppDesign.textMuted,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_isOwner)
                          _customerMenu(b),
                      ],
                    ),
                  );
                },
              ),

            ],
          ],
        ),
      ),
    );
  }
}

/// One customer's faktur page.
class _CustomerFakturScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final PosCustomer customer;
  final String cityName;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final SaleRepository? saleRepository;
  final ProductRepository? productRepository;
  final VoidCallback? onChanged;

  const _CustomerFakturScreen({
    required this.repository,
    required this.currentUser,
    required this.customer,
    required this.cityName,
    this.creditRepository,
    this.posInventory,
    this.saleRepository,
    this.productRepository,
    this.onChanged,
  });

  @override
  State<_CustomerFakturScreen> createState() => _CustomerFakturScreenState();
}

class _CustomerFakturScreenState extends State<_CustomerFakturScreen> {
  List<BulkOrder> orders = const [];
  bool loading = true;
  String? error;
  @override
  void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    try {
      final all = await widget.repository.list();
      if (!mounted) return;
      setState(() {
        orders = all.where((o) => o.customerId == widget.customer.id).toList();
        loading = false; error = null;
      });
    } catch (e) {
      if (mounted) setState(() { loading = false; error = friendlyError(e); });
    }
  }
  Future<void> _open([BulkOrder? order]) async {
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => BulkOrderEditorScreen(
      repository: widget.repository, currentUser: widget.currentUser,
      creditRepository: widget.creditRepository, posInventory: widget.posInventory,
      order: order, customer: order == null ? widget.customer : null,
    )));
    widget.onChanged?.call();
    if (mounted) await _load();
  }
  @override
  Widget build(BuildContext context) {
    final open = orders.where((o) => !o.isCancelled && o.archivedAt == null).toList();
    final phone = MediaQuery.sizeOf(context).width < 600;
    final number = widget.customer.numberLabel;
    final fakturs = [
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Text(
          'Open fakturs',
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 15.5,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      ),
      if (open.isEmpty)
        Text('No open fakturs', style: TextStyle(color: AppDesign.textMuted)),
      for (final o in open)
        Padding(padding: const EdgeInsets.only(bottom: 12), child: _card(o)),
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.customer.name,
        chips: [
          StatusChip(
            widget.cityName.isEmpty ? number : '${widget.cityName} · $number',
          ),
        ],
        actions: [
          if (!phone)
            TopBarPill(
              icon: CupertinoIcons.add,
              label: 'New faktur',
              onTap: () => _open(),
            ),
          RefreshButton(onRefresh: _load),
          MoreMenu(items: [MoreMenuItem(label: 'History', onTap: _history)]),
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, [
        BusyButton(
          label: 'New faktur',
          icon: CupertinoIcons.add,
          big: true,
          onPressed: _open,
        ),
      ]),
      body: loading
          ? const Center(child: CupertinoActivityIndicator())
          : error != null
          ? Center(child: Text(error!))
          : RefreshIndicator(
              onRefresh: () => refreshNow(context, _load),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: fakturs,
              ),
            ),
    );
  }

  Future<void> _history() => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => HistoryScreen(
        title: 'Faktur history',
        emptyText: 'No finished fakturs in this period',
        source: _ArchivedFakturSource(
          widget.repository,
          widget.currentUser,
          widget.creditRepository,
          widget.posInventory,
          widget.customer.id,
        ),
      ),
    ),
  );

  Widget _card(BulkOrder o) {
    final step = fakturStepLabel(o);
    final muted = TextStyle(
      color: AppDesign.textMuted,
      fontSize: 12.5,
      fontFamily: AppDesign.fontBody,
    );
    return InkWell(
      key: ValueKey('customer_faktur_${o.id}'),
      onTap: () => _open(o),
      child: KitCard(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    o.numberLabel,
                    style: TextStyle(
                      color: AppDesign.textStrong,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '${formatDayMonthShort(toAddisAbabaTime(o.createdAt))} · '
                    '${formatAddisTime(o.createdAt)}',
                    style: muted,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(
                  formatMoney(o.grandTotal),
                  style: AppDesign.data(
                    fontSize: 15,
                    weight: FontWeight.w700,
                    color: AppDesign.amountGreen,
                  ),
                ),
                const SizedBox(height: 6),
                StatusChip(
                  step,
                  tone: switch (step) {
                    'Loading' || 'Released' => StatusTone.blue,
                    'Finished' => StatusTone.green,
                    _ => StatusTone.grey,
                  },
                ),
                if (o.balance != o.grandTotal) ...[
                  const SizedBox(height: 6),
                  Text('Remaining ${formatMoney(o.balance)}', style: muted),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ArchivedFakturSource implements HistorySource {
  final BulkOrderRepository repository;
  final User user;
  final CreditRepository? credit;
  final PosInventoryRepository? inventory;
  final String? customerId;
  final Set<String>? customerIds;
  final _pickups = <String, BulkOrder>{};
  _ArchivedFakturSource(this.repository, this.user, this.credit, this.inventory,
      [this.customerId, this.customerIds]);
  @override
  List<HistoryFilter> get filters => const [HistoryFilter('rest', 'ቀሪ እቃ')];
  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    _pickups.clear();
    final entries = <HistoryEntry>[];
    for (final o in await repository.list()) {
      if ((customerId != null && o.customerId != customerId) ||
          (customerIds != null && !customerIds!.contains(o.customerId))) {
        continue;
      }
      if ((o.archivedAt != null || o.isCancelled) &&
          !o.createdAt.isBefore(range.start) &&
          o.createdAt.isBefore(range.end)) {
        entries.add(BulkOrderHistorySource.entryFor(o, null));
      }
      // The same cards as in Warehouse's ቀሪ እቃ history.
      for (final entry in fakturGiveEntries(
        o,
        range,
        pickup: true,
        chip: 'ቀሪ እቃ',
      )) {
        _pickups[entry.id] = o;
        entries.add(entry);
      }
    }
    return entries;
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) => HistorySummary([
    HistorySummaryItem(
      'Fakturs',
      '${visible.where((e) => !_pickups.containsKey(e.id)).length}',
    ),
  ]);
  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    final pickup = _pickups[entry.id];
    if (pickup != null) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => FakturGiveDetail(order: pickup, entry: entry),
        ),
      );
      return;
    }
    final o = await repository.get(entry.id);
    if (!context.mounted) return;
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => BulkOrderEditorScreen(
      repository: repository, currentUser: user, order: o,
      creditRepository: credit, posInventory: inventory,
    )));
  }
}

/// Payment dialog for one faktur.
Future<bool?> showFakturPayDialog({
  required BuildContext context,
  required BulkOrderRepository repository,
  required User currentUser,
  required PosCustomer customer,
  required int due,
  required String orderId,
  String title = 'Mark paid',
}) async {
  final cash = TextEditingController();
  final bank = TextEditingController();
  final bankChoice = BankChoice();
  final done = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) {
        final c = cash.text.trim().isEmpty
            ? 0
            : MoneyUtils.stringToMinorUnits(cash.text.trim()) ?? -1;
        final b = bank.text.trim().isEmpty
            ? 0
            : MoneyUtils.stringToMinorUnits(bank.text.trim()) ?? -1;
        final paying = c + b;
        String? problem;
        if (c < 0 || b < 0) {
          problem = 'Enter amounts like 1500 or 1500.50.';
        } else if (paying <= 0) {
          problem = 'Enter the cash or bank amount received.';
        } else if (paying > due) {
          problem = 'Cash + bank can not be more than ${formatMoney(due)}.';
        } else if (b > 0 && bankChoice.missing) {
          problem = 'Choose which bank the money went into.';
        }
        return KitDialog(
          title: title,
          badge: StatusChip(customer.name, tone: StatusTone.blue),
          body: [
            SummaryRow(
              'To pay',
              formatMoney(due),
              bold: true,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const KitLabel('Cash'),
                      KitTextField(
                        fieldKey: const Key('bulk_pay_cash'),
                        controller: cash,
                        numeric: true,
                        hint: '0',
                        onChanged: (_) => setLocal(() {}),
                      ),
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: () => setLocal(() {
                            cash.text = MoneyUtils.minorUnitsToString(due);
                            bank.text = '';
                          }),
                          child: const Text('All cash'),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const KitLabel('Bank'),
                      KitTextField(
                        fieldKey: const Key('bulk_pay_bank'),
                        controller: bank,
                        numeric: true,
                        hint: '0',
                        onChanged: (_) => setLocal(() {}),
                      ),
                      const SizedBox(height: 4),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: () => setLocal(() {
                            bank.text = MoneyUtils.minorUnitsToString(due);
                            cash.text = '';
                          }),
                          child: const Text('All bank'),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (b > 0) ...[
              const SizedBox(height: 4),
              BankPicker(
                choice: bankChoice,
                onChanged: () => setLocal(() {}),
              ),
            ],
            const SizedBox(height: 8),
            SummaryRow(
              'Paying now',
              paying < 0 ? '—' : formatMoney(paying),
              bold: true,
            ),
            SummaryRow(
              'Left after this',
              paying < 0 || due < paying ? '—' : formatMoney(due - paying),
              tone: SummaryTone.amber,
            ),
            if (problem != null) ...[
              const SizedBox(height: 6),
              Text(
                problem,
                key: const Key('bulk_pay_problem'),
                style: TextStyle(
                  color: AppDesign.amountAmber,
                  fontSize: 12,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ],
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(ctx).pop(false),
            ),
            BusyButton(
              key: const Key('bulk_pay_save'),
              label: 'Save payment',
              onPressed: problem != null
                  ? null
                  : () async {
                      final ok = await runAction<bool>(
                        ctx,
                        action: () async {
                          await repository.payFaktur(
                            orderId: orderId,
                            cashMinor: c,
                            bankMinor: b,
                            bankName: bankChoice.name,
                            full: paying == due,
                            userId: currentUser.id,
                          );
                          return true;
                        },
                        successTitle: 'Payment saved',
                        successDetail: (_) => MoneyUtils.formatBr(paying),
                        failTitle: 'Payment not saved',
                      );
                      if (ok == true && ctx.mounted) {
                        Navigator.of(ctx).pop(true);
                      }
                    },
            ),
          ],
        );
      },
    ),
  );
  // No dispose: the window still draws its fields while it closes.
  return done;
}

/// Owner price list for one bulk-order customer.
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
    final paidSoFar = o.totals.paid;
    final moneyChip = balance == 0
        ? const StatusChipData('Paid', tone: StatusTone.blue)
        : paidSoFar > 0
        ? const StatusChipData('Part paid', tone: StatusTone.amber)
        : const StatusChipData('Payment due', tone: StatusTone.amber);
    final chips = <StatusChipData>[
      switch (fakturStepLabel(o)) {
        'Created' => const StatusChipData(
          'Created',
          tone: StatusTone.amber,
        ),
        'Released' => const StatusChipData(
          'Released',
          tone: StatusTone.purple,
        ),
        'Loading' => const StatusChipData(
          'Loading',
          tone: StatusTone.purple,
        ),
        'Finished' => const StatusChipData(
          'Finished',
          tone: StatusTone.green,
        ),
        'Cancelled' => const StatusChipData(
          'Cancelled',
          tone: StatusTone.red,
        ),
        _ => moneyChip,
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
      totalMinor: totals.ownTotal,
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
