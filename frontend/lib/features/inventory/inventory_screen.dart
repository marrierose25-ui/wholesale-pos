import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/reporting.dart';

import '../../core/shell/refresh.dart';
import '../../core/auth/features.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import 'product_wizard.dart';
import 'item_detail_screen.dart';
import 'stores_screen.dart';
import 'inventory_conflicts_screen.dart';
import 'stock_operations_screen.dart';

import 'package:wholesale_pos_app/core/feedback/feedback.dart';

/// Inventory: search + store select, category
/// pills, numbered table No. | Item (SKU · category) | In stock (per store,
/// amber when low) | Price at the far right edge. Infinite scroll (20 per
/// page); "+ New item" and a ⋮ menu in the top bar.
class InventoryScreen extends StatefulWidget {
  final InventoryRepository repository;
  final User? currentUser;
  final InventoryConflictRepository? conflictRepository;
  final StockOperationsRepository? stockOperationsRepository;
  final ProductRepository? productRepository;
  final ProductImageRepository? productImageRepository;

  /// Optional purchasing repository retained for detail-screen composition.
  final PurchaseOrderRepository? purchaseOrderRepository;

  /// Optional: direct purchases feed the detail screen's cost_profit
  /// "Last purchase price" row.
  final DirectPurchaseRepository? directPurchaseRepository;
  final ReportingRepository? reporting;
  final PickupRepository? pickupRepository;
  final BulkOrderRepository? bulkOrderRepository;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;

  /// Opens the Purchased screen (⋮ item hidden when null).
  final VoidCallback? onOpenPurchased;

  const InventoryScreen({
    super.key,
    required this.repository,
    this.currentUser,
    this.conflictRepository,
    this.stockOperationsRepository,
    this.productRepository,
    this.productImageRepository,
    this.purchaseOrderRepository,
    this.directPurchaseRepository,
    this.reporting,
    this.pickupRepository,
    this.bulkOrderRepository,
    this.onDataChanged,
    this.onOpenPurchased,
  });

  @override
  State<InventoryScreen> createState() => InventoryScreenState();
}

