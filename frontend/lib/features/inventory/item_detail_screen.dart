import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/reporting.dart';
import 'package:pos_core/pos_core.dart' show BulkOrderMath;

import '../../core/shell/refresh.dart';
import '../../core/auth/features.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/history/history.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/print_table.dart';
import '../../core/feedback/feedback.dart';
import 'product_wizard.dart';
import 'stock_operations_screen.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// Inventory Item Detail screen per the reference UI spec.
///
/// Three tabs:
/// - General: Item Detail card (SKU, name, unit, weight, buy/sell price),
///   Description box and Quantity in Warehouse card (per-store + totals)
/// - Sold Items: horizontally scrollable ledger table (No., Partner, Type, Date,
///   Before, Qty, After, Price, Total) with transaction type filter
/// - Profit And Loss: placeholder (not shown in reference recordings)
class ItemDetailScreen extends StatefulWidget {
  final Product product;
  final InventoryRepository repository;
  final StockOperationsRepository? stockOperationsRepository;
  final ProductRepository? productRepository;
  final ProductImageRepository? productImageRepository;

  /// Retained for composition compatibility with inventory navigation.
  final PurchaseOrderRepository? purchaseOrderRepository;

  /// Last purchase history feeds the cost_profit "Last purchase price" row
  /// via [lastUnitCostPerSmallestUnitMm].
  final DirectPurchaseRepository? directPurchaseRepository;
  final ReportingRepository? reporting;
  final PickupRepository? pickupRepository;
  final BulkOrderRepository? bulkOrderRepository;
  final User? currentUser;
  final VoidCallback? onDataChanged;

  const ItemDetailScreen({
    super.key,
    required this.product,
    required this.repository,
    this.stockOperationsRepository,
    this.productRepository,
    this.productImageRepository,
    this.purchaseOrderRepository,
    this.directPurchaseRepository,
    this.reporting,
    this.pickupRepository,
    this.bulkOrderRepository,
    this.currentUser,
    this.onDataChanged,
  });

  @override
  State<ItemDetailScreen> createState() => _ItemDetailScreenState();
}

class _ItemDetailScreenState extends State<ItemDetailScreen> {
  int _selectedTab = 0; // 0 = General, 1 = Profit And Loss, 2 = Sold Items
  String _transactionFilter = 'All';

  /// Optional day range applied to the Sold Items ledger (null = all time).
  DateTime? _ledgerFrom;
  DateTime? _ledgerTo;
  String? _dateFilterLabel;
  bool _isLoadingLedger = false;
  final List<StockMovementEntry> _ledger = [];
  bool _hasMoreLedger = true;
  static const _ledgerPageSize = 100;

  /// Per [_ledger] row: the summed change of every newer movement.
  final List<int> _ledgerNewer = [];
  int _ledgerScanned = 0;
  int _ledgerScannedDelta = 0;
  int _ledgerToken = 0;
  DateTime? _ledgerOldestDay;
  final ScrollController _scrollController = ScrollController();

  /// Live copy of the product — refreshed after an edit so the General tab
  /// and the cards below never show the stale constructor value.
  late Product _product;
  List<StoreStock> _storeStocks = const [];
  List<ProductImage> _productImages = const [];
  Map<String, String> _storeNames = {};

  /// Cost & profit figures are gated by the `cost_profit` tick (the owner
  /// always passes). [_costUnitIndex] re-expresses the average cost per
  /// sellable unit; 0 is the biggest unit catalog prices are quoted in.
  /// [_lastPurchaseCostMm] is the Task-1.1 last-purchase cost per smallest
  /// unit, null when there is no purchase history.
  bool get _canSeeCosts => canSeeCosts(widget.currentUser);
  int _costUnitIndex = 0;
  int? _lastPurchaseCostMm;
  final TextEditingController _targetMarginController = TextEditingController();
  final PeriodController _profitPeriod = PeriodController();
  ProfitSummary? _profitSummary;
  List<DailyProfit> _profitDays = const [];
  ItemProfit? _itemProfit;
  bool _profitLoading = false;

  @override
  void initState() {
    super.initState();
    _product = widget.product;
    _loadStoreNames();
    _loadStoreStocks();
    _loadProductImages();
    if (_canSeeCosts) _loadLastPurchaseCost();
    _loadLedger();
    _profitPeriod.addListener(_loadProfit);
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _targetMarginController.dispose();
    _profitPeriod.dispose();
    super.dispose();
  }

  Future<void> _loadProductImages() async {
    final repository = widget.productImageRepository;
    if (repository == null) return;
    try {
      final images = await repository.listImages(_product.id);
      if (!mounted) return;
      setState(() => _productImages = images);
    } catch (_) {
      // The item detail remains usable for a legacy product without photos.
    }
  }

  Future<void> _loadLedger({bool refresh = false}) async {
    if (refresh) {
      _ledger.clear();
      _ledgerNewer.clear();
      _ledgerScanned = 0;
      _ledgerScannedDelta = 0;
      _ledgerOldestDay = null;
      _hasMoreLedger = true;
      _ledgerToken++;
    } else if (_isLoadingLedger || !_hasMoreLedger) {
      return;
    }
    final token = _ledgerToken;
    final repo = widget.stockOperationsRepository;
    if (repo == null) {
      setState(() => _hasMoreLedger = false);
      return;
    }
    setState(() => _isLoadingLedger = true);

    final to = _ledgerTo;
    final end = to == null ? null : DateTime(to.year, to.month, to.day + 1);
    final shownBefore = _shownLedger.length;
    try {
      // The kind and end-date filters run here, not in the query: Before and
      // After need every newer movement, also the ones the filter hides. Pages
      // load until at least one more complete day can be shown.
      do {
        final page = await repo.getMovements(
          productId: _product.id,
          from: _ledgerFrom,
          offset: _ledgerScanned,
          limit: _ledgerPageSize,
        );
        if (!mounted || token != _ledgerToken) return;
        for (final m in page) {
          if (_passesFilter(m) &&
              (end == null || m.occurredAt.isBefore(end))) {
            _ledger.add(m);
            _ledgerNewer.add(_ledgerScannedDelta);
          }
          _ledgerScannedDelta += m.signedDeltaMilliunits;
          _ledgerOldestDay = _ledgerDay(m);
        }
        _ledgerScanned += page.length;
        _hasMoreLedger = page.length >= _ledgerPageSize;
      } while (_hasMoreLedger && _shownLedger.length == shownBefore);
      setState(() => _isLoadingLedger = false);
    } catch (_) {
      if (!mounted || token != _ledgerToken) return;
      setState(() => _isLoadingLedger = false);
    }
  }

