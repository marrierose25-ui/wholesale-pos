import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';
import '../purchasing/purchasing_screen.dart';

/// Purchased tab (Purchase History) per the reference UI spec.
///
/// - Date filter chip row (Today / This Week / This Month / Custom) with chip highlight
/// - Search bar with clear (✕) and inline results
/// - Purchase cards with source/date/status, item preview and recorded totals
/// - Infinite scroll (20/page) + pull-to-refresh
/// - Preview separates item lines, payment metadata and actual stock receipts
class PurchasedScreen extends StatefulWidget {
  final PurchaseOrderRepository? purchaseOrderRepository;
  final PurchaseReceiptRepository? purchaseReceiptRepository;
  final DirectPurchaseRepository? directPurchaseRepository;
  final SupplierRepository? supplierRepository;
  final ProductRepository? productRepository;
  final InventoryRepository? inventoryRepository;
  final VoidCallback? onDataChanged;
  final bool embedded;
  final User currentUser;

  const PurchasedScreen({
    super.key,
    this.purchaseOrderRepository,
    this.purchaseReceiptRepository,
    this.directPurchaseRepository,
    this.supplierRepository,
    this.productRepository,
    this.inventoryRepository,
    this.onDataChanged,
    this.embedded = false,
    required this.currentUser,
  });

  @override
  State<PurchasedScreen> createState() => PurchasedScreenState();
}

class PurchasedScreenState extends State<PurchasedScreen> {
  // Date filter state
  DateFilter _selectedDateFilter = DateFilter.thisMonth;
  DateTime? _customStartDate;
  DateTime? _customEndDate;

  // Search state
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  // The purchase stream is merged from two independently paged sources.
  // At most one page per source is retained, avoiding an unbounded history
  // scan and keeping the displayed page bounded.
  final List<PurchaseRecord> _purchases = [];
  bool _isLoading = false;
  bool _hasMore = true;
  static const _pageSize = 20;
  final ScrollController _scrollController = ScrollController();

  List<PurchaseOrder> _orderPage = const [];
  int _orderPageIndex = 0;
  int _orderOffset = 0;
  bool _ordersHaveMore = true;

  List<DirectPurchase> _directPage = const [];
  int _directPageIndex = 0;
  int _directOffset = 0;
  bool _directPurchasesHaveMore = true;

  Map<String, String> _supplierNames = {};
  Map<String, Product> _products = {};
  int _refreshSequence = 0;
  Timer? _searchDebounce;

