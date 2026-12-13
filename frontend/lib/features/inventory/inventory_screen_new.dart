import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/catalog.dart';

import '../../core/theme/app_design.dart';
import 'product_wizard_v2.dart';
import 'item_detail_screen.dart';
import 'stores_screen.dart';
import 'inventory_conflicts_screen.dart';
import 'stock_operations_screen.dart';

/// The Inventory tab per the reference UI spec:
/// - Letter-tile avatars (44x44) with status dots (green healthy, red low/out)
/// - Infinite scroll (20/page) + pull-to-refresh
/// - Overflow menu (⋮) with Search, Categories dialog, Active/Inactive toggle
/// - + FAB opens two-step Add Item wizard
/// - Tap row opens Item Detail (General / Sold Items / Profit And Loss tabs)
class InventoryScreen extends StatefulWidget {
  final InventoryRepository repository;
  final User? currentUser;
  final InventoryConflictRepository? conflictRepository;
  final StockOperationsRepository? stockOperationsRepository;
  final ProductRepository? productRepository;
  final ProductImageRepository? productImageRepository;

  /// Optional: open purchase orders feed the detail screen's
  /// "Future Quantity" row.
  final PurchaseOrderRepository? purchaseOrderRepository;

  /// Optional: posted receipts and direct purchases feed the detail
  /// screen's average Buying Price row.
  final PurchaseReceiptRepository? purchaseReceiptRepository;
  final DirectPurchaseRepository? directPurchaseRepository;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;

  const InventoryScreen({
    super.key,
    required this.repository,
    this.currentUser,
    this.conflictRepository,
    this.stockOperationsRepository,
    this.productRepository,
    this.productImageRepository,
    this.purchaseOrderRepository,
    this.purchaseReceiptRepository,
    this.directPurchaseRepository,
    this.onDataChanged,
  });

  @override
  State<InventoryScreen> createState() => InventoryScreenState();
}

class InventoryScreenState extends State<InventoryScreen> {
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