class InventoryScreenState extends State<InventoryScreen>
    with RefreshableTab<InventoryScreen> {
  @override
  void refreshTab() {
    refresh(silent: true);
  }

  /// Null means "All stores".
  String? _storeFilter;

  /// Pagination state - cursor-based
  static const _pageSize = 20;
  String? _nextCursor;
  bool _hasMore = true;
  bool _isLoading = false;
  bool _isLoadingMore = false;
  final List<InventoryItem> _allItems = [];
  List<Store> _stores = [];
  final ScrollController _scrollController = ScrollController();

  /// UI-02: every load takes a ticket; only the newest load may write its
  /// results, so a slow answer for an old filter never overwrites the list
  /// for the filter now on screen.
  int _loadSeq = 0;

  /// Filter / search state
  String _searchQuery = '';
  String? _selectedCategory;
  bool _showInactive = false;
  List<String> _categories = const [];
  InventoryValue? _inventoryValue;
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _loadInitial();
    _loadCategories();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// Public refresh seam used by the shared shell after local writes and sync pulls.
  Future<void> refresh({bool silent = false}) async {
    await _loadInitial(silent: silent, keep: true);
    await _loadCategories();
  }

  /// [keep] leaves the list and how far it was scrolled on the screen while
  /// the same rows are read again.
  Future<void> _loadInitial({bool silent = false, bool keep = false}) async {
    final ticket = ++_loadSeq;
    final wanted = keep && _allItems.length > _pageSize
        ? _allItems.length
        : _pageSize;
    setState(() {
      if (!keep || _allItems.isEmpty) _isLoading = true;
      if (!keep) _allItems.clear();
      _hasMore = true;
      _nextCursor = null;
    });
    try {
      final storesResult = await widget.repository.getStores();
      final loaded = <InventoryItem>[];
      String? cursor;
      bool hasMore = true;
      while (loaded.length < wanted && hasMore) {
        final page = await _fetchPage(cursor: cursor);
        loaded.addAll(_applyClientFilters(page.$1));
        hasMore = page.$2 != null && page.$2 != cursor;
        cursor = page.$2;
        if (page.$1.isEmpty) break;
        if (ticket != _loadSeq) return;
      }
      InventoryValue? value;
      final reporting = widget.reporting;
      if (reporting != null && canSeeCosts(widget.currentUser)) {
        try {
          value = await reporting.inventoryValue(
            storeId: _storeFilter,
            userId: widget.currentUser?.id,
          );
        } catch (_) {
          value = null;
        }
      }
      if (!mounted || ticket != _loadSeq) return;
      setState(() {
        _stores = storesResult;
        _allItems
          ..clear()
          ..addAll(loaded);
        _nextCursor = cursor;
        _hasMore = hasMore;
        _inventoryValue = value;
        _isLoading = false;
      });
    } catch (error) {
      if (!mounted || ticket != _loadSeq) return;
      setState(() => _isLoading = false);
      if (!silent) {
        showResult(
          context,
          ok: false,
          title: 'Could not load inventory',
          detail: friendlyError(error),
        );
      }
    }
  }

  Future<(List<InventoryItem>, String?)> _fetchPage({String? cursor}) async {
    return await widget.repository.getInventoryPage(
      storeId: _storeFilter,
      limit: _pageSize,
      cursor: cursor,
    );
  }

  List<InventoryItem> _applyClientFilters(List<InventoryItem> items) {
    var filtered = items;

    // Active and Inactive are exclusive result sets.
    filtered = filtered
        .where((item) => item.product.isActive != _showInactive)
        .toList();

    // Category filter
    if (_selectedCategory != null && _selectedCategory!.isNotEmpty) {
      filtered = filtered
          .where((item) => (item.product.category?.trim().isNotEmpty ?? false
              ? item.product.category : 'Others') == _selectedCategory)
          .toList();
    }

    // Search query
    if (_searchQuery.isNotEmpty) {
      final query = _searchQuery.toLowerCase();
      filtered = filtered
          .where(
            (item) =>
                item.product.name.toLowerCase().contains(query) ||
                item.product.code.toLowerCase().contains(query),
          )
          .toList();
    }

    // The repository pages alphabetically by name (LOWER(name), id), so the
    // numbered list stays alphabetical across pages.
    return filtered;
  }

  Future<void> _loadMore() async {
    if (_isLoadingMore || !_hasMore || _nextCursor == null) return;
    final ticket = _loadSeq;
    setState(() => _isLoadingMore = true);
    try {
      final added = <InventoryItem>[];
      var cursor = _nextCursor;
      var hasMore = true;
      while (added.length < _pageSize && hasMore) {
        final result = await _fetchPage(cursor: cursor);
        added.addAll(_applyClientFilters(result.$1));
        hasMore = result.$2 != null && result.$2 != cursor;
        cursor = result.$2;
        if (result.$1.isEmpty) break;
      }
      if (!mounted) return;
      if (ticket != _loadSeq) {
        // A new filter started a fresh load meanwhile; drop this page.
        setState(() => _isLoadingMore = false);
        return;
      }
      setState(() {
        _allItems.addAll(added);
        _nextCursor = cursor;
        _hasMore = hasMore;
        _isLoadingMore = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoadingMore = false);
    }
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 200) {
      _loadMore();
    }
  }

  Future<void> _refresh() async {
    _allItems.clear();
    _hasMore = true;
    _nextCursor = null;
    await _loadInitial();
  }

  void _openWizard() async {
    final changed = await ProductWizard.show(
      context,
      repository: widget.repository,
      stores: _stores,
      productRepository: widget.productRepository,
      productImageRepository: widget.productImageRepository,
      stockOperationsRepository: widget.stockOperationsRepository,
      currentUser: widget.currentUser,
    );
    widget.onDataChanged?.call();
    await _refresh();
    await _loadCategories();
    if (changed == true && mounted) {
      await showResult(
        context,
        ok: true,
        title: 'Inventory updated',
      );
    }
  }

  void _openConflicts() async {
    final repository = widget.conflictRepository;
    if (repository == null || !_may('conflicts')) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => InventoryConflictsScreen(
          repository: repository,
          currentUser: widget.currentUser!,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
  }

  void _openStockOperations() async {
    final repo = widget.stockOperationsRepository;
    final user = widget.currentUser;
    if (repo == null || user == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => StockOperationsScreen(
          repository: repo,
          inventoryRepository: widget.repository,
          currentUser: user,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
  }

  void _openStores() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => StoresScreen(
          repository: widget.repository,
          canManagePosDeduction: _may('store_switches'),
          canEditStores: _may('store_edit'),
          currentUserId: widget.currentUser?.id ?? '',
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
  }

  Future<void> _showCategoriesDialog() async {
    // Resolve the full catalogue so categories on unloaded pages appear.
    var products = <Product>[];
    final repo = widget.productRepository;
    if (repo != null) {
      try {
        products = [
          ...await repo.getAllActive(),
          ...await repo.getAllInactive(),
        ];
      } catch (_) {
        products = const [];
      }
    }
    if (products.isEmpty) {
      products = [for (final i in _allItems) i.product];
    }
    final categories = <String>{
      for (final p in products)
        if (p.category?.trim().isNotEmpty ?? false) p.category! else 'Others',
    }.toList()..sort();
    if (!mounted) return;

    await showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          void applyFilter(String? category) {
            Navigator.pop(dialogContext);
            setState(() {
              _selectedCategory = category;
              _nextCursor = null;
              _allItems.clear();
              _hasMore = true;
              _loadInitial();
            });
          }

          Future<void> deleteCategory(String category) async {
            final confirmed = await showDialog<bool>(
              context: dialogContext,
              builder: (confirmContext) => AlertDialog(
                backgroundColor: AppDesign.card,
                title: Text(
                  'Delete "$category"?',
                  style: TextStyle(color: AppDesign.textHi),
                ),
                content: Text(
                  'Products in this category move to "Others". '
                  'Products and stock history are preserved.',
                  style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(confirmContext, false),
                    child: Text(
                      'Cancel',
                      style: TextStyle(color: AppDesign.textLo),
                    ),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(confirmContext, true),
                    child: Text(
                      'Delete',
                      style: TextStyle(color: AppDesign.danger),
                    ),
                  ),
                ],
              ),
            );
            if (confirmed != true || repo == null) return;
            try {
              final now = DateTime.now();
              for (final p in products) {
                if (p.category == category) {
                  await repo.update(
                    Product(
                      id: p.id,
                      name: p.name,
                      code: p.code,
                      category: 'Others',
                      workersPriceMinorUnits: p.workersPriceMinorUnits,
                      weightText: p.weightText,
                      descriptionText: p.descriptionText,
                      unit: p.unit,
                      packUnits: p.packUnits,
                      sellingPriceMinorUnits: p.sellingPriceMinorUnits,
                      discountPriceMinorUnits: p.discountPriceMinorUnits,
                      boughtPriceMinorUnits: p.boughtPriceMinorUnits,
                      avgCostMm: p.avgCostMm,
                      imageData: p.imageData,
                      imageId: p.imageId,
                      isActive: p.isActive,
                      createdAt: p.createdAt,
                      updatedAt: now,
                    ),
                  );
                }
              }
              widget.onDataChanged?.call();
              if (!dialogContext.mounted) return;
              Navigator.pop(dialogContext);
              setState(() {
                _selectedCategory = _selectedCategory == category
                    ? null
                    : _selectedCategory;
                _nextCursor = null;
                _allItems.clear();
                _hasMore = true;
                _loadInitial();
              });
            } catch (error) {
              if (!context.mounted) return;
              showResult(
                context,
                ok: false,
                title: 'Could not delete category',
                detail: friendlyError(error),
              );
            }
          }

          Widget row({
            required String label,
            required bool selected,
            required VoidCallback onTap,
            bool deletable = false,
          }) {
            return Pressable(
              onTap: onTap,
              child: Container(
                width: double.infinity,
                margin: const EdgeInsets.symmetric(vertical: 3),
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 11,
                ),
                decoration: BoxDecoration(
                  color: selected ? AppDesign.selectedFill : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: selected ? AppDesign.price : Colors.transparent,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        label,
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 14,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                    if (deletable && repo != null)
                      InkWell(
                        onTap: () => deleteCategory(label),
                        borderRadius: BorderRadius.circular(8),
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(
                            CupertinoIcons.trash,
                            size: 16,
                            color: AppDesign.danger,
                          ),
                        ),
                      ),
                    if (selected)
                      const Icon(
                        CupertinoIcons.checkmark_circle_fill,
                        size: 18,
                        color: AppDesign.price,
                      ),
                  ],
                ),
              ),
            );
          }

          return AlertDialog(
            scrollable: true,
            backgroundColor: AppDesign.card,
            title: Text(
              'Select Category',
              style: TextStyle(
                color: AppDesign.textHi,
                fontWeight: FontWeight.w700,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  row(
                    label: 'All',
                    selected: _selectedCategory == null,
                    onTap: () => applyFilter(null),
                  ),
                  for (final cat in categories)
                    row(
                      label: cat,
                      selected: _selectedCategory == cat,
                      deletable: cat.toLowerCase() != 'others',
                      onTap: () => applyFilter(cat),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: Text(
                  'Cancel',
                  style: TextStyle(color: AppDesign.textLo),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  void _toggleShowInactive() {
    setState(() {
      _showInactive = !_showInactive;
      _nextCursor = null;
      _allItems.clear();
      _hasMore = true;
      _loadInitial();
    });
  }

  void _setSearch(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted || value.trim() == _searchQuery) return;
      setState(() => _searchQuery = value.trim());
      _refresh();
    });
  }

  void _setCategory(String? category) {
    if (category == _selectedCategory) return;
    setState(() => _selectedCategory = category);
    _refresh();
  }

  Future<void> _loadCategories() async {
    final repo = widget.productRepository;
    var products = <Product>[];
    if (repo != null) {
      try {
        products = await repo.getAllActive();
      } catch (_) {
        products = const [];
      }
    }
    if (products.isEmpty) products = [for (final i in _allItems) i.product];
    final categories = <String>{
      for (final p in products)
        if (p.category?.trim().isNotEmpty ?? false) p.category!,
    }.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    categories
      ..remove('Others')
      ..add('Others');
    if (mounted) setState(() => _categories = categories);
  }

  /// No signed-in person only in old tests.
  bool _may(String action) => widget.currentUser?.mayDo(action) ?? false;

  List<MoreMenuItem> _menuItems() {
    return [
      if (widget.stockOperationsRepository != null &&
          widget.currentUser != null)
        MoreMenuItem(label: 'Stock operations', onTap: _openStockOperations),
      MoreMenuItem(label: 'Stores', onTap: _openStores),
      if (widget.onOpenPurchased != null)
        MoreMenuItem(label: 'Purchased', onTap: widget.onOpenPurchased!),
      if (_may('conflicts') && widget.conflictRepository != null)
        MoreMenuItem(label: 'Inventory conflicts', onTap: _openConflicts),
      MoreMenuItem(label: 'Manage categories', onTap: () => once(this, _showCategoriesDialog)),
      MoreMenuItem(
        label: _showInactive ? 'Show active items' : 'Show inactive items',
        onTap: _toggleShowInactive,
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final mainButton = TopBarPill(
      key: const Key('inventory_new_item'),
      icon: CupertinoIcons.add,
      label: 'New item',
      onTap: _openWizard,
    );
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Inventory',
        showBack: openedOverAPage(context),
        chips: [
          if (_showInactive)
            const StatusChip('Inactive items', tone: StatusTone.amber),
        ],
        actions: [
          if (!isPhone(context) && _may('item_add')) mainButton,
          RefreshButton(onRefresh: refresh),
          MoreMenu(items: _menuItems()),
        ],
      ),
      bottomNavigationBar: _may('item_add')
          ? PhoneActionBar.of(context, [mainButton])
          : null,
      body: AppBackground(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final phone = constraints.maxWidth < 640;
            final side = phone ? 12.0 : 24.0;
            // A small phone with the keyboard open: the search and its results.
            final tight = phone && constraints.maxHeight < 260;
            final storeSelect = KitSelect<String>(
              key: const Key('inventory_store_select'),
              value: _storeFilter ?? '',
              height: 44,
              maxLines: phone ? 1 : null,
              options: [
                const KitOption('', 'All stores'),
                for (final s in _stores) KitOption(s.id, s.name),
              ],
              onChanged: (v) {
                final next = v.isEmpty ? null : v;
                if (next == _storeFilter) return;
                setState(() => _storeFilter = next);
                _refresh();
              },
            );
            final search = SearchBox(
              controller: _searchController,
              hint: phone ? 'Search item or SKU' : 'Search item name or SKU',
              onChanged: _setSearch,
              onClear: () {
                _searchController.clear();
                _setSearch('');
              },
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(side, 12, side, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(flex: phone ? 5 : 1, child: search),
                          SizedBox(width: phone ? 8 : 12),
                          if (phone)
                            Expanded(flex: 4, child: storeSelect)
                          else
                            SizedBox(width: 240, child: storeSelect),
                        ],
                      ),
                      if (_categories.isNotEmpty && !tight) ...[
                        const SizedBox(height: 10),
                        AppPillBar(
                          items: [
                            AppPillItem(
                              'All',
                              count: _selectedCategory == null && !_hasMore
                                  ? _allItems.length
                                  : null,
                            ),
                            for (final c in _categories) AppPillItem(c),
                          ],
                          selectedIndex: _selectedCategory == null
                              ? 0
                              : _categories.indexOf(_selectedCategory!) + 1,
                          onSelect: (i) =>
                              _setCategory(i == 0 ? null : _categories[i - 1]),
                          padding: EdgeInsets.zero,
                        ),
                      ],
                      const SizedBox(height: 8),
                      Text(
                        _summaryLine(),
                        key: const ValueKey('inventory_summary'),
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: _isLoading
                      ? const Center(child: CupertinoActivityIndicator())
                      : RefreshIndicator(
                          onRefresh: () => refreshNow(context, refresh),
                          child: _allItems.isEmpty
                              ? ListView(
                                  physics:
                                      const AlwaysScrollableScrollPhysics(),
                                  children: [
                                    const SizedBox(height: 100),
                                    EmptyState(
                                      _searchQuery.isNotEmpty ||
                                              _selectedCategory != null
                                          ? 'No items match'
                                          : _showInactive
                                          ? 'No inactive items'
                                          : 'No items yet',
                                    ),
                                  ],
                                )
                              : _table(side, phone),
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// "12 items · Stock value 4,500.00" — the value part only with
  /// cost_profit, like every other cost surface.
  String _summaryLine() {
    final count = _hasMore ? '${_allItems.length}+' : '${_allItems.length}';
    final items = '$count item${_allItems.length == 1 && !_hasMore ? '' : 's'}';
    final value = _inventoryValue;
    if (value == null || !canSeeCosts(widget.currentUser)) return items;
    return '$items · Stock value ${formatMoney(value.totalValueMinor)}';
  }

  Widget _table(double side, bool phone) {
    final rows = _allItems.length + (_hasMore ? 1 : 0);
    return ListView.builder(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.fromLTRB(side, 4, side, 28),
      itemCount: rows + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return phone ? const SizedBox.shrink() : _headerRow();
        }
        final index = i - 1;
        if (index == _allItems.length) {
          return const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: CupertinoActivityIndicator()),
          );
        }
        return _row(_allItems[index], index + 1, phone, index == 0 && phone);
      },
    );
  }

  Widget _headerRow() {
    return Container(
      decoration: BoxDecoration(
        color: AppDesign.headerTint,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(AppDesign.cardRadius),
        ),
        border: Border.all(color: AppDesign.cardBorder),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: const Row(
        children: [
          SizedBox(width: 40, child: KitHeadCell('No.')),
          Expanded(flex: 5, child: KitHeadCell('Item')),
          SizedBox(width: 12),
          Expanded(flex: 4, child: KitHeadCell('In stock')),
          SizedBox(width: 12),
          SizedBox(
            width: 150,
            child: KitHeadCell('Price', align: TextAlign.right),
          ),
        ],
      ),
    );
  }

  Widget _row(InventoryItem item, int number, bool phone, bool firstOnPhone) {
    final product = item.product;
    final stock = _storeFilter == null ? null : item.stockFor(_storeFilter!);
    final onHand = _storeFilter == null
        ? item.totalOnHandMilliunits
        : (stock?.onHandMilliunits ?? 0);
    final status = _storeFilter == null
        ? item.aggregateStatus
        : (stock?.status ?? StockStatus.healthy);
    final low = status != StockStatus.healthy;
    final stockColor = low ? AppDesign.amountAmber : AppDesign.textStrong;
    final perStore = _storeFilter == null && item.stocks.length > 1
        ? [
            for (final s in item.stocks)
              '${s.storeName} ${product.formatStockBreakdown(s.onHandMilliunits)}',
          ].join(' · ')
        : null;
    final sub = [
      if (product.code.isNotEmpty) product.code,
      if (product.category?.trim().isNotEmpty ?? false) product.category! else 'Others',
    ].join(' · ');
    final price = Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          formatMoney(product.sellingPriceMinorUnits),
          key: ValueKey('inventory_price_${product.id}'),
          textAlign: TextAlign.right,
          style: AppDesign.data(
            fontSize: 14,
            weight: FontWeight.w700,
            color: AppDesign.amountGreen,
          ),
        ),
        Text(
          'per ${product.unitLabelAt(0)}',
          textAlign: TextAlign.right,
          style: TextStyle(
            color: AppDesign.textMuted,
            fontSize: 11,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      ],
    );
    final stockCell = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          product.formatStockBreakdown(onHand),
          softWrap: true,
          style: TextStyle(
            color: stockColor,
            fontSize: 13,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        if (perStore != null)
          Text(
            perStore,
            softWrap: true,
            style: TextStyle(
              color: AppDesign.textMuted,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
      ],
    );
    final number_ = Text(
      '$number',
      style: TextStyle(
        color: AppDesign.textMuted,
        fontSize: 13,
        fontFamily: AppDesign.fontBody,
      ),
    );
    final name = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (low)
          Semantics(
            label: 'Low stock',
            child: Container(
              width: 8,
              height: 8,
              margin: const EdgeInsets.only(top: 6, right: 6),
              decoration: BoxDecoration(
                color: AppDesign.danger,
                shape: BoxShape.circle,
              ),
            ),
          ),
        Expanded(child: LineItemCell(product.name, sub: sub)),
      ],
    );
    final radius = firstOnPhone
        ? const BorderRadius.vertical(
            top: Radius.circular(AppDesign.cardRadius),
          )
        : BorderRadius.zero;
    return Material(
      color: AppDesign.card,
      borderRadius: radius,
      child: InkWell(
        key: ValueKey('inventory_row_${product.id}'),
        onTap: () => _openItemDetail(product),
        child: Container(
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: AppDesign.cardBorder),
              right: BorderSide(color: AppDesign.cardBorder),
              bottom: BorderSide(color: AppDesign.hairline),
              top: firstOnPhone
                  ? BorderSide(color: AppDesign.cardBorder)
                  : BorderSide.none,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: phone
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 30, child: number_),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [name, const SizedBox(height: 4), stockCell],
                      ),
                    ),
                    const SizedBox(width: 10),
                    price,
                  ],
                )
              : Row(
                  children: [
                    SizedBox(width: 40, child: number_),
                    Expanded(flex: 5, child: name),
                    const SizedBox(width: 12),
                    Expanded(flex: 4, child: stockCell),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 150,
                      child: Align(
                        alignment: Alignment.centerRight,
                        child: price,
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  void _openItemDetail(Product product) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ItemDetailScreen(
          product: product,
          repository: widget.repository,
          stockOperationsRepository: widget.stockOperationsRepository,
          productRepository: widget.productRepository,
          productImageRepository: widget.productImageRepository,
          purchaseOrderRepository: widget.purchaseOrderRepository,
          directPurchaseRepository: widget.directPurchaseRepository,
          reporting: widget.reporting,
          pickupRepository: widget.pickupRepository,
          bulkOrderRepository: widget.bulkOrderRepository,
          currentUser: widget.currentUser,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
    await _loadCategories();
  }
}
