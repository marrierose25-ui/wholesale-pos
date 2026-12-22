import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/pickers/customer_type_ahead.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/bulk_order_print.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import 'bulk_order_editor_screen.dart';

/// Faktur sale (Round 5 D1): level 0 = cities, each with its customers and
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
  void refreshTab() {
    _load();
  }

  final TextEditingController _search = TextEditingController();
  List<FakturCity> _cities = const [];
  List<BulkCustomer> _customers = const [];
  List<BulkOrder> _orders = const [];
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
      final cities = await widget.repository.listCities();
      final customers = await widget.repository.listBulkCustomers();
      final orders = await widget.repository.list();
      if (!mounted) return;
      setState(() {
        _cities = cities;
        _customers = customers;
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

  int _owedFor(String customerId) {
    var sum = 0;
    for (final o in _ordersFor(customerId)) {
      if (o.isCancelled) continue;
      final left = o.balance;
      if (left > 0) sum += left;
    }
    return sum;
  }

  int _openCount(String customerId) => _ordersFor(customerId)
      .where((o) => !o.isCancelled && o.step != BulkOrderStep.finished)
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
    WidgetsBinding.instance.addPostFrameCallback((_) => name.dispose());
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
    WidgetsBinding.instance.addPostFrameCallback((_) => name.dispose());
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
    WidgetsBinding.instance.addPostFrameCallback((_) => search.dispose());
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
      name.trim().isEmpty ? '?' : name.trim()[0].toUpperCase(),
      style: TextStyle(
        color: AppDesign.accent,
        fontSize: 14,
        fontWeight: FontWeight.w700,
      ),
    ),
  );

  Widget _cityCard(String? cityId, String name, List<BulkCustomer> cs) {
    var owed = 0;
    var open = 0;
    for (final b in cs) {
      owed += _owedFor(b.customer.id);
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
            const SizedBox(height: 10),
            Divider(height: 1, color: AppDesign.hairline),
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  'Owes',
                  style: TextStyle(
                    color: AppDesign.textMuted,
                    fontSize: 12,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                const Spacer(),
                Text(
                  formatMoney(owed),
                  style: TextStyle(
                    color: owed > 0 ? AppDesign.amountRed : AppDesign.textMuted,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    fontFamily: AppDesign.fontBody,
                  ),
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
    final owedTotal = visibleCities.fold<int>(
      0,
      (s, c) => s + c.$3.fold<int>(0, (t, b) => t + _owedFor(b.customer.id)),
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Faktur sale',
        showBack: widget.showBack,
        actions: [
          if (_isOwner)
            TopBarPill(
              key: const Key('bulk_add_city'),
              icon: CupertinoIcons.add,
              label: 'City',
              onTap: _addCity,
            ),
          if (_customers.isNotEmpty)
            TopBarPill(
              key: const Key('bulk_new_order'),
              icon: CupertinoIcons.add,
              label: 'New faktur',
              onTap: _newFaktur,
            ),
          MoreMenu(
            items: [MoreMenuItem(label: 'Refresh', onTap: _load)],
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
                  '${plural(visibleCities.length, 'city', 'cities')} · '
                  '${plural(customerCount, 'customer')}',
                  style: TextStyle(
                    color: AppDesign.textMuted,
                    fontSize: 12.5,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: 'Owed to you '),
                      TextSpan(
                        text: formatMoney(owedTotal),
                        style: TextStyle(
                          color: owedTotal > 0
                              ? AppDesign.amountRed
                              : AppDesign.textMuted,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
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
          ],
        ),
      ),
    );
  }
}

/// D2: customers of one city.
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

  int _owed(String customerId) {
    var sum = 0;
    for (final o in _ordersFor(customerId)) {
      if (!o.isCancelled && o.balance > 0) sum += o.balance;
    }
    return sum;
  }

  int _openCount(String customerId) => _ordersFor(customerId)
      .where((o) => !o.isCancelled && o.step != BulkOrderStep.finished)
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
        if (c.id != 'walk-in') c,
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
              credit: credit,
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

  Future<void> _openPrices(BulkCustomer b) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _BulkCustomerPricesScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          customer: b.customer,
          productRepository: widget.productRepository,
        ),
      ),
    );
    if (mounted) await _load();
  }

  Future<void> _openCustomer(BulkCustomer b) async {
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
      c.name.trim().isEmpty ? '?' : c.name.trim()[0].toUpperCase(),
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
    final totalOwed = visible.fold<int>(
      0,
      (s, b) => s + _owed(b.customer.id),
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.cityName,
        chips: [StatusChip(plural(_customers.length, 'customer'))],
        actions: [
          if (_isOwner)
            TopBarPill(
              key: const Key('bulk_add_customer'),
              icon: CupertinoIcons.add,
              label: 'Add customer',
              onTap: _addCustomer,
            ),
          MoreMenu(
            items: [MoreMenuItem(label: 'Refresh', onTap: _load)],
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
            else ...[
              LinesTable(
                key: const Key('bulk_customers_table'),
                columns: const [
                  LinesTableColumn('No.', width: 46),
                  LinesTableColumn('Customer', flex: 4),
                  LinesTableColumn('Number', width: 100),
                  LinesTableColumn(
                    'Open fakturs',
                    width: 110,
                    align: TextAlign.right,
                  ),
                  LinesTableColumn('Last faktur', width: 120),
                  LinesTableColumn('Owes', width: 130, align: TextAlign.right),
                ],
                rowCount: visible.length,
                emptyText: 'No faktur customers yet.',
                cells: (i) {
                  final b = visible[i];
                  final c = b.customer;
                  final last = _lastFaktur(c.id);
                  final owed = _owed(c.id);
                  return [
                    Text(
                      '${i + 1}',
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                    InkWell(
                      key: ValueKey('bulk_customer_row_${c.id}'),
                      onTap: () => _openCustomer(b),
                      child: Row(
                        children: [
                          _avatar(c),
                          const SizedBox(width: 10),
                          Expanded(
                            child: LineItemCell(
                              c.name,
                              sub: c.phone ?? '',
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
                        Text(
                          formatMoney(owed),
                          style: TextStyle(
                            color: owed > 0
                                ? AppDesign.amountRed
                                : AppDesign.textMuted,
                            fontSize: 13,
                            fontWeight: owed > 0
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                        if (_isOwner)
                          MoreMenu(
                            items: [
                              MoreMenuItem(
                                label: 'Prices for ${c.name}',
                                onTap: () => _openPrices(b),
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
                          ),
                      ],
                    ),
                  ];
                },
                phoneRow: (i) {
                  final b = visible[i];
                  final c = b.customer;
                  final owed = _owed(c.id);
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
                                '${c.numberLabel} · ${_openCount(c.id)} open · '
                                '${formatMoney(owed)}',
                                style: TextStyle(
                                  color: AppDesign.textMuted,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (_isOwner)
                          MoreMenu(
                            items: [
                              MoreMenuItem(
                                label: 'Prices for ${c.name}',
                                onTap: () => _openPrices(b),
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
                          ),
                      ],
                    ),
                  );
                },
              ),
              const SizedBox(height: 10),
              SummaryRow(
                'Total owed in ${widget.cityName}',
                formatMoney(totalOwed),
                bold: true,
                tone: totalOwed > 0 ? SummaryTone.red : SummaryTone.normal,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// D4: one customer's faktur page.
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
  List<BulkOrder> _orders = const [];
  bool _loading = true;
  String? _error;
  DateTime? _selectedDay;

  /// Follows "Move to another city" while this page stays open.
  late String _cityName = widget.cityName;

  bool get _isOwner => widget.currentUser.role == 'OWNER';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final all = await widget.repository.list();
      final mine = [
        for (final o in all)
          if (o.customerId == widget.customer.id) o,
      ];
      if (!mounted) return;
      setState(() {
        _orders = mine;
        _loading = false;
        _error = null;
        if (_selectedDay == null) {
          final days = _entriesByDay().keys.toList()..sort((a, b) => b.compareTo(a));
          _selectedDay = days.firstOrNull;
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

  List<BulkOrder> get _customerOrders {
    final list = [..._orders]
      ..sort((a, b) {
        final c = a.createdAt.compareTo(b.createdAt);
        return c == 0 ? a.id.compareTo(b.id) : c;
      });
    return list;
  }

  int _owed() {
    var sum = 0;
    for (final o in _orders) {
      if (!o.isCancelled && o.balance > 0) sum += o.balance;
    }
    return sum;
  }

  List<String> _owingNumbers() => [
    for (final o in _orders)
      if (!o.isCancelled && o.balance > 0) o.numberLabel,
  ];

  int _openCount() =>
      _orders.where((o) => !o.isCancelled && o.step != BulkOrderStep.finished).length;

  StatusChipData _paymentChip(BulkOrder o) {
    final paid = o.itemsPaid + o.workersPaid;
    if (o.balance <= 0) {
      return const StatusChipData('Paid', tone: StatusTone.blue);
    }
    if (paid > 0) {
      return const StatusChipData('Part paid', tone: StatusTone.amber);
    }
    return const StatusChipData('Not paid', tone: StatusTone.amber);
  }

  StatusChipData _stepChip(BulkOrder o) {
    final step = o.step;
    final label = switch (step) {
      BulkOrderStep.created => 'Created',
      BulkOrderStep.checked => 'Created',
      BulkOrderStep.paid => 'Created',
      BulkOrderStep.released => 'Released',
      BulkOrderStep.finished => 'Finished',
      BulkOrderStep.cancelled => 'Cancelled',
    };
    final tone = switch (step) {
      BulkOrderStep.finished => StatusTone.green,
      BulkOrderStep.cancelled => StatusTone.red,
      BulkOrderStep.released => StatusTone.purple,
      _ => StatusTone.amber,
    };
    return StatusChipData(label, tone: tone);
  }

  HistoryEntry _fakturEntry(BulkOrder o) {
    final live = o.lines.where((l) => !l.isDeleted).toList()
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    final time = toAddisAbabaTime(o.createdAt);
    final lines = <HistoryLine>[
      for (final l in live)
        HistoryLine(
          label: l.productNameSnapshot,
          qtyText: '${MoneyUtils.milliunitsToString(BulkOrderMath.activeQty(l))} '
              '${l.unitLabel ?? ''}'
              .trim(),
          amountMinor: BulkOrderMath.lineItemsTotal(l),
        ),
      if (o.workersTotal > 0)
        HistoryLine(
          label: "Workers' price",
          qtyText: '',
          amountMinor: o.workersTotal,
        ),
    ];
    return HistoryEntry(
      id: 'faktur:${o.id}',
      partyName: 'Faktur',
      partyInitial: 'F',
      partySub: customerSubline(widget.customer),
      docNo: o.numberLabel,
      time: time,
      lines: lines,
      chips: [
        const StatusChipData('Faktur', tone: StatusTone.purple),
        _paymentChip(o),
        _stepChip(o),
      ],
      totalMinor: o.grandTotal,
      totalTone: o.isCancelled
          ? HistoryTotalTone.greyStruck
          : o.balance > 0
          ? HistoryTotalTone.amber
          : HistoryTotalTone.green,
      searchText: [
        o.numberLabel,
        for (final l in live) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      filterKeys: {'faktur'},
      day: DateTime(time.year, time.month, time.day),
    );
  }

  List<HistoryEntry> _paymentEntries() {
    final groups = <String, List<(BulkOrder, BulkOrderPayment)>>{};
    for (final o in _orders) {
      for (final p in o.payments) {
        final key = p.groupId ?? 'single:${p.id}';
        groups.putIfAbsent(key, () => []).add((o, p));
      }
    }
    final chronological = groups.entries
        .expand((e) => e.value.map((row) => (group: e.key, row: row)))
        .toList()
      ..sort((a, b) => a.row.$2.createdAt.compareTo(b.row.$2.createdAt));
    final running = <String, int>{};
    final clearedGroup = <String, String>{};
    for (final entry in chronological) {
      final (o, p) = entry.row;
      final amount = p.isPayment ? p.amountMinorUnits : -p.amountMinorUnits;
      running[o.id] = (running[o.id] ?? 0) + amount;
      // A cancelled faktur's total is 0, so no payment "cleared" it.
      if (!o.isCancelled &&
          clearedGroup[o.id] == null &&
          running[o.id]! >= o.grandTotal) {
        clearedGroup[o.id] = entry.group;
      }
    }

    final out = <HistoryEntry>[];
    for (final entry in groups.entries) {
      final groupId = entry.key;
      final rows = entry.value;
      final time = toAddisAbabaTime(
        rows
            .map((r) => r.$2.createdAt)
            .reduce((a, b) => a.isAfter(b) ? a : b),
      );
      var cash = 0;
      var bank = 0;
      var total = 0;
      final byOrder = <String, int>{};
      final orderById = <String, BulkOrder>{};
      for (final (o, p) in rows) {
        final sign = p.isPayment ? 1 : -1;
        final amount = sign * p.amountMinorUnits;
        total += amount;
        if (p.isCash) {
          cash += amount;
        } else {
          bank += amount;
        }
        byOrder[o.id] = (byOrder[o.id] ?? 0) + amount;
        orderById[o.id] = o;
      }
      final isRefund = total < 0;
      final ordered = byOrder.keys.toList()
        ..sort((a, b) {
          final oa = orderById[a]!;
          final ob = orderById[b]!;
          final c = oa.createdAt.compareTo(ob.createdAt);
          return c == 0 ? oa.id.compareTo(ob.id) : c;
        });
      final lines = <HistoryLine>[
        if (cash != 0)
          HistoryLine(label: 'Cash', qtyText: '', amountMinor: cash),
        if (bank != 0)
          HistoryLine(label: 'Bank', qtyText: '', amountMinor: bank),
        for (final id in ordered)
          HistoryLine(
            label: isRefund
                ? 'Refunded ${orderById[id]!.numberLabel}'
                : clearedGroup[id] == groupId
                ? 'Cleared ${orderById[id]!.numberLabel} (oldest first)'
                : 'Paid toward ${orderById[id]!.numberLabel}',
            qtyText: '',
            amountMinor: byOrder[id],
          ),
      ];
      final short = groupId.startsWith('single:')
          ? groupId.substring(7)
          : groupId;
      final receipt = 'PAY-${(short.length <= 6 ? short : short.substring(0, 6)).toUpperCase()}';
      out.add(
        HistoryEntry(
          id: '${isRefund ? 'refund' : 'payment'}:$groupId',
          partyName: isRefund ? 'Refund' : 'Payment',
          partyInitial: isRefund ? 'R' : 'P',
          partySub: '',
          docNo: receipt,
          time: time,
          lines: lines,
          chips: [
            StatusChipData(
              isRefund ? 'Refund' : 'Payment',
              tone: isRefund ? StatusTone.amber : StatusTone.green,
            ),
          ],
          totalMinor: total,
          totalTone: isRefund ? HistoryTotalTone.amber : HistoryTotalTone.green,
          searchText: receipt.toLowerCase(),
          filterKeys: {isRefund ? 'refund' : 'payment'},
          day: DateTime(time.year, time.month, time.day),
        ),
      );
    }
    return out;
  }

  Map<DateTime, List<HistoryEntry>> _entriesByDay() {
    final out = <DateTime, List<HistoryEntry>>{};
    for (final o in _orders) {
      final e = _fakturEntry(o);
      out.putIfAbsent(e.day, () => []).add(e);
    }
    for (final e in _paymentEntries()) {
      out.putIfAbsent(e.day, () => []).add(e);
    }
    for (final list in out.values) {
      list.sort((a, b) => b.time.compareTo(a.time));
    }
    return out;
  }

  (int, int, int) _dayStats(DateTime day, Map<DateTime, List<HistoryEntry>> byDay) {
    var dayFaktur = 0;
    var dayPaid = 0;
    var owesAfter = 0;
    for (final o in _orders) {
      final t = toAddisAbabaTime(o.createdAt);
      final d = DateTime(t.year, t.month, t.day);
      if (!o.isCancelled) {
        if (d == day) dayFaktur += o.grandTotal;
        if (!d.isAfter(day)) owesAfter += o.grandTotal;
      }
      for (final p in o.payments) {
        final pt = toAddisAbabaTime(p.createdAt);
        final pd = DateTime(pt.year, pt.month, pt.day);
        final amount = p.isPayment ? p.amountMinorUnits : -p.amountMinorUnits;
        if (pd == day) dayPaid += amount;
        // A cancelled faktur owes nothing, so its money never lowers what
        // the other fakturs owe.
        if (!o.isCancelled && !pd.isAfter(day)) owesAfter -= amount;
      }
    }
    return (dayFaktur, dayPaid, owesAfter);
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

  Future<void> _newOrder() async {
    await Navigator.of(context).push<bool>(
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
    if (mounted) {
      widget.onChanged?.call();
      await _load();
    }
  }

  Future<void> _recordPayment() async {
    final due = _owed();
    if (due <= 0) return;
    final done = await showFakturPayDialog(
      context: context,
      repository: widget.repository,
      currentUser: widget.currentUser,
      customer: widget.customer,
      due: due,
      title: 'Record payment',
      upToOrderId: null,
    );
    if (done == true && mounted) {
      widget.onChanged?.call();
      await _load();
    }
  }

  Future<void> _moveCustomer() async {
    final cities = await widget.repository.listCities();
    final onList = await widget.repository.listBulkCustomers();
    final mine = onList
        .where((b) => b.customer.id == widget.customer.id)
        .firstOrNull;
    String? target = cities
        .where((c) => c.id != mine?.cityId)
        .map((c) => c.id)
        .firstOrNull;
    if (!mounted) return;
    if (target == null) {
      await showResult(
        context,
        ok: false,
        title: 'Not moved',
        detail: 'Add another city first.',
      );
      return;
    }
    final moved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => KitDialog(
          title: 'Move ${widget.customer.name}',
          body: [
            const KitLabel('City'),
            KitSelect<String>(
              value: target,
              hint: 'Choose a city',
              options: [
                for (final c in cities)
                  if (c.id != mine?.cityId) KitOption(c.id, c.name),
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
              onPressed: () async {
                try {
                  await widget.repository.moveBulkCustomer(
                    widget.customer.id,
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
      setState(
        () => _cityName = cities.firstWhere((c) => c.id == target).name,
      );
      widget.onChanged?.call();
      await _load();
    }
  }

  Future<void> _removeCustomer() async {
    final ok = await confirmAction(
      context,
      title: 'Remove ${widget.customer.name}?',
      message: 'This customer can no longer get fakturs.',
      confirmLabel: 'Remove from faktur',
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
    widget.onChanged?.call();
    Navigator.of(context).pop(true);
  }

  Future<pw.Document> _printNewest() async {
    final sorted = [..._orders]
      ..removeWhere((o) => o.isCancelled)
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final newest = sorted.first;
    return buildBulkOrderPrint(
      model: BulkOrderPrintModel.fromOrder(
        newest,
        customerPhone: widget.customer.phone,
        customerNumber: widget.customer.numberLabel,
        customerOrders: _customerOrders,
      ),
      header: await loadPrintHeader(),
    );
  }

  void _openPaymentPreview(HistoryEntry entry) {
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => HistoryPreviewScaffold(
          title: entry.docNo,
          chips: entry.chips,
          details: [
            HistoryDetail('Customer', widget.customer.name),
            HistoryDetail('Amount', formatMoney(entry.totalMinor ?? 0)),
          ],
          tabs: [
            HistoryTab(
              'Payment',
              (_) => ListView(
                padding: const EdgeInsets.all(16),
                children: [HistoryCard(entry: entry)],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _kpis() {
    final owed = _owed();
    final owing = _owingNumbers();
    final payments = [
      for (final e in _paymentEntries())
        if ((e.totalMinor ?? 0) > 0) e,
    ]..sort((a, b) => b.time.compareTo(a.time));
    final lastPayment = payments.firstOrNull;
    final lastAmount = lastPayment?.totalMinor ?? 0;
    final lastCaption = lastPayment == null
        ? null
        : '${formatDayShort(lastPayment.time)} · ${lastPayment.docNo}';
    final tiles = [
      KpiLetterTile(
        letter: 'O',
        label: 'Owes',
        value: formatMoney(owed),
        caption: owing.isEmpty ? null : 'from ${owing.join(', ')}',
        tone: StatusTone.red,
        valueColor: owed > 0 ? AppDesign.amountRed : null,
      ),
      KpiLetterTile(
        letter: 'F',
        label: 'Open fakturs',
        value: '${_openCount()}',
        caption: 'not finished yet',
        tone: StatusTone.blue,
      ),
      KpiLetterTile(
        letter: 'P',
        label: 'Last payment',
        value: formatMoney(lastAmount),
        caption: lastCaption,
        tone: StatusTone.green,
      ),
    ];
    return LayoutBuilder(
      builder: (context, c) {
        if (c.maxWidth < 700) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < tiles.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                tiles[i],
              ],
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < tiles.length; i++) ...[
              if (i > 0) const SizedBox(width: 10),
              Expanded(child: tiles[i]),
            ],
          ],
        );
      },
    );
  }

  Widget _dayEntries(List<HistoryEntry> entries) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final e in entries)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: HistoryCard(
              entry: e,
              onTap: () {
                if (e.id.startsWith('faktur:')) {
                  final id = e.id.substring('faktur:'.length);
                  final o = _orders.where((x) => x.id == id).firstOrNull;
                  if (o != null) _openOrder(o);
                } else {
                  _openPaymentPreview(e);
                }
              },
            ),
          ),
      ],
    );
  }

  Widget _dayCards(Map<DateTime, List<HistoryEntry>> byDay, List<DateTime> days,
      DateTime? selected, ValueChanged<DateTime> onSelect) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final day in days)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Builder(
              builder: (context) {
                final stats = _dayStats(day, byDay);
                final active = selected == day;
                return InkWell(
                  key: ValueKey('faktur_day_${day.toIso8601String()}'),
                  onTap: () => onSelect(day),
                  borderRadius: BorderRadius.circular(AppDesign.cardRadius),
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: active
                          ? AppDesign.primary.withValues(alpha: 0.08)
                          : AppDesign.card,
                      borderRadius: BorderRadius.circular(AppDesign.cardRadius),
                      border: Border.all(
                        color: active ? AppDesign.primary : AppDesign.cardBorder,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          formatDayShort(day),
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Faktur ${formatMoney(stats.$1)} '
                          'Paid ${formatMoney(stats.$2)}',
                          style: TextStyle(
                            color: AppDesign.textSecondary,
                            fontSize: 11.5,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Owes after: ${formatMoney(stats.$3 < 0 ? 0 : stats.$3)}',
                          style: TextStyle(
                            color: AppDesign.textMuted,
                            fontSize: 11.5,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final byDay = _entriesByDay();
    final days = byDay.keys.toList()..sort((a, b) => b.compareTo(a));
    final selected = _selectedDay != null && byDay.containsKey(_selectedDay)
        ? _selectedDay
        : days.firstOrNull;
    final subtitle = [
      if ((widget.customer.phone ?? '').trim().isNotEmpty)
        widget.customer.phone!.trim(),
      widget.customer.numberLabel,
      if (_cityName.trim().isNotEmpty) _cityName.trim(),
    ].join(' · ');
    final printable = [..._orders]
      ..removeWhere((o) => o.isCancelled)
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final newest = printable.firstOrNull;
    final appBar = AppTopBar(
      title: widget.customer.name,
      chips: [StatusChip(subtitle)],
      actions: [
        if (newest != null)
          RoundIconButton(
            key: const Key('faktur_print'),
            icon: CupertinoIcons.printer,
            tooltip: 'Print newest faktur',
            onTap: () => printDocument(
              context,
              _printNewest,
              printFileName('Faktur', newest.numberLabel,
                  date: newest.createdAt),
            ),
          ),
        if (_isOwner && _owed() > 0)
          TopBarPill(
            key: const Key('faktur_record_payment'),
            label: 'Record payment',
            onTap: _recordPayment,
          ),
        TopBarPill(
          key: const Key('bulk_new_order'),
          icon: CupertinoIcons.add,
          label: 'New faktur',
          onTap: _newOrder,
        ),
        if (_isOwner)
          MoreMenu(
            items: [
              MoreMenuItem(
                label: 'Prices for ${widget.customer.name}',
                onTap: () async {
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
                },
              ),
              MoreMenuItem(
                label: 'Move to another city',
                onTap: _moveCustomer,
              ),
              MoreMenuItem(
                label: 'Remove from faktur',
                danger: true,
                onTap: _removeCustomer,
              ),
            ],
          ),
      ],
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: appBar,
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          children: [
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
              _kpis(),
              const SizedBox(height: 14),
              if (days.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(32),
                  child: Text(
                    'No fakturs yet.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 13.5,
                    ),
                  ),
                )
              else
                LayoutBuilder(
                  builder: (context, c) {
                    if (c.maxWidth < 900) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final day in days)
                            _dayCards(
                              byDay,
                              [day],
                              null,
                              (d) {
                                Navigator.of(context).push<void>(
                                  MaterialPageRoute(
                                    builder: (_) => Scaffold(
                                      backgroundColor: AppDesign.screenBg,
                                      appBar: AppTopBar(
                                        title: formatDayShort(day),
                                        chips: [
                                          StatusChip(
                                            '${byDay[day]!.length} entries',
                                          ),
                                        ],
                                      ),
                                      body: ListView(
                                        padding: const EdgeInsets.all(16),
                                        children: [
                                          _dayEntries(byDay[day]!),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 330,
                          child: _dayCards(
                            byDay,
                            days,
                            selected,
                            (d) => setState(() => _selectedDay = d),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                formatHistoryDay(selected!),
                                style: TextStyle(
                                  color: AppDesign.textStrong,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                  fontFamily: AppDesign.fontBody,
                                ),
                              ),
                              const SizedBox(height: 10),
                              _dayEntries(byDay[selected]!),
                            ],
                          ),
                        ),
                      ],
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

/// Shared payment dialog used by D4 (Record payment, upToOrderId null) and
/// D6 (Mark paid, upToOrderId = this faktur).
Future<bool?> showFakturPayDialog({
  required BuildContext context,
  required BulkOrderRepository repository,
  required User currentUser,
  required PosCustomer customer,
  required int due,
  String? upToOrderId,
  String title = 'Mark paid',
}) async {
  final cash = TextEditingController();
  final bank = TextEditingController();
  var full = true;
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
        } else if (full && paying != due) {
          problem = 'Cash + bank must equal ${formatMoney(due)}.';
        } else if (!full && paying <= 0) {
          problem = 'Enter the cash or bank amount received.';
        } else if (!full && paying > due) {
          problem = 'Cash + bank can not be more than ${formatMoney(due)}.';
        } else if (!full && paying == due) {
          problem = 'Cash + bank must be less than ${formatMoney(due)}.';
        }
        return KitDialog(
          title: title,
          badge: StatusChip(customer.name, tone: StatusTone.blue),
          body: [
            SummaryRow(
              'To pay (incl. previous balance)',
              formatMoney(due),
              bold: true,
            ),
            const SizedBox(height: 8),
            AppSegmented(
              tabs: const ['Full', 'Partial'],
              selectedIndex: full ? 0 : 1,
              onSelect: (i) => setLocal(() => full = i == 0),
            ),
            const SizedBox(height: 10),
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
                        hint: '0.00',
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
                        hint: '0.00',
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
            const SizedBox(height: 8),
            SummaryRow(
              'Paying now',
              paying < 0 ? '—' : formatMoney(paying),
              bold: true,
            ),
            if (!full)
              SummaryRow(
                'Stays owed (carried to the next faktur)',
                due - paying < 0 ? '—' : formatMoney(due - paying),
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
                            customerId: customer.id,
                            upToOrderId: upToOrderId,
                            cashMinor: c,
                            bankMinor: b,
                            full: full,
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
  WidgetsBinding.instance.addPostFrameCallback((_) {
    cash.dispose();
    bank.dispose();
  });
  return done;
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
