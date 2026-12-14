import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/auth/features.dart';
import '../../core/theme/app_design.dart';
import 'product_wizard_v2.dart';

/// Inventory Item Detail screen per the reference UI spec.
///
/// Three tabs:
/// - General: Item Detail card (SKU, name, unit, weight, buy/sell price),
///   Description box, Quantity in Warehouse card (per-store + totals +
///   Future Quantity / Quantity on hand)
/// - Sold Items: horizontally scrollable ledger table (No., Partner, Type, Date,
///   Before, Qty, After, Price, Total) with transaction type filter
/// - Profit And Loss: placeholder (not shown in reference recordings)
class ItemDetailScreen extends StatefulWidget {
  final Product product;
  final InventoryRepository repository;
  final StockOperationsRepository? stockOperationsRepository;
  final ProductRepository? productRepository;
  final ProductImageRepository? productImageRepository;

  /// Optional: open purchase orders feed the "Future Quantity" row
  /// (on-hand + outstanding ordered quantities). Null shows '—'.
  final PurchaseOrderRepository? purchaseOrderRepository;

  /// Last purchase history feeds the cost_profit "Last purchase price" row
  /// via [lastUnitCostPerSmallestUnitMm].
  final DirectPurchaseRepository? directPurchaseRepository;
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
  static const _ledgerPageSize = 20;
  final ScrollController _scrollController = ScrollController();

  /// Live copy of the product — refreshed after an edit so the General tab
  /// and the cards below never show the stale constructor value.
  late Product _product;
  List<StoreStock> _storeStocks = const [];
  List<ProductImage> _productImages = const [];
  Map<String, String> _storeNames = {};
  int? _futureQuantityMilliunits;

  /// Cost & profit figures are gated by the `cost_profit` tick (the owner
  /// always passes). [_costUnitIndex] re-expresses the average cost per
  /// sellable unit; 0 is the biggest unit catalog prices are quoted in.
  /// [_lastPurchaseCostMm] is the Task-1.1 last-purchase cost per smallest
  /// unit, null when there is no purchase history.
  bool get _canSeeCosts => canSeeCosts(widget.currentUser);
  int _costUnitIndex = 0;
  int? _lastPurchaseCostMm;
  final TextEditingController _targetMarginController =
      TextEditingController();

  @override
  void initState() {
    super.initState();
    _product = widget.product;
    _loadStoreNames();
    _loadStoreStocks();
    _loadProductImages();
    _loadFutureQuantity();
    if (_canSeeCosts) _loadLastPurchaseCost();
    _loadLedger();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _targetMarginController.dispose();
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
      _hasMoreLedger = true;
    }
    if (_isLoadingLedger || !_hasMoreLedger) return;

    setState(() => _isLoadingLedger = true);

    try {
      final repo = widget.stockOperationsRepository;
      // shortcut: the filter maps to one movement kind; a multi-kind
      // filter (e.g. all adjustments) needs a contract-level `kinds` param.
      final movements = repo == null
          ? <StockMovementEntry>[]
          : await repo.getMovements(
              productId: _product.id,
              kind: _filterKind,
              from: _ledgerFrom,
              to: _ledgerTo,
              offset: _ledger.length,
              limit: _ledgerPageSize,
            );

      if (!mounted) return;
      setState(() {
        _ledger.addAll(movements);
        _hasMoreLedger = movements.length >= _ledgerPageSize;
        _isLoadingLedger = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoadingLedger = false);
    }
  }

  String? get _filterKind => switch (_transactionFilter) {
    'Sales' => 'SALE_DEDUCTION',
    'Purchases' => 'PURCHASE_RECEIPT',
    'Adjustments' => 'ADJUSTMENT_OUT',
    _ => null,
  };