  @override
  void initState() {
    super.initState();
    _refreshPurchases();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  /// Shell refresh hook. Refreshes the visible purchase page and resets
  /// source offsets after a purchase or receipt is recorded.
  Future<void> refresh({bool silent = false}) =>
      _refreshPurchases(silent: silent);

  void _resetSourcePagination() {
    _orderPage = const [];
    _orderPageIndex = 0;
    _orderOffset = 0;
    _ordersHaveMore = widget.purchaseOrderRepository != null;

    _directPage = const [];
    _directPageIndex = 0;
    _directOffset = 0;
    _directPurchasesHaveMore = widget.directPurchaseRepository != null;
  }

  Future<void> _fetchNextOrderPage(int sequence) async {
    final repository = widget.purchaseOrderRepository;
    if (repository == null) {
      _ordersHaveMore = false;
      _orderPage = const [];
      _orderPageIndex = 0;
      return;
    }
    final rows = await repository.getOrders(
      limit: _pageSize,
      offset: _orderOffset,
    );
    if (!mounted || sequence != _refreshSequence) return;
    _orderOffset += rows.length;
    _orderPage = rows;
    _orderPageIndex = 0;
    _ordersHaveMore = rows.length == _pageSize;
  }

  Future<void> _fetchNextDirectPurchasePage(int sequence) async {
    final repository = widget.directPurchaseRepository;
    if (repository == null) {
      _directPurchasesHaveMore = false;
      _directPage = const [];
      _directPageIndex = 0;
      return;
    }
    final rows = await repository.getPurchases(
      limit: _pageSize,
      offset: _directOffset,
    );
    if (!mounted || sequence != _refreshSequence) return;
    _directOffset += rows.length;
    _directPage = rows;
    _directPageIndex = 0;
    _directPurchasesHaveMore = rows.length == _pageSize;
  }

  Future<void> _ensureNextSourcePages(int sequence) async {
    if (!mounted || sequence != _refreshSequence) return;
    final pending = <Future<void>>[];
    if (_orderPageIndex >= _orderPage.length && _ordersHaveMore) {
      pending.add(_fetchNextOrderPage(sequence));
    }
    if (_directPageIndex >= _directPage.length &&
        _directPurchasesHaveMore) {
      pending.add(_fetchNextDirectPurchasePage(sequence));
    }
    if (pending.isNotEmpty) await Future.wait(pending);
  }

  /// Merge the independently date-ordered purchase streams without fetching
  /// every row first. Repository ordering is aligned with these display dates.
  Future<PurchaseRecord?> _takeNextRecord(int sequence) async {
    await _ensureNextSourcePages(sequence);
    if (!mounted || sequence != _refreshSequence) return null;

    final order = _orderPageIndex < _orderPage.length
        ? _orderPage[_orderPageIndex]
        : null;
    final direct = _directPageIndex < _directPage.length
        ? _directPage[_directPageIndex]
        : null;

    if (order == null && direct == null) return null;
    if (order == null) {
      _directPageIndex++;
      return _directToRecord(direct!);
    }
    if (direct == null) {
      _orderPageIndex++;
      return _orderToRecord(order);
    }

    final orderDate = order.submittedAt ?? order.createdAt;
    final directDate = direct.purchasedAt;
    final byDate = orderDate.compareTo(directDate);
    final takeOrder =
        byDate > 0 || (byDate == 0 && order.id.compareTo(direct.id) <= 0);
    if (takeOrder) {
      _orderPageIndex++;
      return _orderToRecord(order);
    }
    _directPageIndex++;
    return _directToRecord(direct);
  }

  Future<void> _loadPurchases({
    int? sequence,
    bool silent = false,
  }) async {
    final activeSequence = sequence ?? _refreshSequence;
    if (!mounted || _isLoading || !_hasMore) return;
    setState(() => _isLoading = true);

    final added = <PurchaseRecord>[];
    try {
      // Keep scanning source pages until the display page is full or both
      // sources are exhausted. Date/search filters are applied before display.
      while (added.length < _pageSize) {
        final next = await _takeNextRecord(activeSequence);
        if (!mounted || activeSequence != _refreshSequence) return;
        if (next == null) break;
        if (_matchesDateFilter(next.date) && _matchesSearch(next)) {
          added.add(next);
        }
      }

      final moreAvailable =
          _orderPageIndex < _orderPage.length ||
          _directPageIndex < _directPage.length ||
          _ordersHaveMore ||
          _directPurchasesHaveMore;
      if (!mounted || activeSequence != _refreshSequence) return;
      setState(() {
        _purchases.addAll(added);
        _hasMore = moreAvailable;
        _isLoading = false;
      });
    } catch (error) {
      if (!mounted || activeSequence != _refreshSequence) return;
      setState(() => _isLoading = false);
      if (!silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not load purchase history: $error')),
        );
      }
    }
  }

