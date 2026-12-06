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
      }
      if (!mounted) return;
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
      if (!mounted) return;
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
    await ProductWizardV2.show(
      context,
      repository: widget.repository,
      stores: _stores,
      productRepository: widget.productRepository,
      productImageRepository: widget.productImageRepository,
    );
    widget.onDataChanged?.call();
    await _refresh();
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

  void _showCategoriesDialog() {
    // Collect unique categories from all items (not just current page)
    final categories = <String>{};
    for (final item in _allItems) {
      if (item.product.category?.isNotEmpty ?? false) {
        categories.add(item.product.category!);
      }
    }
    final sortedCategories = categories.toList()..sort();

    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: AppDesign.card,
        title: Text(
          'Filter by Category',
          style: TextStyle(color: AppDesign.textHi),
        ),
        content: SizedBox(
          width: 300,
          child: ListView.separated(
            shrinkWrap: true,
            itemCount: sortedCategories.length + 1,
            separatorBuilder: (_, _) => const SizedBox(height: 4),
            itemBuilder: (context, i) {
              if (i == 0) {
                return ListTile(
                  title: Text(
                    'All Categories',
                    style: TextStyle(
                      color: _selectedCategory == null
                          ? AppDesign.accent
                          : AppDesign.textHi,
                      fontWeight: _selectedCategory == null
                          ? FontWeight.w600
                          : FontWeight.w400,
                    ),
                  ),
                  trailing: _selectedCategory == null
                      ? Icon(
                          CupertinoIcons.checkmark,
                          color: AppDesign.accent,
                          size: 18,
                        )
                      : null,
                  onTap: () {
                    Navigator.pop(context);
                    setState(() {
                      _selectedCategory = null;
                      _nextCursor = null;
                      _allItems.clear();
                      _hasMore = true;
                      _loadInitial();
                    });
                  },
                );
              }
              final cat = sortedCategories[i - 1];
              return ListTile(
                title: Text(
                  cat,
                  style: TextStyle(
                    color: _selectedCategory == cat
                        ? AppDesign.accent
                        : AppDesign.textHi,
                    fontWeight: _selectedCategory == cat
                        ? FontWeight.w600
                        : FontWeight.w400,
                  ),
                ),
                trailing: _selectedCategory == cat
                    ? Icon(
                        CupertinoIcons.checkmark,
                        color: AppDesign.accent,
                        size: 18,
                      )
                    : null,
                onTap: () {
                  Navigator.pop(context);
                  setState(() {
                    _selectedCategory = cat;
                    _nextCursor = null;
                    _allItems.clear();
                    _hasMore = true;
                    _loadInitial();
                  });
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Cancel', style: TextStyle(color: AppDesign.textLo)),
          ),
        ],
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

    if (widget.stockOperationsRepository != null &&
        widget.currentUser != null) {
      actions.add(
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: IconButton(
            tooltip: 'Stock Operations',
            icon: Icon(
              CupertinoIcons.arrow_branch,
              color: AppDesign.textLo,
              size: 22,
            ),
            onPressed: _openStockOperations,
          ),
        ),
      );
    }

    actions.add(
      Padding(
        padding: const EdgeInsets.only(right: 4),
        child: IconButton(
          tooltip: 'Stores',
          icon: Icon(CupertinoIcons.bag, color: AppDesign.textLo, size: 22),
          onPressed: _openStores,
        ),
      ),
    );

    // Overflow menu with Search, Categories, Active/Inactive toggle
    actions.add(
      PopupMenuButton<String>(
        icon: Icon(CupertinoIcons.ellipsis, color: AppDesign.textLo, size: 22),
        onSelected: (value) {
          switch (value) {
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
          const PopupMenuItem(
            value: 'search',
            child: Row(
              children: [
                Icon(CupertinoIcons.search, size: 18),
                SizedBox(width: 12),
                Text('Search'),
              ],
            ),
          ),
          const PopupMenuItem(
            value: 'categories',
            child: Row(
              children: [
                Icon(CupertinoIcons.tag, size: 18),
                SizedBox(width: 12),
                Text('Categories'),
              ],
            ),
          ),
          PopupMenuItem(
            value: 'toggle_inactive',
            child: Row(
              children: [
                Icon(
                  _showInactive
                      ? CupertinoIcons.eye_fill
                      : CupertinoIcons.eye_slash_fill,
                  size: 18,
                ),
                const SizedBox(width: 12),
                Text(_showInactive ? 'Hide Inactive' : 'Show Inactive'),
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
            // Store filter chips: "All stores" + one per store
            if (_stores.isNotEmpty) ...[
              SizedBox(
                height: 44,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  children: [
                    _buildFilterChip(null, 'All stores'),
                    for (final store in _stores) ...[
                      const SizedBox(width: 8),
                      _buildFilterChip(store.id, store.name),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 6),
            ],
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
        onPressed: _openWizard,
        backgroundColor: AppDesign.accent,
        foregroundColor: AppDesign.onBlue,
        child: const Icon(CupertinoIcons.add, size: 24),
      ),
    );
  }

  Widget _buildFilterChip(String? storeId, String label) {
    final selected = _storeFilter == storeId;
    return Pressable(
      onTap: () {
        if (_storeFilter == storeId) return;
        setState(() => _storeFilter = storeId);
        _refresh();
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppDesign.radiusPill),
          color: selected
              ? AppDesign.accent.withValues(alpha: 0.15)
              : AppDesign.cardSoft,
          border: Border.all(
            color: selected ? AppDesign.accent : AppDesign.stroke,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? AppDesign.accent : AppDesign.textLo,
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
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
              _stores.isEmpty ? 'Create a store first' : 'No stock yet',
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 16,
                fontWeight: FontWeight.w600,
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
    final statusColor = isHealthy ? AppDesign.success : AppDesign.danger;
    final qtyColor = isHealthy ? AppDesign.textLo : AppDesign.danger;
    final statusLabel = switch (status) {
      StockStatus.healthy => 'In stock',
      StockStatus.low => 'Low stock',
      StockStatus.reorder => 'Reorder',
    };

    // Letter tile avatar - first letter of product name
    final firstLetter = product.name.isNotEmpty
        ? product.name[0].toUpperCase()
        : '?';
    final avatarColor = _avatarColorFromName(product.name);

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
                    color: avatarColor,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Center(
                    child: Text(
                      firstLetter,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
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
            // Product info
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
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Text(
                        '${_formatQty(onHand)} ${product.unit}',
                        style: TextStyle(
                          color: qtyColor,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        statusLabel,
                        style: TextStyle(
                          color: statusColor,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            // Store count badge
            if (_storeFilter == null && item.stocks.length > 1)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppDesign.cardSoft,
                  borderRadius: BorderRadius.circular(AppDesign.radiusPill),
                ),
                child: Text(
                  '${item.stocks.length} stores',
                  style: TextStyle(color: AppDesign.textLo, fontSize: 11),
                ),
              ),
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
          currentUser: widget.currentUser,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    widget.onDataChanged?.call();
    await _refresh();
  }

  String _formatQty(int milliunits) {
    if (milliunits % 1000 == 0) {
      return (milliunits / 1000).toStringAsFixed(0);
    }
    return (milliunits / 1000)
        .toStringAsFixed(3)
        .replaceAll(RegExp(r'0+$'), '');
  }

  Color _avatarColorFromName(String name) {
    // Deterministic color from name hash
    final colors = [
      const Color(0xFF4A90E2), // Blue
      const Color(0xFF50C878), // Emerald
      const Color(0xFFE67E22), // Orange
      const Color(0xFF9B59B6), // Purple
      const Color(0xFFE74C3C), // Red
      const Color(0xFF1ABC9C), // Teal
      const Color(0xFFF39C12), // Yellow
      const Color(0xFF34495E), // Dark slate
    ];
    int hash = 0;
    for (final codeUnit in name.codeUnits) {
      hash = (hash * 31 + codeUnit) % colors.length;
    }
    return colors[hash.abs()];
  }
}