  String _kindLabel(String kind) => switch (kind) {
    'SALE_DEDUCTION' => 'Sale',
    'VOID_RESTORATION' => 'Void',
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

  /// "Future Quantity" = on-hand + outstanding quantities on open purchase
  /// orders (ordered minus received, drafts and cancelled excluded).
  Future<void> _loadFutureQuantity() async {
    final repo = widget.purchaseOrderRepository;
    if (repo == null) return;
    try {
      final orders = await repo.getOrders();
      var outstanding = 0;
      for (final order in orders) {
        if (order.status == PurchaseOrderStatus.draft ||
            order.status == PurchaseOrderStatus.cancelled) {
          continue;
        }
        for (final line in order.lines) {
          if (line.productId == _product.id) {
            outstanding += line.outstandingMilliunits;
          }
        }
      }
      if (!mounted) return;
      setState(() => _futureQuantityMilliunits = _totalOnHand + outstanding);
    } catch (_) {
      // Future quantity is informational; the card stays usable without it.
    }
  }

  /// Last purchase price = the most recent purchase line's cost per
  /// smallest unit (Task 1.1's `lastUnitCostPerSmallestUnitMm`), displayed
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
  /// Start with current total, subtract deltas of newer entries (0 to i-1)
  /// to get the balance after this entry was applied.
  int _afterBalance(int i) {
    var balance = _totalOnHand;
    // Subtract deltas of all entries newer than i (0 to i-1)
    for (int j = 0; j < i; j++) {
      balance -= _ledger[j].signedDeltaMilliunits;
    }
    return balance;
  }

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

  void _showOverflowMenu(BuildContext anchorContext) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: AppDesign.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) {
        Widget action(
          IconData icon,
          Color color,
          String label,
          VoidCallback onTap,
        ) {
          return ListTile(
            leading: Icon(icon, color: color, size: 22),
            title: Text(
              label,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 14,
                fontWeight: FontWeight.w500,
              ),
            ),
            onTap: () {
              Navigator.pop(sheetContext);
              onTap();
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 8),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: AppDesign.stroke,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Actions',
                    style: TextStyle(
                      color: AppDesign.textLo,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                    ),
                  ),
                ),
              ),
              action(
                CupertinoIcons.calendar,
                AppDesign.success,
                'Filter By Date',
                () => _showFilterByDate(anchorContext),
              ),
              action(
                CupertinoIcons.pencil,
                AppDesign.accent,
                'Edit',
                _openEditWizard,
              ),
              action(
                _product.isActive
                    ? CupertinoIcons.trash
                    : CupertinoIcons.arrow_counterclockwise_circle,
                _product.isActive ? AppDesign.danger : AppDesign.success,
                _product.isActive ? 'Delete' : 'Restore',
                _confirmToggleActive,
              ),
              action(CupertinoIcons.printer, AppDesign.textLo, 'Print', () {}),
              const Divider(height: 1),
              ListTile(
                title: Text(
                  'Cancel',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppDesign.textLo,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                onTap: () => Navigator.pop(sheetContext),
              ),
              const SizedBox(height: 8),
            ],
          ),
        );
      },
    );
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

  static String _shortDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  Future<void> _openEditWizard() async {
    final wizardContext = context;
    final productRepository = widget.productRepository;
    if (productRepository == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Product editing is unavailable.')),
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
    final changed = await ProductWizardV2.show(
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
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Inventory updated!')));
      }
    }
  }

  void _confirmToggleActive() {
    final repository = widget.productRepository;
    if (repository == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Product management is unavailable.')),
      );
      return;
    }
    final wasActive = _product.isActive;
    final action = wasActive ? 'Delete' : 'Restore';
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('$action Item'),
        content: Text(
          wasActive
              ? 'Delete "${_product.name}"? The item is hidden from inventory '
                    'and sales; existing sales and stock history are preserved.'
              : 'Restore "${_product.name}"?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              try {
                if (wasActive) {
                  await repository.deactivate(_product.id);
                } else {
                  await repository.reactivate(_product.id);
                }
                final refreshed = await repository.getById(_product.id);
                if (!mounted) return;
                if (refreshed != null) setState(() => _product = refreshed);
                widget.onDataChanged?.call();
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      wasActive
                          ? 'Item deleted successfully.'
                          : 'Item restored successfully.',
                    ),
                  ),
                );
              } catch (error) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Could not $action item: $error')),
                );
              }
            },
            child: Text(
              action,
              style: TextStyle(
                color: wasActive ? AppDesign.danger : AppDesign.success,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tabs = ['General', 'Profit And Loss', 'Sold Items'];

    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.appBar,
        elevation: 0,
        leading: IconButton(
          icon: Icon(CupertinoIcons.back, color: AppDesign.textHi, size: 24),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          'Inventory',
          style: TextStyle(
            color: AppDesign.textHi,
            fontSize: 16.5,
            fontWeight: FontWeight.w600,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        centerTitle: true,
        actions: [
          Builder(
            builder: (anchorContext) => IconButton(
              icon: Icon(
                CupertinoIcons.ellipsis,
                color: AppDesign.textLo,
                size: 22,
              ),
              onPressed: () => _showOverflowMenu(anchorContext),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Segmented tab control (full-width pill)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: _SegmentedPillTabs(
                tabs: tabs,
                selectedIndex: _selectedTab,
                onChanged: (i) => setState(() => _selectedTab = i),
              ),
            ),
            // Tab content
            Expanded(
              child: _selectedTab == 0
                  ? _buildGeneralTab()
                  : _selectedTab == 1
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
      onRefresh: () async {
        // Refresh product data if needed
      },
      child: ListView(
        controller: _scrollController,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
        children: [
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
        if (_productImages.isEmpty)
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
          label: 'Selling Price',
          value: _formatPrice(_product.sellingPriceMinorUnits),
          showDivider: _showMarginRows,
        ),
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
                  suffixStyle: TextStyle(
                    color: AppDesign.textLo,
                    fontSize: 11,
                  ),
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
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppDesign.panel,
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
    // Spec: a two-column row under the totals — Future Quantity (on-hand +
    // open purchase-order outstanding) beside Quantity on hand.
    rows.add(
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Future Quantity',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 11),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _futureQuantityMilliunits == null
                        ? '—'
                        : _product.formatStockBreakdown(
                            _futureQuantityMilliunits!,
                          ),
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    'Quantity on hand',
                    style: TextStyle(color: AppDesign.textLo, fontSize: 11),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _product.formatStockBreakdown(_totalOnHand),
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return _SectionCard(title: 'Quantity in Warehouse', children: rows);
  }

  Widget _buildProfitAndLossTab() {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            CupertinoIcons.chart_bar_square,
            color: AppDesign.textFaint,
            size: 56,
          ),
          const SizedBox(height: 12),
          Text(
            'Profit And Loss',
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 16,
              fontWeight: FontWeight.w600,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Coming soon',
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

  Widget _buildSoldItemsTab() {
    // Spec: a white card titled "Sold Items" with a "Transaction Type"
    // subtitle holding the filter dropdown, then the ledger table.
    return RefreshIndicator(
      onRefresh: () => _loadLedger(refresh: true),
      child: ListView(
        controller: _scrollController,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
        children: [
          Container(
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
                        'Sold Items',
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
          // Horizontally scrollable ledger table
          _isLoadingLedger && _ledger.isEmpty
              ? const SizedBox(
                  height: 200,
                  child: Center(child: CupertinoActivityIndicator()),
                )
              : _ledger.isEmpty
              ? _buildEmptyLedger()
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: _buildLedgerTable(),
                ),
        ],
      ),
    );
  }

  Widget _buildEmptyLedger() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.doc_text, color: AppDesign.textFaint, size: 48),
            const SizedBox(height: 12),
            Text(
              'No transactions yet',
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 15,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Stock movements will appear here',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLedgerTable() {
    const columns = [
      ('No.', 50.0),
      ('Partner', 140.0),
      ('Type', 80.0),
      ('Date', 100.0),
      ('Before', 70.0),
      ('Qty', 70.0),
      ('After', 80.0),
      ('Price', 90.0),
      ('Total', 100.0),
    ];

    return SizedBox(
      width: columns.fold<double>(0.0, (sum, c) => sum + c.$2),
      child: Column(
        children: [
          // Header row
          Container(
            color: AppDesign.panel,
            child: Row(
              children: columns.map((c) {
                return SizedBox(
                  width: c.$2,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 10,
                    ),
                    child: Text(
                      c.$1,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
          // Data rows
          ...List.generate(_ledger.length, (i) {
            final m = _ledger[i];
            final rowColor = i % 2 == 0 ? AppDesign.card : AppDesign.cardSoft;
            return Container(
              color: rowColor,
              child: Column(
                children: [
                  Row(
                    children: columns.map((c) {
                      String value;
                      switch (c.$1) {
                        case 'No.':
                          value = '${i + 1}';
                          break;
                        case 'Partner':
                          value = m.partnerName ??
                              (m.saleId != null
                                  ? 'Walk-in customer'
                                  : (_storeNames[m.storeId] ?? m.storeId));
                          break;
                        case 'Type':
                          value = _kindLabel(m.kind);
                          break;
                        case 'Date':
                          value = m.occurredAt
                              .toIso8601String()
                              .split('T')
                              .first;
                          break;
                        case 'Before':
                          value = _product.formatStockBreakdown(
                            _beforeBalance(i),
                          );
                          break;
                        case 'Qty':
                          value = m.quantityText ??
                              _product.formatStockBreakdown(
                                m.signedDeltaMilliunits,
                              );
                          break;
                        case 'After':
                          value = _product.formatStockBreakdown(
                            _afterBalance(i),
                          );
                          break;
                        case 'Price':
                          value = m.unitPriceMinorUnits != null
                              ? _formatPrice(m.unitPriceMinorUnits!)
                              : '—';
                          break;
                        case 'Total':
                          value = m.lineTotalMinorUnits != null
                              ? _formatPrice(m.lineTotalMinorUnits!)
                              : '—';
                          break;
                        default:
                          value = '';
                      }
                      return SizedBox(
                        width: c.$2,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                          child: Text(
                            value,
                            style: TextStyle(
                              color: AppDesign.textHi,
                              fontSize: 11,
                              fontFamily: AppDesign.fontBody,
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  if (i < _ledger.length - 1)
                    Divider(height: 1, color: AppDesign.stroke),
                ],
              ),
            );
          }),
          // Load more indicator
          if (_hasMoreLedger && !_isLoadingLedger)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Center(child: CupertinoActivityIndicator()),
            ),
        ],
      ),
    );
  }

  String _formatPrice(int minorUnits) {
    return 'Birr ${MoneyUtils.minorUnitsToString(minorUnits)}';
  }
}

// Supporting widgets

class _SegmentedPillTabs extends StatelessWidget {
  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onChanged;

  const _SegmentedPillTabs({
    required this.tabs,
    required this.selectedIndex,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      decoration: BoxDecoration(
        color: AppDesign.tabTrack, // Pale track
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        children: List.generate(tabs.length, (i) {
          final selected = i == selectedIndex;
          return Expanded(
            child: GestureDetector(
              onTap: () => onChanged(i),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                curve: Curves.easeOut,
                margin: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  color: selected ? AppDesign.accent : Colors.transparent,
                  borderRadius: BorderRadius.circular(17),
                ),
                alignment: Alignment.center,
                child: Text(
                  tabs[i],
                  style: TextStyle(
                    color: selected ? Colors.white : AppDesign.textHi,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  final String title;
  final List<Widget> children;

  const _SectionCard({required this.title, required this.children});

  @override
  Widget build(BuildContext context) {
    return Container(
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
                child: valueWidget ??
                    Text(
                      value!,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        fontFamily: AppDesign.fontBody,
                      ),
                      maxLines: 1,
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

  static const _options = ['All', 'Sales', 'Purchases', 'Adjustments'];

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