  Future<void> _refreshPurchases({bool silent = false}) async {
    final sequence = ++_refreshSequence;
    _resetSourcePagination();
    if (mounted) {
      setState(() {
        _purchases.clear();
        _hasMore = true;
        _isLoading = true;
      });
    }
    try {
      final results = await Future.wait([
        _loadSupplierNames(),
        _loadProductNames(),
      ]);
      if (!mounted || sequence != _refreshSequence) return;

      _supplierNames = results[0] as Map<String, String>;
      _products = results[1] as Map<String, Product>;

      // Fetch only the first page from each available source on open/refresh.
      await _ensureNextSourcePages(sequence);
      if (!mounted || sequence != _refreshSequence) return;
      setState(() => _isLoading = false);
      await _loadPurchases(sequence: sequence, silent: silent);
    } catch (error) {
      if (!mounted || sequence != _refreshSequence) return;
      setState(() {
        _isLoading = false;
        _hasMore = false;
      });
      if (!silent) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not load purchase history: $error')),
        );
      }
    }
  }

  Future<Map<String, String>> _loadSupplierNames() async {
    final repo = widget.supplierRepository;
    if (repo == null) return {};
    try {
      final suppliers = await repo.getSuppliers();
      return {for (final s in suppliers) s.id: s.name};
    } catch (_) {
      return {};
    }
  }

  Future<Map<String, Product>> _loadProductNames() async {
    final repo = widget.productRepository;
    if (repo == null) return {};
    try {
      final all = await Future.wait([
        repo.getAllActive(),
        repo.getAllInactive(),
      ]);
      final map = <String, Product>{};
      for (final list in all) {
        for (final p in list) {
          map[p.id] = p;
        }
      }
      return map;
    } catch (_) {
      return {};
    }
  }

  PurchaseRecord _directToRecord(DirectPurchase purchase) {
    final items = [
      for (final line in purchase.lines)
        PurchaseItem(
          productId: line.productId,
          productName: line.productName,
          qty: MoneyUtils.milliunitsToString(line.quantityMilliunits),
          receivedQty: MoneyUtils.milliunitsToString(line.quantityMilliunits),
          unitPriceMinorUnits: line.unitCostMinorUnits,
        ),
    ];
    return PurchaseRecord(
      id: purchase.id,
      supplierName: 'Direct purchase',
      storeId: purchase.storeId,
      date: purchase.purchasedAt,
      status: PurchaseStatus.completed,
      isDirectPurchase: true,
      paymentMethod: purchase.paymentMethod.toUpperCase(),
      totalMinorUnits: purchase.totalMinorUnits,
      receivedMinorUnits: purchase.totalMinorUnits,
      receipts: const [],
      items: items,
    );
  }

  PurchaseRecord _orderToRecord(PurchaseOrder order) {
    final items = [
      for (final line in order.lines)
        PurchaseItem(
          productId: line.productId,
          productName: _products[line.productId]?.name ?? line.productId,
          qty: MoneyUtils.milliunitsToString(line.orderedMilliunits),
          receivedQty: MoneyUtils.milliunitsToString(line.receivedMilliunits),
          unitPriceMinorUnits: line.unitCostMinorUnits,
        ),
    ];
    return PurchaseRecord(
      id: order.id,
      supplierName: _supplierNames[order.supplierId] ?? order.supplierId,
      storeId: order.storeId,
      date: order.submittedAt ?? order.createdAt,
      status: switch (order.status) {
        PurchaseOrderStatus.fullyReceived => PurchaseStatus.completed,
        PurchaseOrderStatus.partiallyReceived => PurchaseStatus.partial,
        PurchaseOrderStatus.cancelled => PurchaseStatus.cancelled,
        PurchaseOrderStatus.draft ||
        PurchaseOrderStatus.ordered => PurchaseStatus.pending,
      },
      isDirectPurchase: false,
      paymentMethod: null,
      totalMinorUnits: order.totalMinorUnits,
      receivedMinorUnits: order.receivedMinorUnits,
      receipts: const [], // Fetched lazily only when the order preview opens.
      items: items,
    );
  }

  bool _matchesDateFilter(DateTime date) {
    final now = DateTime.now();
    DateTime dayStart(DateTime d) => DateTime(d.year, d.month, d.day);
    final today = dayStart(now);
    final tomorrow = today.add(const Duration(days: 1));
    final monthStart = DateTime(now.year, now.month, 1);
    final nextMonthStart = DateTime(now.year, now.month + 1, 1);
    return switch (_selectedDateFilter) {
      DateFilter.today =>
        !date.isBefore(today) && date.isBefore(tomorrow),
      DateFilter.thisWeek =>
        !date.isBefore(today.subtract(const Duration(days: 7))) &&
            date.isBefore(tomorrow),
      DateFilter.thisMonth =>
        !date.isBefore(monthStart) && date.isBefore(nextMonthStart),
      DateFilter.custom =>
        _customStartDate != null &&
            _customEndDate != null &&
            !date.isBefore(dayStart(_customStartDate!)) &&
            date.isBefore(dayStart(_customEndDate!).add(const Duration(days: 1))),
    };
  }

  bool _matchesSearch(PurchaseRecord record) {
    if (_searchQuery.isEmpty) return true;
    final q = _searchQuery.toLowerCase();
    if (record.supplierName.toLowerCase().contains(q)) return true;
    return record.items.any((i) => i.productName.toLowerCase().contains(q));
  }

  void _onScroll() {
    if (_scrollController.position.pixels >=
        _scrollController.position.maxScrollExtent - 200) {
      _loadPurchases();
    }
  }

  void _onSearchChanged(String query) {
    setState(() => _searchQuery = query.trim());
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      () => _refreshPurchases(),
    );
  }

  void _clearSearch() {
    _searchController.clear();
    _onSearchChanged('');
  }

  void _showCustomDatePicker() async {
    final start = await showCupertinoModalPopup<DateTime>(
      context: context,
      builder: (_) => _CupertinoDatePickerSheet(
        initialDate: _customStartDate ?? DateTime.now(),
        title: 'Start Date',
      ),
    );
    if (start == null || !mounted) return;

    final end = await showCupertinoModalPopup<DateTime>(
      context: context,
      builder: (_) => _CupertinoDatePickerSheet(
        initialDate: _customEndDate ?? start,
        title: 'End Date',
      ),
    );
    if (end == null || !mounted) return;

    setState(() {
      _customStartDate = start;
      _customEndDate = end;
      _selectedDateFilter = DateFilter.custom;
    });
    _refreshPurchases();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: widget.embedded
          ? null
          : AppBar(
              backgroundColor: const Color(0xFFF1F0F5),
              elevation: 0,
              leading: IconButton(
                icon: Icon(CupertinoIcons.back, color: AppDesign.textHi, size: 24),
                onPressed: () => Navigator.pop(context),
              ),
              title: Text(
                'Purchased',
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 16.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Outfit',
                ),
              ),
              centerTitle: true,
            ),
      body: SafeArea(
        child: Column(
          children: [
            // Date filter chips
            _buildDateFilterChips(),
            // Search bar
            _buildSearchBar(),
            // Purchase list
            Expanded(
              child: RefreshIndicator(
                onRefresh: () => _refreshPurchases(),
                child: LayoutBuilder(
                  builder: (context, constraints) => ListView.builder(
                    controller: _scrollController,
                    // Empty and initial-loading states must remain scrollable
                    // so pull-to-refresh works even before the first purchase.
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
                    itemCount: _purchases.isEmpty
                        ? 1
                        : _purchases.length + (_hasMore ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (_purchases.isEmpty) {
                        return SizedBox(
                          height: constraints.maxHeight,
                          child: Center(
                            child: _isLoading
                                ? const CupertinoActivityIndicator()
                                : _buildEmptyState(),
                          ),
                        );
                      }
                      if (index == _purchases.length) {
                        return const Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(
                            child: CupertinoActivityIndicator(),
                          ),
                        );
                      }
                      return _buildPurchaseCard(_purchases[index]);
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      floatingActionButton: _canOpenPurchasing
          ? FloatingActionButton(
              tooltip: 'New purchase',
              onPressed: _openPurchasing,
              backgroundColor: AppDesign.accent,
              foregroundColor: AppDesign.onBlue,
              child: const Icon(CupertinoIcons.add, size: 24),
            )
          : null,
    );
  }

  bool get _canOpenPurchasing =>
      widget.supplierRepository != null &&
      widget.purchaseOrderRepository != null &&
      widget.purchaseReceiptRepository != null &&
      widget.inventoryRepository != null &&
      widget.productRepository != null;

  Future<void> _openPurchasing() async {
    final suppliers = widget.supplierRepository;
    final orders = widget.purchaseOrderRepository;
    final receipts = widget.purchaseReceiptRepository;
    final inventory = widget.inventoryRepository;
    final products = widget.productRepository;
    if (suppliers == null ||
        orders == null ||
        receipts == null ||
        inventory == null ||
        products == null) {
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PurchasingScreen(
          supplierRepository: suppliers,
          purchaseOrderRepository: orders,
          purchaseReceiptRepository: receipts,
          inventoryRepository: inventory,
          productRepository: products,
          directPurchaseRepository: widget.directPurchaseRepository,
          currentUser: widget.currentUser,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    if (mounted) await _refreshPurchases(silent: true);
  }

  Widget _buildDateFilterChips() {
    final filters = [
      DateFilter.today,
      DateFilter.thisWeek,
      DateFilter.thisMonth,
    ];

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Row(
        children: [
          ...filters.map((filter) {
            final selected = _selectedDateFilter == filter;
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: FilterChip(
                label: Text(
                  filter.label,
                  style: TextStyle(
                    color: selected ? Colors.white : AppDesign.textHi,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    fontFamily: 'Outfit',
                  ),
                ),
                selected: selected,
                onSelected: (_) {
                  setState(() {
                    _selectedDateFilter = filter;
                    _customStartDate = null;
                    _customEndDate = null;
                  });
                  _refreshPurchases();
                },
                backgroundColor: AppDesign.cardSoft,
                selectedColor: const Color(0xFF1F6FD0),
                checkmarkColor: Colors.white,
                side: BorderSide(color: AppDesign.stroke),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            );
          }),
          // Custom date chip
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ActionChip(
              label: Text(
                _selectedDateFilter == DateFilter.custom
                    ? 'Custom: ${_customStartDate != null ? formatAddisDate(_customStartDate!) : 'Start'} – ${_customEndDate != null ? formatAddisDate(_customEndDate!) : 'End'}'
                    : 'Custom',
                style: TextStyle(
                  color: _selectedDateFilter == DateFilter.custom
                      ? Colors.white
                      : AppDesign.textHi,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  fontFamily: 'Outfit',
                ),
              ),
              onPressed: _showCustomDatePicker,
              backgroundColor: _selectedDateFilter == DateFilter.custom
                  ? const Color(0xFF1F6FD0)
                  : AppDesign.cardSoft,
              side: BorderSide(color: AppDesign.stroke),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Container(
        height: 44,
        decoration: BoxDecoration(
          color: AppDesign.cardSoft,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppDesign.stroke),
        ),
        child: TextField(
          controller: _searchController,
          onChanged: _onSearchChanged,
          decoration: InputDecoration(
            hintText: 'Search purchases...',
            hintStyle: TextStyle(
              color: AppDesign.textFaint,
              fontSize: 13,
              fontFamily: 'Outfit',
            ),
            prefixIcon: Icon(
              CupertinoIcons.search,
              color: AppDesign.textFaint,
              size: 20,
            ),
            suffixIcon: _searchQuery.isNotEmpty
                ? GestureDetector(
                    onTap: _clearSearch,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Icon(
                        CupertinoIcons.clear_circled_solid,
                        color: AppDesign.textFaint,
                        size: 20,
                      ),
                    ),
                  )
                : null,
            border: InputBorder.none,
            contentPadding: const EdgeInsets.symmetric(vertical: 12),
          ),
          style: TextStyle(
            color: AppDesign.textHi,
            fontSize: 13,
            fontFamily: 'Outfit',
          ),
        ),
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
            Icon(CupertinoIcons.bag, color: AppDesign.textFaint, size: 48),
            const SizedBox(height: 12),
            Text(
              'No purchases yet',
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 15,
                fontWeight: FontWeight.w600,
                fontFamily: 'Outfit',
              ),
            ),
            const SizedBox(height: 4),
            Text(
              'Purchase records will appear here',
              style: TextStyle(color: AppDesign.textLo, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPurchaseCard(PurchaseRecord purchase) {
    return GestureDetector(
      onTap: () => _showPurchasePreview(purchase),
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppDesign.stroke),
          boxShadow: AppDesign.cardShadow(),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          formatAddisDateTime(purchase.date),
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            fontFamily: 'Outfit',
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          purchase.supplierName,
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                            fontFamily: 'Outfit',
                          ),
                        ),
                      ],
                    ),
                  ),
                  _buildStatusBadge(purchase.status),
                ],
              ),
            ),
            // Expandable items preview
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Column(
                children: purchase.items.take(3).map((item) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            item.productName,
                            style: TextStyle(
                              color: AppDesign.textHi,
                              fontSize: 12,
                              fontFamily: 'Outfit',
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          '${item.qty} × ${_formatPrice(item.unitPriceMinorUnits)}',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 12,
                            fontFamily: 'Outfit',
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ),
            if (purchase.items.length > 3)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  '+${purchase.items.length - 3} more items',
                  style: TextStyle(
                    color: AppDesign.textFaint,
                    fontSize: 11,
                    fontFamily: 'Outfit',
                  ),
                ),
              ),
            Divider(height: 1, color: AppDesign.stroke),
            // Summary footer
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: _buildSummaryItem(
                      'Total',
                      _formatPrice(purchase.totalMinorUnits),
                    ),
                  ),
                  Container(width: 1, height: 24, color: AppDesign.stroke),
                  Expanded(
                    child: _buildSummaryItem(
                      'Received',
                      _formatPrice(purchase.receivedMinorUnits),
                    ),
                  ),
                  Container(width: 1, height: 24, color: AppDesign.stroke),
                  Expanded(
                    child: _buildSummaryItem(
                      'Method',
                      purchase.paymentMethod ?? '—',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusBadge(PurchaseStatus status) {
    Color bgColor;
    Color textColor;
    String label;

    switch (status) {
      case PurchaseStatus.completed:
        bgColor = AppDesign.success.withValues(alpha: 0.15);
        textColor = AppDesign.success;
        label = 'Completed';
        break;
      case PurchaseStatus.pending:
        bgColor = AppDesign.warning.withValues(alpha: 0.15);
        textColor = AppDesign.warning;
        label = 'Pending';
        break;
      case PurchaseStatus.partial:
        bgColor = AppDesign.accent.withValues(alpha: 0.15);
        textColor = AppDesign.accent;
        label = 'Partial';
        break;
      case PurchaseStatus.cancelled:
        bgColor = AppDesign.danger.withValues(alpha: 0.15);
        textColor = AppDesign.danger;
        label = 'Cancelled';
        break;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: textColor,
          fontSize: 10,
          fontWeight: FontWeight.w600,
          fontFamily: 'Outfit',
        ),
      ),
    );
  }

  Widget _buildSummaryItem(String label, String value) {
    return Column(
      children: [
        Text(
          label,
          style: TextStyle(
            color: AppDesign.textFaint,
            fontSize: 10,
            fontWeight: FontWeight.w500,
            fontFamily: 'Outfit',
          ),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: TextStyle(
            color: AppDesign.textHi,
            fontSize: 13,
            fontWeight: FontWeight.w600,
            fontFamily: 'Outfit',
          ),
        ),
      ],
    );
  }

  String _formatPrice(int minorUnits) {
    final major = minorUnits / 100;
    return 'Birr ${major.toStringAsFixed(1)}';
  }

  Future<void> _showPurchasePreview(PurchaseRecord purchase) async {
    var preview = purchase;
    final receiptRepository = widget.purchaseReceiptRepository;
    if (!purchase.isDirectPurchase && receiptRepository != null) {
      try {
        final receipts =
            await receiptRepository.getReceiptsForOrder(purchase.id);
        preview = purchase.withReceipts(receipts);
      } catch (error) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not load purchase receipts: $error')),
        );
        return;
      }
    }
    if (!mounted) return;
    showCupertinoModalPopup(
      context: context,
      builder: (_) => _PurchasePreviewModal(purchase: preview),
    );
  }
}

