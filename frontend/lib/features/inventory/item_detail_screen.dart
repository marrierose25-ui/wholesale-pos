import 'dart:async';
import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import 'product_wizard_v2.dart';

/// Inventory Item Detail screen per the reference UI spec.
///
/// Three tabs:
/// - General: Item Detail card (SKU, name, unit, weight, buy/sell price),
///   Description box, Quantity in Warehouse card (per-store + totals)
/// - Sold Items: horizontally scrollable ledger table (No., Partner, Type, Date,
///   Before, Qty, After, Price, Total) with transaction type filter
/// - Profit And Loss: placeholder (not shown in reference recordings)
class ItemDetailScreen extends StatefulWidget {
  final Product product;
  final InventoryRepository repository;
  final StockOperationsRepository? stockOperationsRepository;
  final ProductRepository? productRepository;
  final ProductImageRepository? productImageRepository;
  final User? currentUser;
  final VoidCallback? onDataChanged;

  const ItemDetailScreen({
    super.key,
    required this.product,
    required this.repository,
    this.stockOperationsRepository,
    this.productRepository,
    this.productImageRepository,
    this.currentUser,
    this.onDataChanged,
  });

  @override
  State<ItemDetailScreen> createState() => _ItemDetailScreenState();
}

class _ItemDetailScreenState extends State<ItemDetailScreen> {
  int _selectedTab = 0; // 0 = General, 1 = Profit And Loss, 2 = Sold Items
  String _transactionFilter = 'All';
  bool _isLoadingLedger = false;
  final List<StockMovementEntry> _ledger = [];
  bool _hasMoreLedger = true;
  static const _ledgerPageSize = 20;
  final ScrollController _scrollController = ScrollController();

  // For horizontal scroll
  final ScrollController _horizontalScrollController = ScrollController();

  /// Live copy of the product — refreshed after an edit so the General tab
  /// and the cards below never show the stale constructor value.
  late Product _product;
  List<StoreStock> _storeStocks = const [];
  List<ProductImage> _productImages = const [];
  Map<String, String> _storeNames = {};