  static DateTime _ledgerDay(StockMovementEntry m) {
    final t = toAddisAbabaTime(m.occurredAt);
    return DateTime(t.year, t.month, t.day);
  }

  /// Rows of complete days only: while more pages remain, the oldest loaded
  /// day may be cut in half and its entry count would be wrong.
  List<int> get _shownLedger => [
    for (var i = 0; i < _ledger.length; i++)
      if (!_hasMoreLedger || _ledgerDay(_ledger[i]) != _ledgerOldestDay) i,
  ];

  String _kindLabel(String kind) => switch (kind) {
    'SALE_DEDUCTION' => 'Sale',
    'VOID_RESTORATION' => 'Void',
    'SALE_RETURN' => 'Return',
    'PURCHASE_RECEIPT' => 'Purchase',
    'TRANSFER_IN' => 'Transfer In',
    'TRANSFER_OUT' => 'Transfer Out',
    'ADJUSTMENT_IN' => 'Adjustment In',
    'ADJUSTMENT_OUT' => 'Adjustment Out',
    'STOCKTAKE_IN' => 'Stocktake In',
    'STOCKTAKE_OUT' => 'Stocktake Out',
    _ => kind,
  };

  Future<void> _loadStoreNames() async {
    try {
      final stores = await widget.repository.getStores();
      if (!mounted) return;
      setState(() => _storeNames = {for (final s in stores) s.id: s.name});
    } catch (_) {
      // names are cosmetic; keep the raw ids
    }
  }

  Future<void> _loadStoreStocks() async {
    try {
      final inventory = await widget.repository.getInventory();
      final item = inventory
          .where((i) => i.product.id == _product.id)
          .firstOrNull;
      if (!mounted) return;
      setState(() => _storeStocks = item?.stocks ?? const []);
    } catch (_) {
      if (!mounted) return;
      setState(() => _storeStocks = const []);
    }
  }

  /// Re-reads the product after an edit (the constructor's value is stale)
  /// and refreshes the per-store stock snapshot the Before/After columns
  /// anchor to.
  Future<void> _refreshAfterEdit() async {
    final refreshed = await widget.productRepository?.getById(_product.id);
    if (refreshed != null && mounted) {
      setState(() => _product = refreshed);
    }
    await _loadStoreStocks();
    await _loadProductImages();
  }

  Future<void> _reloadAll() async {
    if (!mounted) return;
    await Future.wait([
      _refreshAfterEdit(),
      _loadStoreNames(),
      if (_canSeeCosts) _loadLastPurchaseCost(),
      if (_profitSummary != null) _loadProfit(),
      _loadLedger(refresh: true),
    ]);
  }

  /// Last purchase price = the most recent purchase line's cost per
  /// smallest unit (`lastUnitCostPerSmallestUnitMm`), displayed
  /// per the biggest unit like every other catalog price.
  Future<void> _loadLastPurchaseCost() async {
    final repo = widget.directPurchaseRepository;
    if (repo == null) return;
    try {
      final costMm = await repo.lastUnitCostPerSmallestUnitMm(_product.id);
      if (!mounted) return;
      setState(() => _lastPurchaseCostMm = costMm);
    } catch (_) {
      // The cost rows degrade to '—' rather than failing the screen.
    }
  }

  int get _totalOnHand =>
      _storeStocks.fold<int>(0, (sum, s) => sum + s.onHandMilliunits);

  /// Balance after [Ledger] entry [i] (list is newest-first).
  /// The current total minus every newer movement, filtered out or not.
  int _afterBalance(int i) => _totalOnHand - _ledgerNewer[i];