/// Date filter options for purchase history
enum DateFilter {
  today('Today'),
  thisWeek('This Week'),
  thisMonth('This Month'),
  custom('Custom');

  const DateFilter(this.label);
  final String label;
}

/// Purchase record combining PO, receipt, and direct purchase data
class PurchaseRecord {
  final String id;
  final String supplierName;
  final String storeId;
  final DateTime date;
  final PurchaseStatus status;
  final bool isDirectPurchase;
  final String? paymentMethod;
  final int totalMinorUnits;
  final int receivedMinorUnits;
  final List<PurchaseReceipt> receipts;
  final List<PurchaseItem> items;

  const PurchaseRecord({
    required this.id,
    required this.supplierName,
    required this.storeId,
    required this.date,
    required this.status,
    required this.isDirectPurchase,
    required this.paymentMethod,
    required this.totalMinorUnits,
    required this.receivedMinorUnits,
    required this.receipts,
    required this.items,
  });

  PurchaseRecord withReceipts(List<PurchaseReceipt> value) => PurchaseRecord(
        id: id,
        supplierName: supplierName,
        storeId: storeId,
        date: date,
        status: status,
        isDirectPurchase: isDirectPurchase,
        paymentMethod: paymentMethod,
        totalMinorUnits: totalMinorUnits,
        receivedMinorUnits: receivedMinorUnits,
        receipts: value,
        items: items,
      );
}