  @override
  void initState() {
    super.initState();
    _product = widget.product;
    _loadStoreNames();
    _loadStoreStocks();
    _loadProductImages();
    _loadLedger();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _horizontalScrollController.dispose();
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

  void _showOverflowMenu() {
    showCupertinoModalPopup(
      context: context,
      builder: (_) => CupertinoActionSheet(
        title: Text('Actions', style: TextStyle(color: AppDesign.textHi)),
        actions: [
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(context);
              _showFilterByDate();
            },
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  CupertinoIcons.calendar,
                  color: AppDesign.success,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Text(
                  'Filter By Date',
                  style: TextStyle(color: AppDesign.textHi),
                ),
              ],
            ),
          ),
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(context);
              _openEditWizard();
            },
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(CupertinoIcons.pencil, color: AppDesign.accent, size: 20),
                const SizedBox(width: 12),
                Text('Edit', style: TextStyle(color: AppDesign.textHi)),
              ],
            ),
          ),
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(context);
              _confirmToggleActive();
            },
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _product.isActive
                      ? CupertinoIcons.pause_circle
                      : CupertinoIcons.checkmark_circle,
                  color: _product.isActive ? AppDesign.danger : AppDesign.success,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Text(
                  _product.isActive ? 'Deactivate' : 'Reactivate',
                  style: TextStyle(
                    color: _product.isActive ? AppDesign.danger : AppDesign.success,
                  ),
                ),
              ],
            ),
          ),
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(context);
              // Print not implemented
            },
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(CupertinoIcons.printer, color: AppDesign.textLo, size: 20),
                const SizedBox(width: 12),
                Text('Print', style: TextStyle(color: AppDesign.textHi)),
              ],
            ),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
        ),
      ),
    );
  }

  void _showFilterByDate() {
    // TODO: Implement date range picker
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Filter By Date — not yet implemented'),
        backgroundColor: AppDesign.card,
      ),
    );
  }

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
      existingProduct: widget.product,
      productRepository: productRepository,
      productImageRepository: widget.productImageRepository,
      actorUserId: widget.currentUser?.id,
    );
    if (changed == true) {
      await _refreshAfterEdit();
    }
    widget.onDataChanged?.call();
    if (wizardContext.mounted) Navigator.pop(wizardContext);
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
    final action = wasActive ? 'Deactivate' : 'Reactivate';
    showCupertinoDialog(
      context: context,
      builder: (dialogContext) => CupertinoAlertDialog(
        title: Text('${action} Item', style: TextStyle(color: AppDesign.textHi)),
        content: Text(
          wasActive
              ? 'Deactivate "${_product.name}"? Existing sales and stock history will be preserved.'
              : 'Reactivate "${_product.name}"?',
          style: TextStyle(color: AppDesign.textLo),
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
          ),
          CupertinoDialogAction(
            isDestructiveAction: wasActive,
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
                  SnackBar(content: Text('Item ${wasActive ? 'deactivated' : 'reactivated'} successfully.')),
                );
              } catch (error) {
                if (!mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Could not ${action} item: $error')),
                );
              }
            },
            child: Text(
              action,
              style: TextStyle(color: wasActive ? AppDesign.danger : AppDesign.success),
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
        backgroundColor: const Color(0xFFF1F0F5),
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
            fontFamily: 'Outfit',
          ),
        ),
        centerTitle: true,
        actions: [
          IconButton(
            icon: Icon(
              CupertinoIcons.ellipsis,
              color: AppDesign.textLo,
              size: 22,
            ),
            onPressed: _showOverflowMenu,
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
        _LabelValueRow(label: 'Base Units', value: _product.unit),
        _LabelValueRow(
          label: 'Weight',
          value: (_product.weightText?.trim().isNotEmpty ?? false)
              ? _product.weightText!.trim()
              : '-',
        ),
        _LabelValueRow(
          label: 'Buying Price',
          value: _formatPrice(_product.boughtPriceMinorUnits),
        ),
        _LabelValueRow(
          label: 'Selling Price',
          value: _formatPrice(_product.sellingPriceMinorUnits),
        ),
      ],
    );
  }

  Widget _buildDescriptionBox() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFE3ECF7),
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
              fontFamily: 'Outfit',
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
              fontFamily: 'Outfit',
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
          quantity: MoneyUtils.milliunitsToString(stock.onHandMilliunits),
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
        quantity: MoneyUtils.milliunitsToString(_totalOnHand),
        isTotal: true,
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
              fontFamily: 'Outfit',
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Coming soon',
            style: TextStyle(
              color: AppDesign.textLo,
              fontSize: 13,
              fontFamily: 'Outfit',
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSoldItemsTab() {
    return RefreshIndicator(
      onRefresh: () => _loadLedger(refresh: true),
      child: Column(
        children: [
          // Transaction type filter dropdown
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: _TransactionFilterDropdown(
              selectedValue: _transactionFilter,
              onChanged: (v) {
                setState(() {
                  _transactionFilter = v;
                  _loadLedger(refresh: true);
                });
              },
            ),
          ),
          // Horizontally scrollable ledger table
          Expanded(
            child: _isLoadingLedger && _ledger.isEmpty
                ? const Center(child: CupertinoActivityIndicator())
                : _ledger.isEmpty
                ? _buildEmptyLedger()
                : SingleChildScrollView(
                    controller: _scrollController,
                    scrollDirection: Axis.vertical,
                    child: SingleChildScrollView(
                      controller: _horizontalScrollController,
                      scrollDirection: Axis.horizontal,
                      child: _buildLedgerTable(),
                    ),
                  ),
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
                fontFamily: 'Outfit',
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
            color: const Color(0xFFE3ECF7),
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
                        fontFamily: 'Outfit',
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
                          value = _storeNames[m.storeId] ?? m.storeId;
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
                          value =
                              '${MoneyUtils.milliunitsToString(_beforeBalance(i))} ${_product.unit}';
                          break;
                        case 'Qty':
                          value = MoneyUtils.milliunitsToString(
                            m.signedDeltaMilliunits,
                          );
                          break;
                        case 'After':
                          value =
                              '${MoneyUtils.milliunitsToString(_afterBalance(i))} ${_product.unit}';
                          break;
                        case 'Price':
                          value = '—';
                          break;
                        case 'Total':
                          value = '—';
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
                              fontFamily: 'Outfit',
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
    final major = minorUnits / 100;
    return 'Birr ${major.toStringAsFixed(1)}';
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
        color: const Color(0xFFE8E8F0), // Pale track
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
                  color: selected
                      ? const Color(0xFF1F6FD0)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(17),
                ),
                alignment: Alignment.center,
                child: Text(
                  tabs[i],
                  style: TextStyle(
                    color: selected ? Colors.white : const Color(0xFF1B2B4B),
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'Outfit',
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
        color: Colors.white,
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
                fontFamily: 'Outfit',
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
  final String value;

  const _LabelValueRow({required this.label, required this.value});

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
                    fontFamily: 'Outfit',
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
                child: Text(
                  value,
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    fontFamily: 'Outfit',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ],
        ),
        if (label != 'Selling Price')
          Divider(height: 1, color: AppDesign.stroke),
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
                fontFamily: 'Outfit',
              ),
            ),
          ),
          Text(
            quantity,
            style: TextStyle(
              color: isTotal ? AppDesign.textHi : AppDesign.textLo,
              fontSize: 13,
              fontWeight: isTotal ? FontWeight.w600 : FontWeight.w400,
              fontFamily: 'Outfit',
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
    return Container(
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
              fontFamily: 'Outfit',
            ),
          ),
          GestureDetector(
            onTap: () => _showDropdown(context),
            child: Icon(
              CupertinoIcons.chevron_down,
              color: AppDesign.textLo,
              size: 18,
            ),
          ),
        ],
      ),
    );
  }

  void _showDropdown(BuildContext context) {
    showCupertinoModalPopup(
      context: context,
      builder: (_) => CupertinoActionSheet(
        title: Text(
          'Transaction Type',
          style: TextStyle(color: AppDesign.textHi),
        ),
        actions: _options.map((opt) {
          return CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(context);
              onChanged(opt);
            },
            child: Text(
              opt,
              style: TextStyle(
                color: opt == selectedValue
                    ? AppDesign.accent
                    : AppDesign.textHi,
                fontWeight: opt == selectedValue
                    ? FontWeight.w600
                    : FontWeight.w400,
              ),
            ),
          );
        }).toList(),
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
        ),
      ),
    );
  }
}