  /// Balance before [Ledger] entry [i]: After minus this entry's delta.
  int _beforeBalance(int i) {
    final after = _afterBalance(i);
    return after - _ledger[i].signedDeltaMilliunits;
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 200) {
      _loadLedger();
    }
  }

  /// "Filter By Date" on the Sold Items ledger: presets plus a custom
  /// start/end range, applied through the repository's day-bounded
  /// `occurred_at` filter.
  Future<void> _showFilterByDate(BuildContext anchorContext) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final choice = await showAnchoredPanel<String>(
      context: anchorContext,
      panelBuilder: (panelContext, close) => AnchoredOptionsPanel<String>(
        options: [
          for (final (label, value) in [
            ('All time', 'all'),
            ('Today', 'today'),
            ('This Week', 'week'),
            ('This Month', 'month'),
            ('Custom range…', 'custom'),
          ])
            AnchoredOption(value: value, title: label),
        ],
        close: close,
      ),
    );
    if (choice == null || !mounted) return;

    DateTime? from;
    DateTime? to;
    String? label;
    switch (choice) {
      case 'today':
        from = today;
        to = today;
        label = 'Today';
      case 'week':
        from = today.subtract(const Duration(days: 6));
        to = today;
        label = 'This Week';
      case 'month':
        from = DateTime(today.year, today.month, 1);
        to = today;
        label = 'This Month';
      case 'custom':
        final start = await showCupertinoModalPopup<DateTime>(
          context: context,
          builder: (_) => _LedgerDatePickerSheet(
            initialDate: _ledgerFrom ?? today,
            title: 'Start Date',
          ),
        );
        if (start == null || !mounted) return;
        final end = await showCupertinoModalPopup<DateTime>(
          context: context,
          builder: (_) => _LedgerDatePickerSheet(
            initialDate: _ledgerTo ?? start,
            title: 'End Date',
          ),
        );
        if (end == null || !mounted) return;
        var rangeStart = DateTime(start.year, start.month, start.day);
        var rangeEnd = DateTime(end.year, end.month, end.day);
        if (rangeEnd.isBefore(rangeStart)) {
          final swap = rangeStart;
          rangeStart = rangeEnd;
          rangeEnd = swap;
        }
        from = rangeStart;
        to = rangeEnd;
        label = '${_shortDate(from)} – ${_shortDate(to)}';
      case _:
        break;
    }
    setState(() {
      _ledgerFrom = from;
      _ledgerTo = to;
      _dateFilterLabel = label;
    });
    await _loadLedger(refresh: true);
  }

  void _clearDateFilter() {
    setState(() {
      _ledgerFrom = null;
      _ledgerTo = null;
      _dateFilterLabel = null;
    });
    _loadLedger(refresh: true);
  }

  static String _shortDate(DateTime d) => formatAddisDate(d);

  bool _may(String action) => widget.currentUser?.mayDo(action) ?? false;
  bool get _canEdit => _may('item_edit') || _may('item_price');

  Future<void> _openEditWizard() async {
    final wizardContext = context;
    final productRepository = widget.productRepository;
    if (productRepository == null) {
      await showResult(
        context,
        ok: false,
        title: 'Cannot edit item',
        detail: 'Product editing is unavailable.',
      );
      return;
    }
    List<Store> stores = const [];
    try {
      stores = await widget.repository.getStores();
    } catch (_) {
      // ledger calls need store rows; without them edit is catalog-only
    }
    if (!wizardContext.mounted) return;
    final changed = await ProductWizard.show(
      wizardContext,
      repository: widget.repository,
      stores: stores,
      existingProduct: _product,
      productRepository: productRepository,
      productImageRepository: widget.productImageRepository,
      stockOperationsRepository: widget.stockOperationsRepository,
      actorUserId: widget.currentUser?.id,
      currentUser: widget.currentUser,
    );
    if (changed == true) {
      await _refreshAfterEdit();
      widget.onDataChanged?.call();
      if (mounted) {
        // Spec: finish returns to the detail page with a confirmation.
        await showResult(context, ok: true, title: 'Item saved');
      }
    }
  }

  Future<void> _confirmToggleActive() async {
    final repository = widget.productRepository;
    if (repository == null) {
      await showResult(
        context,
        ok: false,
        title: 'Not available',
        detail: 'Product management is unavailable on this device.',
      );
      return;
    }
    final wasActive = _product.isActive;
    var stockWarning = '';
    if (wasActive) {
      try {
        final inventory = await widget.repository.getInventory();
        final stocks = inventory.where((i) => i.product.id == _product.id)
            .firstOrNull?.stocks ?? const <StoreStock>[];
        stockWarning = stocks.where((s) => s.onHandMilliunits != 0)
            .map((s) => '${s.storeName} ${_product.formatStockBreakdown(s.onHandMilliunits)}')
            .join(', ');
        try {
          final customers = <String>{};
          var openFakturs = 0;
          final pickups = widget.pickupRepository;
          if (pickups != null) {
            for (final order in await pickups.listWaiting()) {
              if (order.lines.any((line) =>
                  line.productId == _product.id && line.waitingMilliunits > 0)) {
                customers.add(order.customerId ?? order.saleId);
              }
            }
          }
          final bulkOrders = widget.bulkOrderRepository;
          if (bulkOrders != null) {
            for (final order in await bulkOrders.list()) {
              final lines = order.lines.where(
                (line) => !line.isDeleted && line.productId == _product.id,
              );
              if (!order.isOpen || lines.isEmpty) continue;
              if (order.archivedAt == null) {
                openFakturs++;
              } else if (lines.any(
                (line) => BulkOrderMath.leftForPickup(line, order.takes) > 0,
              )) {
                customers.add(order.customerId);
              }
            }
          }
          stockWarning = [
            if (stockWarning.isNotEmpty) stockWarning,
            if (customers.isNotEmpty)
              customers.length == 1
                  ? '1 customer still has ቀሪ እቃ of it'
                  : '${customers.length} customers still have ቀሪ እቃ of it',
            if (openFakturs > 0)
              openFakturs == 1 ? 'It is on 1 faktur that is not finished'
                  : 'It is on $openFakturs fakturs that are not finished',
          ].join('. ');
        } catch (_) {
          stockWarning = [
            if (stockWarning.isNotEmpty) stockWarning,
            'Could not check waiting goods',
          ].join('. ');
        }
      } catch (e) {
        if (mounted) await showResult(context, ok: false, title: 'Could not read stock', detail: friendlyError(e));
        return;
      }
      if (!mounted) return;
    }
    final ok = await confirmAction(
      context,
      title: wasActive ? 'Delete this item?' : 'Restore this item?',
      message: wasActive && stockWarning.isNotEmpty
          ? '$stockWarning. Delete anyway?'
          : wasActive
          ? '"${_product.name}" is hidden from inventory and sales. Sales '
                'and stock history stay.'
          : '"${_product.name}" comes back to inventory and sales.',
      confirmLabel: wasActive ? (stockWarning.isEmpty ? 'Delete item' : 'Delete anyway') : 'Restore item',
      danger: wasActive,
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        if (wasActive) {
          await repository.deactivate(_product.id);
        } else {
          await repository.reactivate(_product.id);
        }
        return true;
      },
      successTitle: wasActive ? 'Item deleted' : 'Item restored',
      successDetail: (_) => _product.name,
      failTitle: wasActive ? 'Item not deleted' : 'Item not restored',
    );
    if (done != true) return;
    final refreshed = await repository.getById(_product.id);
    if (!mounted) return;
    if (refreshed != null) setState(() => _product = refreshed);
    widget.onDataChanged?.call();
  }

  void _openStockOperations() {
    final repo = widget.stockOperationsRepository;
    final user = widget.currentUser;
    if (repo == null || user == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StockOperationsScreen(
          repository: repo,
          inventoryRepository: widget.repository,
          currentUser: user,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    ).then((_) {
      if (mounted) _refreshAfterEdit();
    });
  }

  @override
  Widget build(BuildContext context) {
    final tabs = _canSeeCosts
        ? ['General', 'Profit & loss', 'Sold items']
        : ['General', 'Sold items'];

    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: _product.name,
        chips: [
          _product.isActive
              ? const StatusChip('Active', tone: StatusTone.green)
              : const StatusChip('Inactive', tone: StatusTone.grey),
        ],
        actions: [
          RefreshButton(onRefresh: _reloadAll),
          MoreMenu(
            items: [
              if (_canEdit)
                MoreMenuItem(label: 'Edit item', onTap: _openEditWizard),
              if (widget.stockOperationsRepository != null &&
                  widget.currentUser != null)
                MoreMenuItem(
                  label: 'Stock operations',
                  onTap: _openStockOperations,
                ),
              MoreMenuItem(
                label: 'Filter by date',
                onTap: () => _showFilterByDate(context),
              ),
              if (_may('item_delete'))
                MoreMenuItem(
                  label: _product.isActive ? 'Delete item' : 'Restore item',
                  onTap: _confirmToggleActive,
                  danger: _product.isActive,
                ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, [
        if (widget.stockOperationsRepository != null &&
            widget.currentUser != null)
          BusyButton(
            label: 'Move stock',
            style: BusyButtonStyle.outline,
            big: true,
            onPressed: () async => _openStockOperations(),
          ),
        if (_canEdit)
          BusyButton(
            label: 'Edit item',
            big: true,
            onPressed: () async => _openEditWizard(),
          ),
      ]),
      body: SafeArea(
        child: Column(
          children: [
            // Segmented tab control (full-width pill)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Center(
                child: AppSegmented(
                  key: const Key('item_detail_tabs'),
                  tabs: tabs,
                  selectedIndex: _selectedTab,
                  onSelect: (i) => setState(() => _selectedTab = i),
                ),
              ),
            ),
            // Tab content
            Expanded(
              child: _selectedTab == 0
                  ? _buildGeneralTab()
                  : (_canSeeCosts && _selectedTab == 1)
                  ? _buildProfitAndLossTab()
                  : _buildSoldItemsTab(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGeneralTab() {
    return RefreshIndicator(
      onRefresh: () => refreshNow(context, _reloadAll),
      child: ListView(
        controller: _scrollController,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
        children: [
          if (isPhone(context)) ...[
            PhoneStats(
              hero: PhoneHero(
                label: 'In stock',
                value: _product.formatStockBreakdown(_totalOnHand),
              ),
              const [],
            ),
            const SizedBox(height: 10),
          ],
          // Item Detail card
          _buildItemDetailCard(),
          const SizedBox(height: 16),
          // Description box
          _buildDescriptionBox(),
          const SizedBox(height: 16),
          // Quantity in Warehouse card
          _buildQuantityInWarehouseCard(),
        ],
      ),
    );
  }

  Widget _buildItemDetailCard() {
    return _SectionCard(
      title: 'Item Detail',
      children: [
        if (_productImages.isEmpty && isPhone(context))
          const SizedBox.shrink()
        else if (_productImages.isEmpty)
          Container(
            width: double.infinity,
            height: 96,
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: AppDesign.cardSoft,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppDesign.stroke),
            ),
            child: Center(
              child: Icon(
                CupertinoIcons.photo,
                color: AppDesign.textFaint,
                size: 28,
              ),
            ),
          )
        else
          Container(
            width: double.infinity,
            height: 150,
            margin: const EdgeInsets.only(bottom: 12),
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: AppDesign.cardSoft,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: AppDesign.stroke),
            ),
            child: PageView(
              children: [
                for (final image in _productImages)
                  if (image.imageData != null && image.imageData!.isNotEmpty)
                    Image.memory(
                      base64Decode(image.imageData!),
                      fit: BoxFit.contain,
                      errorBuilder: (_, _, _) =>
                          const Icon(CupertinoIcons.photo),
                    ),
              ],
            ),
          ),
        // Two-column grid with hairline dividers
        _LabelValueRow(
          label: 'Item No',
          value: _product.code, // SKU/code
        ),
        _LabelValueRow(label: 'Item Name', value: _product.name),
        _LabelValueRow(label: 'Largest Unit', value: _product.unit),
        if (_product.packUnits.isNotEmpty)
          _LabelValueRow(
            label: 'Smaller Units',
            value: [
              for (var i = 0; i < _product.packUnits.length; i++)
                '1 ${_product.parentUnitLabelAt(i + 1)} = '
                    '${MoneyUtils.milliunitsToString(_product.packUnits[i].factorMilliunits)} '
                    '${_product.unitLabelAt(i + 1)}'
                    '${_product.packUnits[i].priceMinorUnits == null ? '' : ' · ${_formatPrice(_product.packUnits[i].priceMinorUnits!)}'}',
            ].join(', '),
          ),
        if (_canSeeCosts) ..._buildCostRows(),
        _LabelValueRow(
          label: "Workers' price",
          value: _product.workersPriceMinorUnits > 0
              ? '${_formatPrice(_product.workersPriceMinorUnits)} per ${_product.unit}'
              : '—',
        ),
        _LabelValueRow(
          label: 'Selling Price',
          value: _formatPrice(_product.sellingPriceMinorUnits),
          showDivider: _showMarginRows,
        ),
        if ((_product.discountPriceMinorUnits ?? 0) > 0)
          _LabelValueRow(label: 'Discount price', value: _formatPrice(_product.discountPriceMinorUnits!)),
        if (_showMarginRows) ..._buildMarginRows(),
      ],
    );
  }

  /// Cost rows visible only with the `cost_profit` tick. Average cost is
  /// the server-maintained weighted average per smallest unit
  /// (`products.avg_cost_mm`), re-expressed per sellable unit; Stock value
  /// prices everything on hand across all stores at that average; Last
  /// purchase price is the newest purchase line's cost. A NULL average
  /// shows '—' and the margin rows below are skipped entirely.
  List<Widget> _buildCostRows() {
    final avgMm = _product.avgCostMm;
    final biggestFactor = _product.unitFactorMilliunitsAt(0);
    return [
      _LabelValueRow.widget(
        label: 'Average cost',
        valueWidget: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              avgMm == null
                  ? '—'
                  : '${_formatPrice(CostMath.priceForUnitMinor(avgMm, _product.unitFactorMilliunitsAt(_costUnitIndex)))}'
                        ' / ${_product.unitLabelAt(_costUnitIndex)}',
              style: _valueStyle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (_product.unitOptionCount > 1) ...[
              const SizedBox(height: 4),
              Wrap(
                spacing: 4,
                children: [
                  for (var i = 0; i < _product.unitOptionCount; i++)
                    GestureDetector(
                      onTap: () => setState(() => _costUnitIndex = i),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: i == _costUnitIndex
                              ? AppDesign.accent
                              : AppDesign.chipFill,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: i == _costUnitIndex
                                ? AppDesign.accent
                                : AppDesign.chipEdge,
                          ),
                        ),
                        child: Text(
                          _product.unitLabelAt(i),
                          style: TextStyle(
                            color: i == _costUnitIndex
                                ? Colors.white
                                : AppDesign.chipText,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
      _LabelValueRow(
        label: 'Stock value',
        value: avgMm == null
            ? '—'
            : _formatPrice(CostMath.valueMinor(_totalOnHand, avgMm)),
      ),
      _LabelValueRow(
        label: 'Last purchase price',
        value: _lastPurchaseCostMm == null
            ? '—'
            : '${_formatPrice(CostMath.priceForUnitMinor(_lastPurchaseCostMm!, biggestFactor))}'
                  ' / ${_product.unit}',
      ),
    ];
  }

  /// Margin rows render only for accounts that may see costs and only when
  /// the margin is computable (known average, positive selling price).
  bool get _showMarginRows => _canSeeCosts && _marginPercent != null;

  /// Margin % = (selling − average) / selling, both quoted per the biggest
  /// unit. Null when the average is unknown or the selling price is zero —
  /// the margin rows are then skipped.
  double? get _marginPercent {
    final avgMm = _product.avgCostMm;
    final selling = _product.sellingPriceMinorUnits;
    if (avgMm == null || selling <= 0) return null;
    final avgMinor = CostMath.priceForUnitMinor(
      avgMm,
      _product.unitFactorMilliunitsAt(0),
    );
    return (selling - avgMinor) / selling * 100;
  }

  /// Margin % and the what-if "Target margin %" row. The target field is a
  /// calculator only: typing a margin shows the selling price that would
  /// yield it (price = average / (1 − m)) and never writes to the product.
  List<Widget> _buildMarginRows() {
    final margin = _marginPercent;
    return [
      _LabelValueRow(
        label: 'Margin %',
        value: margin == null ? '—' : '${margin.toStringAsFixed(1)}%',
      ),
      _LabelValueRow.widget(
        label: 'Target margin %',
        showDivider: false,
        valueWidget: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 72,
              child: TextField(
                controller: _targetMarginController,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                onChanged: (_) => setState(() {}),
                style: _valueStyle,
                decoration: InputDecoration(
                  isDense: true,
                  suffixText: '%',
                  suffixStyle: TextStyle(color: AppDesign.textLo, fontSize: 11),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: AppDesign.stroke),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: AppDesign.stroke),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                _targetMarginPrice(),
                style: _valueStyle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    ];
  }

  /// The selling price a typed target margin implies: average / (1 − m),
  /// per biggest unit. '—' for blank, invalid or ≥100% margins.
  String _targetMarginPrice() {
    final avgMm = _product.avgCostMm;
    if (avgMm == null) return '—';
    final text = _targetMarginController.text.trim().replaceAll('%', '');
    final pct = double.tryParse(text);
    if (pct == null || pct < 0 || pct >= 100) return '—';
    final avgMinor = CostMath.priceForUnitMinor(
      avgMm,
      _product.unitFactorMilliunitsAt(0),
    );
    return _formatPrice((avgMinor / (1 - pct / 100)).round());
  }

  static final TextStyle _valueStyle = TextStyle(
    color: AppDesign.textHi,
    fontSize: 13,
    fontWeight: FontWeight.w500,
    fontFamily: AppDesign.fontBody,
  );

  Widget _buildDescriptionBox() {
    return CardBox(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppDesign.stroke),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Description',
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 13,
              fontWeight: FontWeight.w600,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            (_product.descriptionText?.trim().isNotEmpty ?? false)
                ? _product.descriptionText!.trim()
                : '—',
            style: TextStyle(
              color: AppDesign.textLo,
              fontSize: 13,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildQuantityInWarehouseCard() {
    final rows = <Widget>[];
    for (final stock in _storeStocks) {
      rows.add(
        _WarehouseRow(
          warehouseName: _storeNames[stock.storeId] ?? stock.storeId,
          quantity: _product.formatStockBreakdown(stock.onHandMilliunits),
          isTotal: false,
        ),
      );
      rows.add(Divider(height: 1, color: AppDesign.stroke));
    }
    if (_storeStocks.isEmpty) {
      rows.add(
        _WarehouseRow(
          warehouseName: 'No stock rows yet',
          quantity: '—',
          isTotal: false,
        ),
      );
    }
    rows.add(
      _WarehouseRow(
        warehouseName: 'Total',
        quantity: _product.formatStockBreakdown(_totalOnHand),
        isTotal: true,
      ),
    );
    return _SectionCard(title: 'Quantity in Warehouse', children: rows);
  }

  Widget _buildProfitAndLossTab() {
    if (!_canSeeCosts || widget.reporting == null) {
      return const SizedBox.shrink();
    }
    if (_profitSummary == null && !_profitLoading) _loadProfit();
    final summary = _profitSummary;
    final dash = '—';
    String money(int? value) =>
        value == null ? dash : MoneyUtils.formatBr(value);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Profit and loss',
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 15,
                fontWeight: FontWeight.w600,
              ),
            ),
            PeriodButton(controller: _profitPeriod),
          ],
        ),
        const SizedBox(height: 12),
        if (_profitLoading) const LinearProgressIndicator(),
        KpiGrid(
          children: [
            KpiTile(
              label: 'Revenue',
              value: money(summary?.revenueMinor),
              icon: CupertinoIcons.money_dollar_circle,
            ),
            KpiTile(
              label: 'Cost',
              value: money(summary?.costMinor),
              icon: CupertinoIcons.arrow_down_circle,
            ),
            KpiTile(
              label: 'Net profit',
              value: money(summary?.netProfitMinor),
              icon: CupertinoIcons.chart_bar,
            ),
            KpiTile(
              label: 'Margin %',
              value: summary?.marginBasisPoints == null
                  ? dash
                  : '${(summary!.marginBasisPoints! / 100).toStringAsFixed(1)}%',
              icon: CupertinoIcons.percent,
            ),
            KpiTile(
              label: 'Qty sold',
              value: _itemProfit == null
                  ? dash
                  : _product.formatStockBreakdown(_itemProfit!.qtyMilliunits),
              icon: CupertinoIcons.cube_box,
            ),
          ],
        ),
        const SizedBox(height: 14),
        SectionCard(
          title: 'Per day',
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: DataTable(
              columns: const [
                DataColumn(label: Text('Date')),
                DataColumn(label: Text('Revenue')),
                DataColumn(label: Text('Profit')),
              ],
              rows: [
                for (final day in _profitDays)
                  DataRow(
                    cells: [
                      DataCell(
                        Text('${day.day.day}/${day.day.month}/${day.day.year}'),
                      ),
                      DataCell(Text(MoneyUtils.formatBr(day.revenueMinor))),
                      DataCell(Text(money(day.netProfitMinor))),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _loadProfit() async {
    final repo = widget.reporting;
    if (!_canSeeCosts || repo == null || _profitLoading) return;
    setState(() => _profitLoading = true);
    final range = _profitPeriod.range;
    try {
      final results = await Future.wait([
        repo.profitSummary(
          from: range.start,
          to: range.end,
          productId: _product.id,
          userId: widget.currentUser?.id,
        ),
        repo.profitByDay(
          from: range.start,
          to: range.end,
          productId: _product.id,
          userId: widget.currentUser?.id,
        ),
        repo.itemProfit(
          from: range.start,
          to: range.end,
          limit: 1,
          sort: ItemProfitSort.profit,
          productId: _product.id,
          userId: widget.currentUser?.id,
        ),
      ]);
      if (!mounted) return;
      setState(() {
        _profitSummary = results[0] as ProfitSummary;
        _profitDays = results[1] as List<DailyProfit>;
        final rows = results[2] as List<ItemProfit>;
        _itemProfit = rows
            .where((row) => row.productId == _product.id)
            .firstOrNull;
        _profitLoading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _profitLoading = false);
    }
  }

  Widget _buildSoldItemsTab() {
    // Spec: a white card titled "Sold Items" with a "Transaction Type"
    // subtitle holding the filter dropdown, then the ledger table.
    final shown = _shownLedger;
    return RefreshIndicator(
      onRefresh: () => refreshNow(context, _reloadAll),
      child: ListView(
        controller: _scrollController,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
        children: [
          CardBox(
            decoration: BoxDecoration(
              color: AppDesign.card,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppDesign.stroke),
              boxShadow: AppDesign.cardShadow(),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Sold items in ${_product.unit}',
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Transaction Type',
                        style: TextStyle(
                          color: AppDesign.textLo,
                          fontSize: 11,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _TransactionFilterDropdown(
                        selectedValue: _transactionFilter,
                        onChanged: (v) {
                          setState(() {
                            _transactionFilter = v;
                            _loadLedger(refresh: true);
                          });
                        },
                      ),
                      if (_dateFilterLabel != null) ...[
                        const SizedBox(height: 8),
                        GestureDetector(
                          onTap: _clearDateFilter,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: AppDesign.chipFill,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: AppDesign.chipEdge),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  CupertinoIcons.calendar,
                                  size: 12,
                                  color: AppDesign.success,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  'Date: $_dateFilterLabel',
                                  style: TextStyle(
                                    color: AppDesign.chipText,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Icon(
                                  CupertinoIcons.xmark,
                                  size: 11,
                                  color: AppDesign.chipText,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          // The ledger table; scrolls sideways on a phone.
          _isLoadingLedger && _ledger.isEmpty
              ? const SizedBox(
                  height: 200,
                  child: Center(child: CupertinoActivityIndicator()),
                )
              : shown.isEmpty && !_hasMoreLedger
              ? _buildEmptyLedger()
              : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Align(alignment: Alignment.centerRight, child: _ledgerPrint()),
                  LinesTable(
                    columns: [
                      for (final (c, label) in _ledgerColumns.skip(1).indexed)
                        LinesTableColumn(
                          label,
                          flex: c == 0 ? 4 : 3,
                          align: c < 3 ? TextAlign.left : TextAlign.right,
                        ),
                    ],
                    phoneBreakpoint: 900,
                    rowCount: shown.length,
                    onRowTap: (n) =>
                        _openLedgerEntry(_ledgerHistoryEntry(shown[n])),
                    cells: (n) => [
                      for (final (c, cell) in _ledgerCells(shown[n]).indexed)
                        c == 0 || c == 7
                            ? Text(
                                cell,
                                textAlign: c == 0 ? null : TextAlign.right,
                                style: AppDesign.body(
                                  color: AppDesign.textStrong,
                                  fontSize: 13,
                                  weight: FontWeight.w600,
                                ),
                              )
                            : LineTextCell(
                                cell,
                                align: c < 3 ? TextAlign.left : TextAlign.right,
                              ),
                    ],
                  ),
                  if (_hasMoreLedger)
                    Center(
                      child: TextButton(
                        onPressed: _isLoadingLedger ? null : _loadLedger,
                        child: const Text('Show older days'),
                      ),
                    ),
                ]),
        ],
      ),
    );
  }

  Widget _buildEmptyLedger() {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 24),
      child: EmptyState('No transactions yet'),
    );
  }

  static const _ledgerColumns = [
    'No.', 'Partner', 'Type', 'Date', 'Before', 'Qty', 'After', 'Price', 'Total',
  ];

  List<String> _ledgerCells(int i) {
    final row = _ledger[i];
    return [
      _ledgerPartner(i), _ledgerType(i), formatAddisDate(row.occurredAt),
      _product.formatStockBreakdown(_beforeBalance(i)), _ledgerQty(i),
      _product.formatStockBreakdown(_afterBalance(i)),
      _ledgerPrice(row) == null ? '—' : _formatPrice(_ledgerPrice(row)!),
      _ledgerTotal(row) == null ? '—' : _formatPrice(_ledgerTotal(row)!),
    ];
  }

  /// A purchase has no sale price: it shows what was paid, to those who may
  /// see costs.
  int? _ledgerPrice(StockMovementEntry row) =>
      row.unitPriceMinorUnits ?? _paid(row, _product.unitFactorMilliunitsAt(0));

  int? _ledgerTotal(StockMovementEntry row) =>
      row.lineTotalMinorUnits ?? _paid(row, row.quantityMilliunits);

  int? _paid(StockMovementEntry row, int milliunits) =>
      _canSeeCosts && row.kind == 'PURCHASE_RECEIPT' && row.unitCostMm != null
      ? CostMath.priceForUnitMinor(row.unitCostMm!, milliunits)
      : null;

  String _ledgerType(int i) => _entryType(_ledger[i]);

  String _entryType(StockMovementEntry m) => switch (m.sourceKind) {
    'BULK_ORDER_RESERVE' ||
    'BULK_ORDER_TAKE' ||
    'BULK_ORDER_RETURN' => 'Faktur',
    'SALE_EDIT' => 'Sale edit',
    'PICKUP_CANCEL' => 'Return',
    'PURCHASE_EDIT' => 'Purchase edit',
    'PURCHASE_VOID' => 'Purchase void',
    _ => _kindLabel(m.kind),
  };

  bool _passesFilter(StockMovementEntry m) {
    final type = _entryType(m);
    return switch (_transactionFilter) {
      'Sales' => const {'Sale', 'Sale edit', 'Void', 'Return'}.contains(type),
      'Faktur' => type == 'Faktur',
      'Purchases' => type.startsWith('Purchase'),
      'Adjustments' =>
        type.startsWith('Adjustment') || type.startsWith('Stocktake'),
      _ => true,
    };
  }

  String _ledgerPartner(int i) => _ledger[i].partnerName ??
      (_ledger[i].saleId != null
          ? 'Berari'
          : (_storeNames[_ledger[i].storeId] ?? _ledger[i].storeId));

  /// Signed and in the same units as Before/After, so the three add up.
  String _ledgerQty(int i) {
    final delta = _ledger[i].signedDeltaMilliunits;
    return '${delta < 0 ? '−' : '+'}'
        '${_product.formatStockBreakdown(delta.abs())}';
  }

  HistoryEntry _ledgerHistoryEntry(int i) {
    final row = _ledger[i];
    final time = toAddisAbabaTime(row.occurredAt);
    final partner = _ledgerPartner(i);
    final type = _ledgerType(i);
    return HistoryEntry(
      id: 'ledger:$i',
      partyName: partner,
      partyInitial: partner.isEmpty ? '?' : partner.characters.first.toUpperCase(),
      partySub: '',
      maxLines: 4,
      docNo: type,
      time: time,
      day: DateTime(time.year, time.month, time.day),
      searchText: '$partner $type'.toLowerCase(),
      lines: [
        HistoryLine(label: 'Qty', qtyText: _ledgerQty(i)),
        HistoryLine(label: 'Stock before', qtyText: _product.formatStockBreakdown(_beforeBalance(i))),
        HistoryLine(label: 'Stock after', qtyText: _product.formatStockBreakdown(_afterBalance(i))),
        if (_ledgerPrice(row) != null)
          HistoryLine(
            label: 'Price',
            qtyText: _formatPrice(_ledgerPrice(row)!),
          ),
      ],
      totalMinor: _ledgerTotal(row),
    );
  }

  Future<void> _openLedgerEntry(HistoryEntry entry) async {
    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) =>
      HistoryPreviewScaffold(
        title: entry.docNo,
        details: [
          HistoryDetail('Partner', entry.partyName),
          HistoryDetail('Type', entry.docNo),
          HistoryDetail('Date', formatAddisDateTime(_ledger[int.parse(entry.id.substring(7))].occurredAt)),
          for (final line in entry.lines) HistoryDetail(line.label, line.qtyText),
          if (entry.totalMinor != null) HistoryDetail('Total', formatMoney(entry.totalMinor!)),
        ],
        tabs: const [],
      )));
  }

  Widget _ledgerPrint() {
    final title = '${_product.name} — Sold items';
    final rows = [
      for (final (n, i) in _shownLedger.indexed)
        ['${n + 1}', ..._ledgerCells(i)],
    ];
    return PrintActions(
      fileName: printFileName(title, 'table'),
      buildDocument: () async => buildTablePrint(
        title: title, header: await loadPrintHeader(), headers: _ledgerColumns, rows: rows,
      ),
    );
  }

  String _formatPrice(int minorUnits) {
    return formatMoney(minorUnits);
  }
}

// Supporting widgets

class _SectionCard extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const _SectionCard({required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    return CardBox(
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppDesign.stroke),
        boxShadow: AppDesign.cardShadow(),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            child: Text(
              title,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
          ...children,
        ],
      ),
    );
  }
}

class _LabelValueRow extends StatelessWidget {
  final String label;
  final String? value;
  final Widget? valueWidget;
  final bool showDivider;

  const _LabelValueRow({
    required this.label,
    required this.value,
    this.showDivider = true,
  }) : valueWidget = null;

  const _LabelValueRow.widget({
    required this.label,
    required Widget this.valueWidget,
    this.showDivider = true,
  }) : value = null;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              flex: 3,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    color: AppDesign.textLo,
                    fontSize: 11,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ),
            Container(width: 1, height: 24, color: AppDesign.stroke),
            Expanded(
              flex: 4,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child:
                    valueWidget ??
                    Text(
                      value!,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        fontFamily: AppDesign.fontBody,
                      ),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.right,
                    ),
              ),
            ),
          ],
        ),
        if (showDivider) Divider(height: 1, color: AppDesign.stroke),
      ],
    );
  }
}

class _WarehouseRow extends StatelessWidget {
  final String warehouseName;
  final String quantity;
  final bool isTotal;

  const _WarehouseRow({
    required this.warehouseName,
    required this.quantity,
    required this.isTotal,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              warehouseName,
              style: TextStyle(
                color: isTotal ? AppDesign.textHi : AppDesign.textLo,
                fontSize: 13,
                fontWeight: isTotal ? FontWeight.w600 : FontWeight.w400,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
          const SizedBox(width: 12),
          // A long multi-unit breakdown wraps under itself instead of
          // running past the card edge.
          Flexible(
            child: Text(
              quantity,
              textAlign: TextAlign.end,
              style: TextStyle(
                color: isTotal ? AppDesign.textHi : AppDesign.textLo,
                fontSize: 13,
                fontWeight: isTotal ? FontWeight.w600 : FontWeight.w400,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TransactionFilterDropdown extends StatelessWidget {
  final String selectedValue;
  final ValueChanged<String> onChanged;

  static const _options = [
    'All', 'Sales', 'Faktur', 'Purchases', 'Adjustments',
  ];

  const _TransactionFilterDropdown({
    required this.selectedValue,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: () => _showDropdown(context),
      child: Container(
        height: 40,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          color: AppDesign.cardSoft,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.stroke),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              selectedValue,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            Icon(
              CupertinoIcons.chevron_down,
              color: AppDesign.textLo,
              size: 18,
            ),
          ],
        ),
      ),
    );
  }

  void _showDropdown(BuildContext context) {
    showAnchoredPanel<String>(
      context: context,
      panelBuilder: (panelContext, close) => AnchoredOptionsPanel<String>(
        options: [
          for (final opt in _options)
            AnchoredOption(
              value: opt,
              title: opt,
              selected: opt == selectedValue,
            ),
        ],
        close: (value) {
          if (value != null) onChanged(value);
          close(value);
        },
      ),
    );
  }
}

/// Single-date picker sheet for the Sold Items "Filter By Date" custom
/// range — same chrome as the Purchased screen's date picker.
class _LedgerDatePickerSheet extends StatefulWidget {
  final DateTime initialDate;
  final String title;

  const _LedgerDatePickerSheet({
    required this.initialDate,
    required this.title,
  });

  @override
  State<_LedgerDatePickerSheet> createState() => _LedgerDatePickerSheetState();
}

class _LedgerDatePickerSheetState extends State<_LedgerDatePickerSheet> {
  late DateTime _selectedDate;

  @override
  void initState() {
    super.initState();
    _selectedDate = widget.initialDate;
  }

  @override
  Widget build(BuildContext context) {
    return CupertinoActionSheet(
      title: Text(widget.title, style: TextStyle(color: AppDesign.textHi)),
      message: SizedBox(
        height: 200,
        child: CupertinoDatePicker(
          mode: CupertinoDatePickerMode.date,
          initialDateTime: _selectedDate,
          maximumDate: DateTime.now(),
          onDateTimeChanged: (date) => setState(() => _selectedDate = date),
        ),
      ),
      actions: [
        CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context, _selectedDate),
          child: Text(
            'Done',
            style: TextStyle(
              color: AppDesign.accent,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ],
      cancelButton: CupertinoActionSheetAction(
        onPressed: () => Navigator.pop(context),
        child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
      ),
    );
  }
}