/// One purchase line; received quantity is a recorded posting, not an estimate.
class PurchaseItem {
  final String productId;
  final String productName;
  final String qty;
  final String receivedQty;
  final int unitPriceMinorUnits;

  const PurchaseItem({
    required this.productId,
    required this.productName,
    required this.qty,
    required this.receivedQty,
    required this.unitPriceMinorUnits,
  });
}

/// Purchase status
enum PurchaseStatus { completed, pending, partial, cancelled }

/// Custom date picker sheet
class _CupertinoDatePickerSheet extends StatefulWidget {
  final DateTime initialDate;
  final String title;

  const _CupertinoDatePickerSheet({
    required this.initialDate,
    required this.title,
  });

  @override
  State<_CupertinoDatePickerSheet> createState() =>
      _CupertinoDatePickerSheetState();
}

class _CupertinoDatePickerSheetState extends State<_CupertinoDatePickerSheet> {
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

/// Purchase Preview Modal with Details/Items/Journal tabs
class _PurchasePreviewModal extends StatefulWidget {
  final PurchaseRecord purchase;

  const _PurchasePreviewModal({required this.purchase});

  @override
  State<_PurchasePreviewModal> createState() => _PurchasePreviewModalState();
}

class _PurchasePreviewModalState extends State<_PurchasePreviewModal> {
  int _selectedTab = 0;