  @override
  void initState() {
    super.initState();
    _loadInitial();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// Public refresh seam used by the shared shell after local writes and sync pulls.
  Future<void> refresh({bool silent = false}) => _loadInitial(silent: silent);

  Future<void> _loadInitial({bool silent = false}) async {
    final ticket = ++_loadSeq;
    setState(() {
      _isLoading = true;
      _allItems.clear();
      _hasMore = true;
      _nextCursor = null;
    });
    try {
      final storesResult = await widget.repository.getStores();
      final loaded = <InventoryItem>[];
      String? cursor;
      bool hasMore = true;
      while (loaded.length < _pageSize && hasMore) {
        final page = await _fetchPage(cursor: cursor);
        loaded.addAll(_applyClientFilters(page.$1));
        hasMore = page.$2 != null && page.$2 != cursor;
        cursor = page.$2;
        if (page.$1.isEmpty) break;
        if (ticket != _loadSeq) return;
      }
      if (!mounted || ticket != _loadSeq) return;
      setState(() {
        _stores = storesResult;
        _allItems
          ..clear()
          ..addAll(loaded);
        _nextCursor = cursor;
        _hasMore = hasMore;
        _isLoading = false;
      });
    } catch (error) {
      if (!mounted || ticket != _loadSeq) return;
      setState(() => _isLoading = false);
      if (!silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not load inventory: $error')),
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
          .where((item) => item.product.category == _selectedCategory)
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

    // Keep the repository's stable SKU-descending order across pages.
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
    final changed = await ProductWizardV2.show(
      context,
      repository: widget.repository,
      stores: _stores,
      productRepository: widget.productRepository,
      productImageRepository: widget.productImageRepository,
      stockOperationsRepository: widget.stockOperationsRepository,
    );
    widget.onDataChanged?.call();
    await _refresh();
    if (changed == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Inventory updated!')),
      );
    }
  }

  void _openConflicts() async {
    final repository = widget.conflictRepository;
    if (repository == null || widget.currentUser?.role != 'OWNER') return;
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
          canManagePosDeduction: widget.currentUser?.role == 'OWNER',
          currentUserId: widget.currentUser?.id ?? '',
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
  }

  void _showSearchDialog() {
    final controller = TextEditingController(text: _searchQuery);
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text('Search', style: TextStyle(color: AppDesign.textHi)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: TextStyle(color: AppDesign.textHi),
          decoration: InputDecoration(
            hintText: 'Product name, code, or SKU',
            hintStyle: TextStyle(color: AppDesign.textFaint),
          ),
          onSubmitted: (v) {
            Navigator.pop(context);
            setState(() {
              _searchQuery = v.trim();
              _nextCursor = null;
              _allItems.clear();
              _hasMore = true;
              _loadInitial();
            });
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              setState(() {
                _searchQuery = controller.text.trim();
                _nextCursor = null;
                _allItems.clear();
                _hasMore = true;
                _loadInitial();
              });
            },
            child: Text('Search', style: TextStyle(color: AppDesign.accent)),
          ),
          if (_searchQuery.isNotEmpty)
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                setState(() {
                  _searchQuery = '';
                  _nextCursor = null;
                  _allItems.clear();
                  _hasMore = true;
                  _loadInitial();
                });
              },
              child: Text('Clear', style: TextStyle(color: AppDesign.danger)),
            ),
        ],
      ),
    );
  }

  /// Spec "Select Category" dialog: All + every category in the catalogue
  /// (not just the loaded page), selected row highlighted, per-category
  /// delete via the trash icon.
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
        if (p.category?.isNotEmpty ?? false) p.category!,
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
                  'Products in this category become uncategorized. '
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
                      category: null,
                      weightText: p.weightText,
                      descriptionText: p.descriptionText,
                      unit: p.unit,
                      packUnits: p.packUnits,
                      sellingPriceMinorUnits: p.sellingPriceMinorUnits,
                      boughtPriceMinorUnits: p.boughtPriceMinorUnits,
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
                _selectedCategory =
                    _selectedCategory == category ? null : _selectedCategory;
                _nextCursor = null;
                _allItems.clear();
                _hasMore = true;
                _loadInitial();
              });
            } catch (error) {
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Could not delete category: $error')),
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
                  color: selected
                      ? AppDesign.selectedFill
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: selected
                        ? AppDesign.price
                        : Colors.transparent,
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
                      deletable: true,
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

  /// Spec overflow order: Search, Inactive/Active toggle, Categories.
  /// (Print and Bulk Upload appear in the reference but were never shown
  /// working, so no dead menu items are added.)
  Widget _buildAppBarActions() {
    final actions = <Widget>[];

    if (widget.currentUser?.role == 'OWNER' &&
        widget.conflictRepository != null) {
      actions.add(
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: IconButton(
            tooltip: 'Inventory Conflicts',
            icon: Icon(
              CupertinoIcons.exclamationmark_triangle,
              color: AppDesign.warning,
              size: 22,
            ),
            onPressed: _openConflicts,
          ),
        ),
      );
    }

    // Overflow menu: navigation destinations first, then view filters.
    actions.add(
      PopupMenuButton<String>(
        icon: Icon(CupertinoIcons.ellipsis, color: AppDesign.textLo, size: 22),
        onSelected: (value) {
          switch (value) {
            case 'stock_operations':
              _openStockOperations();
              break;
            case 'stores':
              _openStores();
              break;
            case 'search':
              _showSearchDialog();
              break;
            case 'categories':
              _showCategoriesDialog();
              break;
            case 'toggle_inactive':
              _toggleShowInactive();
              break;
          }
        },
        itemBuilder: (_) => [
          if (widget.stockOperationsRepository != null &&
              widget.currentUser != null)
            PopupMenuItem(
              value: 'stock_operations',
              child: Row(
                children: [
                  Icon(
                    CupertinoIcons.arrow_branch,
                    size: 18,
                    color: AppDesign.textLo,
                  ),
                  SizedBox(width: 12),
                  Text('Stock operations'),
                ],
              ),
            ),
          PopupMenuItem(
            value: 'stores',
            child: Row(
              children: [
                Icon(CupertinoIcons.bag, size: 18, color: AppDesign.textLo),
                SizedBox(width: 12),
                Text('Manage stores'),
              ],
            ),
          ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: 'search',
            child: Row(
              children: [
                Icon(CupertinoIcons.search, size: 18, color: AppDesign.link),
                SizedBox(width: 12),
                Text('Search'),
              ],
            ),
          ),
          PopupMenuItem(
            value: 'toggle_inactive',
            child: Row(
              children: [
                Icon(
                  _showInactive
                      ? CupertinoIcons.checkmark_circle_fill
                      : CupertinoIcons.nosign,
                  size: 18,
                  color: _showInactive
                      ? AppDesign.price
                      : AppDesign.danger,
                ),
                const SizedBox(width: 12),
                Text(_showInactive ? 'Active' : 'Inactive'),
              ],
            ),
          ),
          const PopupMenuItem(
            value: 'categories',
            child: Row(
              children: [
                Icon(CupertinoIcons.tag, size: 18, color: Color(0xFF2A9D8F)),
                SizedBox(width: 12),
                Text('Categories'),
              ],
            ),
          ),
        ],
      ),
    );

    return Row(children: actions);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header with title and actions
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Inventory',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.4,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Stock on hand by store',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  _buildAppBarActions(),
                ],
              ),
            ),
            // Compact store selector: one field instead of a chip strip, so
            // the header stays slim no matter how many stores exist.
            if (_stores.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: AppDropdownField<String?>(
                  value: _storeFilter,
                  hint: 'All stores',
                  dense: true,
                  prefixIcon: CupertinoIcons.bag,
                  options: [
                    const AnchoredOption(value: null, title: 'All stores'),
                    for (final store in _stores)
                      AnchoredOption(value: store.id, title: store.name),
                  ],
                  onChanged: (v) {
                    if (v == _storeFilter) return;
                    setState(() => _storeFilter = v);
                    _refresh();
                  },
                ),
              ),
            // Active filter indicator
            if (_showInactive ||
                _selectedCategory != null ||
                _searchQuery.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    if (_showInactive)
                      _buildActiveFilterChip(
                        'Showing Inactive',
                        () => _toggleShowInactive(),
                      ),
                    if (_selectedCategory != null)
                      _buildActiveFilterChip(
                        'Category: $_selectedCategory',
                        () => setState(() {
                          _selectedCategory = null;
                          _nextCursor = null;
                          _allItems.clear();
                          _hasMore = true;
                          _loadInitial();
                        }),
                      ),
                    if (_searchQuery.isNotEmpty)
                      _buildActiveFilterChip(
                        'Search: "$_searchQuery"',
                        () => setState(() {
                          _searchQuery = '';
                          _nextCursor = null;
                          _allItems.clear();
                          _hasMore = true;
                          _loadInitial();
                        }),
                      ),
                  ],
                ),
              ),
            if ((_showInactive ||
                _selectedCategory != null ||
                _searchQuery.isNotEmpty))
              const SizedBox(height: 8),
            // List
            Expanded(
              child: _isLoading
                  ? const Center(child: CupertinoActivityIndicator())
                  : RefreshIndicator(
                      onRefresh: _refresh,
                      child: _allItems.isEmpty
                          ? _buildEmptyState()
                          : ListView.separated(
                              controller: _scrollController,
                              padding: const EdgeInsets.fromLTRB(
                                20,
                                8,
                                20,
                                100,
                              ),
                              itemCount: _allItems.length + (_hasMore ? 1 : 0),
                              separatorBuilder: (_, _) =>
                                  const SizedBox(height: 10),
                              itemBuilder: (context, i) {
                                if (i == _allItems.length) {
                                  return const Padding(
                                    padding: EdgeInsets.all(16),
                                    child: Center(
                                      child: CupertinoActivityIndicator(),
                                    ),
                                  );
                                }
                                return _buildProductCard(context, _allItems[i]);
                              },
                            ),
                    ),
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        // Unique hero tag: the shell keeps every tab alive in one route, so
        // two default FAB tags crash hero transitions.
        heroTag: 'inventory-add-fab',
        onPressed: _openWizard,
        backgroundColor: AppDesign.primary,
        foregroundColor: AppDesign.onPrimary,
        child: const Icon(CupertinoIcons.add, size: 24),
      ),
    );
  }

  Widget _buildActiveFilterChip(String label, VoidCallback onClear) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: AppDesign.accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppDesign.radiusPill),
        border: Border.all(color: AppDesign.accent.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              color: AppDesign.accent,
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(width: 6),
          InkWell(
            onTap: onClear,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Icon(
                CupertinoIcons.xmark_circle_fill,
                size: 14,
                color: AppDesign.accent,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconChip(icon: CupertinoIcons.cube_box, size: 56),
            const SizedBox(height: 12),
            Text(
              _stores.isEmpty ? 'Create a store first' : 'No Inventory Found',
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 16,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _stores.isEmpty
                  ? 'Inventory lives in stores — add one, then create your first product.'
                  : 'Tap + to add a product and its opening stock.',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppDesign.textLo, fontSize: 13),
            ),
            if (_stores.isEmpty) ...[
              const SizedBox(height: 14),
              GlowButton(
                label: 'Manage stores',
                height: 44,
                expanded: false,
                onPressed: _openStores,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProductCard(BuildContext context, InventoryItem item) {
    final product = item.product;
    final stock = _storeFilter == null ? null : item.stockFor(_storeFilter!);
    final onHand = _storeFilter == null
        ? item.totalOnHandMilliunits
        : (stock?.onHandMilliunits ?? 0);
    final status = _storeFilter == null
        ? item.aggregateStatus
        : (stock?.status ?? StockStatus.healthy);

    final isHealthy = status == StockStatus.healthy;
    // Spec: green dot = healthy stock; red = out of stock or at/below the
    // reorder quantity. Both `low` and `reorder` read as red on the card.
    final statusColor = isHealthy ? AppDesign.success : AppDesign.danger;
    final qtyColor = isHealthy ? AppDesign.textLo : AppDesign.danger;

    // Letter tile avatar - first character of product name (spec: pale
    // blue-grey tile, bold centered letter).
    final firstLetter = product.name.isNotEmpty
        ? product.name[0].toUpperCase()
        : '?';

    return Pressable(
      onTap: () => _openItemDetail(product),
      child: Container(
        height: 88,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.circular(13), // 12-14px per spec
          border: Border.all(color: AppDesign.stroke),
          boxShadow: AppDesign.cardShadow(),
        ),
        child: Row(
          children: [
            // Letter tile avatar (44x44) with status dot
            Stack(
              clipBehavior: Clip.none,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: AppDesign.tileFill,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Center(
                    child: Text(
                      firstLetter,
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: statusColor,
                      border: Border.all(color: AppDesign.card, width: 2),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(width: 14),
            // Product info: name, qty + unit, SKU in blue (spec layout)
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(
                    product.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          product.formatStockBreakdown(onHand),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: qtyColor,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ),
                      if (product.code.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            product.code,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: AppDesign.link,
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            // Selling price, green semibold (spec: right-aligned). A long
            // price shrinks to fit a phone row instead of pushing past it.
            const SizedBox(width: 8),
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  _formatListPrice(product.sellingPriceMinorUnits),
                  style: TextStyle(
                    color: AppDesign.price,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
            ),
            // Store count badge (multi-store capability, kept subtle)
            if (_storeFilter == null && item.stocks.length > 1) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppDesign.cardSoft,
                  borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                ),
                child: Text(
                  '${item.stocks.length}',
                  style: TextStyle(color: AppDesign.textLo, fontSize: 11),
                ),
              ),
            ],
          ],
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
          purchaseReceiptRepository: widget.purchaseReceiptRepository,
          directPurchaseRepository: widget.directPurchaseRepository,
          currentUser: widget.currentUser,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
  }

  /// List price per spec: `Birr. 5800` — period after "Birr", thousands
  /// separators, decimals only when the amount has a fraction.
  String _formatListPrice(int minorUnits) {
    final major = minorUnits / 100;
    final isWhole = major == major.roundToDouble();
    final digits = isWhole
        ? major.round().toString()
        : major.toStringAsFixed(2);
    final parts = digits.split('.');
    final grouped = parts[0].replaceAllMapped(
      RegExp(r'\B(?=(\d{3})+(?!\d))'),
      (_) => ',',
    );
    return 'Birr. $grouped${parts.length > 1 ? '.${parts[1]}' : ''}';
  }
}