  @override
  Widget build(BuildContext context) {
    final purchase = widget.purchase;
    return CupertinoPageScaffold(
      navigationBar: CupertinoNavigationBar(
        backgroundColor: const Color(0xFFF1F0F5),
        middle: Text(
          purchase.isDirectPurchase
              ? 'Direct Purchase Details'
              : 'Purchase Order Details',
          style: TextStyle(
            color: AppDesign.textHi,
            fontSize: 16,
            fontWeight: FontWeight.w600,
            fontFamily: 'Outfit',
          ),
        ),
        leading: CupertinoNavigationBarBackButton(
          color: AppDesign.textHi,
          onPressed: () => Navigator.pop(context),
        ),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: _SegmentedTabs(
                tabs: const ['List Item', 'Payments', 'Received'],
                selectedIndex: _selectedTab,
                onChanged: (index) => setState(() => _selectedTab = index),
              ),
            ),
            Expanded(
              child: _selectedTab == 0
                  ? _buildItemsTab()
                  : _selectedTab == 1
                      ? _buildPaymentsTab()
                      : _buildReceivedTab(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildItemsTab() {
    final purchase = widget.purchase;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
      children: [
        _buildDetailCard(purchase.isDirectPurchase ? 'Purchase Info' : 'Order Info', [
          _DetailRow('Reference', purchase.id),
          _DetailRow('Supplier', purchase.isDirectPurchase ? 'Not applicable' : purchase.supplierName),
          _DetailRow('Date', formatAddisDateTime(purchase.date)),
          _DetailRow('Store', purchase.storeId),
          _DetailRow('Status', purchase.status.name.toUpperCase()),
          _DetailRow('Total', _formatPrice(purchase.totalMinorUnits)),
        ]),
        const SizedBox(height: 16),
        _buildDetailCard('Items (${purchase.items.length})', [
          ...purchase.items.asMap().entries.map((entry) {
            final index = entry.key;
            final item = entry.value;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '${index + 1}. ${item.productName}',
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 13,
                            fontFamily: 'Outfit',
                          ),
                        ),
                      ),
                      Text(
                        _formatPrice(item.unitPriceMinorUnits),
                        style: TextStyle(
                          color: AppDesign.textHi,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          fontFamily: 'Outfit',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Ordered: ${item.qty}    Received: ${item.receivedQty}',
                    style: TextStyle(
                      color: AppDesign.textLo,
                      fontSize: 12,
                      fontFamily: 'Outfit',
                    ),
                  ),
                ],
              ),
            );
          }),
        ]),
      ],
    );
  }

  Widget _buildPaymentsTab() {
    final purchase = widget.purchase;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
      children: [
        _buildDetailCard('Payment Information', [
          if (purchase.isDirectPurchase)
            _DetailRow('Recorded method', purchase.paymentMethod ?? 'Not recorded')
          else
            const _DetailRow('Recorded method', 'Not recorded'),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Text(
              purchase.isDirectPurchase
                  ? 'The payment method is recorded on this direct purchase. A paid amount and remaining balance are not separately stored.'
                  : 'This purchase order has no payment-allocation records. Paid amounts and outstanding balances are therefore not displayed.',
              style: TextStyle(
                color: AppDesign.textLo,
                fontSize: 12,
                height: 1.45,
                fontFamily: 'Outfit',
              ),
            ),
          ),
          _DetailRow('Purchase total', _formatPrice(purchase.totalMinorUnits)),
        ]),
      ],
    );
  }

  Widget _buildReceivedTab() {
    final purchase = widget.purchase;
    if (purchase.isDirectPurchase) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
        children: [
          _buildDetailCard('Stock Posting', [
            const _DetailRow('Receipt status', 'Posted with the direct purchase'),
            _DetailRow('Receiving store', purchase.storeId),
            for (final item in purchase.items)
              _DetailRow(item.productName, item.receivedQty),
          ]),
        ],
      );
    }
    if (purchase.receipts.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(CupertinoIcons.cube_box, color: AppDesign.textFaint, size: 48),
              const SizedBox(height: 12),
              Text(
                'No goods receipts posted',
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  fontFamily: 'Outfit',
                ),
              ),
              const SizedBox(height: 5),
              Text(
                'Received quantities will appear here after a receipt is posted.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.textLo, fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
      children: [
        for (final receipt in purchase.receipts) ...[
          _buildDetailCard('Receipt · ${formatAddisDateTime(receipt.receivedAt)}', [
            _DetailRow('Receipt ID', receipt.id),
            _DetailRow('Receiving store', receipt.storeId),
            _DetailRow('Received by', receipt.receivedBy),
            if ((receipt.destinationOverrideReason ?? '').isNotEmpty)
              _DetailRow('Store override', receipt.destinationOverrideReason!),
            if ((receipt.notes ?? '').isNotEmpty)
              _DetailRow('Notes', receipt.notes!),
            for (final line in receipt.lines)
              _DetailRow(
                _productName(line.productId),
                MoneyUtils.milliunitsToString(line.quantityMilliunits),
              ),
          ]),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  String _productName(String productId) {
    for (final item in widget.purchase.items) {
      if (item.productId == productId) return item.productName;
    }
    return productId;
  }

  Widget _buildDetailCard(String title, List<Widget> children) {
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

  String _formatPrice(int minorUnits) {
    final major = minorUnits / 100;
    return 'Birr ${major.toStringAsFixed(1)}';
  }
}

class _SegmentedTabs extends StatelessWidget {
  final List<String> tabs;
  final int selectedIndex;
  final ValueChanged<int> onChanged;

  const _SegmentedTabs({
    required this.tabs,
    required this.selectedIndex,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 40,
      decoration: BoxDecoration(
        color: const Color(0xFFE8E8F0),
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

class _DetailRow extends StatelessWidget {
  final String label;
  final String value;

  const _DetailRow(this.label, this.value);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Row(
        children: [
          Expanded(
            flex: 3,
            child: Text(
              label,
              style: TextStyle(
                color: AppDesign.textLo,
                fontSize: 12,
                fontFamily: 'Outfit',
              ),
            ),
          ),
          Expanded(
            flex: 4,
            child: Text(
              value,
              style: TextStyle(
                color: AppDesign.textHi,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                fontFamily: 'Outfit',
              ),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}
