import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';
import '../purchasing/new_purchase_screen.dart';

/// Purchased tab (Purchase History) per the reference UI spec.
///
/// - Date filter chip row (Today / This Week / This Month / Custom) with chip highlight
/// - Search bar with clear (✕) and inline results
/// - Purchase cards with date/status, item preview and recorded totals
/// - Infinite scroll (20/page) + pull-to-refresh
/// - Preview shows the item lines and the payment method
///
/// Owner decision 2026-12-13: the shop buys through direct purchases only,
/// so this screen lists direct purchases (no supplier orders or receipts).
class PurchasedScreen extends StatefulWidget {
  final DirectPurchaseRepository? directPurchaseRepository;
  final ProductRepository? productRepository;
  final InventoryRepository? inventoryRepository;
  final VoidCallback? onDataChanged;
  final bool embedded;
  final User currentUser;

  const PurchasedScreen({
    super.key,
    this.directPurchaseRepository,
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

  // Direct purchases are paged from the repository; at most one source page
  // is retained, keeping the displayed page bounded.
  final List<PurchaseRecord> _purchases = [];
  bool _isLoading = false;
  bool _hasMore = true;
  static const _pageSize = 20;
  final ScrollController _scrollController = ScrollController();

  List<DirectPurchase> _directPage = const [];
  int _directPageIndex = 0;
  int _directOffset = 0;
  bool _directPurchasesHaveMore = true;

  final Set<String> _expandedPurchases = {};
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
  /// source offsets after a purchase is recorded.
  Future<void> refresh({bool silent = false}) =>
      _refreshPurchases(silent: silent);

  void _resetSourcePagination() {
    _directPage = const [];
    _directPageIndex = 0;
    _directOffset = 0;
    _directPurchasesHaveMore = widget.directPurchaseRepository != null;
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
    if (_directPageIndex >= _directPage.length && _directPurchasesHaveMore) {
      await _fetchNextDirectPurchasePage(sequence);
    }
  }

  /// Next direct purchase in repository (newest first) order.
  Future<PurchaseRecord?> _takeNextRecord(int sequence) async {
    await _ensureNextSourcePages(sequence);
    if (!mounted || sequence != _refreshSequence) return null;
    if (_directPageIndex >= _directPage.length) return null;
    return _directToRecord(_directPage[_directPageIndex++]);
  }

  Future<void> _loadPurchases({int? sequence, bool silent = false}) async {
    final activeSequence = sequence ?? _refreshSequence;
    if (!mounted || _isLoading || !_hasMore) return;
    setState(() => _isLoading = true);

    final added = <PurchaseRecord>[];
    try {
      // Keep scanning source pages until the display page is full or the
      // source is exhausted. Date/search filters are applied before display.
      while (added.length < _pageSize) {
        final next = await _takeNextRecord(activeSequence);
        if (!mounted || activeSequence != _refreshSequence) return;
        if (next == null) break;
        if (_matchesDateFilter(next.date) && _matchesSearch(next)) {
          added.add(next);
        }
      }

      final moreAvailable =
          _directPageIndex < _directPage.length || _directPurchasesHaveMore;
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
      // Fetch only the first page on open/refresh.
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

  PurchaseRecord _directToRecord(DirectPurchase purchase) {
    final items = [
      for (final line in purchase.lines)
        PurchaseItem(
          productId: line.productId,
          productName: line.productName,
          qty: MoneyUtils.milliunitsToString(line.quantityMilliunits),
          unit: line.unit,
          unitPriceMinorUnits: line.unitCostMinorUnits,
          lineTotalMinorUnits: line.lineTotalMinorUnits,
        ),
    ];
    final date = purchase.purchasedAt;
    return PurchaseRecord(
      id: purchase.id,
      reference:
          'DP-${purchase.id.substring(0, purchase.id.length < 8 ? purchase.id.length : 8).toUpperCase()}',
      title: 'Direct purchase',
      storeId: purchase.storeId,
      date: date,
      status: PurchaseStatus.completed,
      paymentMethod: purchase.paymentMethod.toUpperCase(),
      totalMinorUnits: purchase.totalMinorUnits,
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
      DateFilter.today => !date.isBefore(today) && date.isBefore(tomorrow),
      DateFilter.thisWeek =>
        !date.isBefore(today.subtract(const Duration(days: 7))) &&
            date.isBefore(tomorrow),
      DateFilter.thisMonth =>
        !date.isBefore(monthStart) && date.isBefore(nextMonthStart),
      DateFilter.custom =>
        _customStartDate != null &&
            _customEndDate != null &&
            !date.isBefore(dayStart(_customStartDate!)) &&
            date.isBefore(
              dayStart(_customEndDate!).add(const Duration(days: 1)),
            ),
    };
  }

  bool _matchesSearch(PurchaseRecord record) {
    if (_searchQuery.isEmpty) return true;
    final q = _searchQuery.toLowerCase();
    if (record.title.toLowerCase().contains(q)) return true;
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
              backgroundColor: AppDesign.appBar,
              elevation: 0,
              leading: IconButton(
                icon: Icon(
                  CupertinoIcons.back,
                  color: AppDesign.textHi,
                  size: 24,
                ),
                onPressed: () => Navigator.pop(context),
              ),
              title: Text(
                'Purchased',
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 16.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
              centerTitle: true,
            ),
      body: SafeArea(
        child: Column(
          children: [
            // Date filter chip row
            _buildDateChipRow(),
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
                          child: Center(child: CupertinoActivityIndicator()),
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
              // Unique hero tag: sibling tabs share one route subtree.
              heroTag: 'purchased-new-fab',
              onPressed: _openNewPurchase,
              backgroundColor: AppDesign.primary,
              foregroundColor: AppDesign.onPrimary,
              child: const Icon(CupertinoIcons.add, size: 24),
            )
          : null,
    );
  }

  /// The "+" button opens the single-screen New Purchase form — the
  /// reference flow. It needs the catalogue, the stores and the direct
  /// purchase write boundary; without them the FAB stays hidden.
  bool get _canOpenPurchasing =>
      widget.directPurchaseRepository != null &&
      widget.inventoryRepository != null &&
      widget.productRepository != null;

  Future<void> _openNewPurchase() async {
    final direct = widget.directPurchaseRepository;
    final inventory = widget.inventoryRepository;
    final products = widget.productRepository;
    if (direct == null || inventory == null || products == null) return;
    final posted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => NewPurchaseScreen(
          productRepository: products,
          inventoryRepository: inventory,
          repository: direct,
          userId: widget.currentUser.id,
          onDataChanged: widget.onDataChanged,
        ),
      ),
    );
    if (!mounted) return;
    await _refreshPurchases(silent: true);
    if (posted == true && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Purchase recorded.')));
    }
  }

  /// Mint-green date filter chip next to the screen title, per the reference
  /// Purchased screen. Tapping opens a sheet with the preset ranges and a
  /// custom range picker.
  Widget _buildDateChipRow() {
    final label = switch (_selectedDateFilter) {
      DateFilter.today => 'Today',
      DateFilter.thisWeek => 'This Week',
      DateFilter.thisMonth => 'This Month',
      DateFilter.custom =>
        _customStartDate != null && _customEndDate != null
            ? '${formatAddisDate(_customStartDate!)} – ${formatAddisDate(_customEndDate!)}'
            : 'Custom',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          Builder(
            builder: (anchorContext) => GestureDetector(
              onTap: () => _showDateFilterSheet(anchorContext),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                decoration: BoxDecoration(
                  color: AppDesign.chipFill,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: AppDesign.chipEdge),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      CupertinoIcons.calendar,
                      size: 14,
                      color: AppDesign.chipText,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      label,
                      style: TextStyle(
                        color: AppDesign.chipText,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      CupertinoIcons.chevron_down,
                      size: 11,
                      color: AppDesign.chipText,
                    ),
                  ],
                ),
              ),
            ),
          ),
          const Spacer(),
          PopupMenuButton<String>(
            tooltip: 'More',
            icon: Icon(
              CupertinoIcons.ellipsis,
              color: AppDesign.textHi,
              size: 20,
            ),
            onSelected: (value) {
              if (value == 'refresh') _refreshPurchases();
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'refresh', child: Text('Refresh')),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _showDateFilterSheet(BuildContext anchorContext) async {
    final picked = await showAnchoredPanel<DateFilter>(
      context: anchorContext,
      panelBuilder: (panelContext, close) => AnchoredOptionsPanel<DateFilter>(
        options: [
          for (final (label, filter) in [
            ('Today', DateFilter.today),
            ('This Week', DateFilter.thisWeek),
            ('This Month', DateFilter.thisMonth),
            ('Custom', DateFilter.custom),
          ])
            AnchoredOption(
              value: filter,
              title: label,
              selected: _selectedDateFilter == filter,
            ),
        ],
        close: close,
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == DateFilter.custom) {
      _showCustomDatePicker();
      return;
    }
    setState(() {
      _selectedDateFilter = picked;
      _customStartDate = null;
      _customEndDate = null;
    });
    _refreshPurchases();
  }

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Container(
        height: 44,
        decoration: BoxDecoration(
          color: AppDesign.cardSoft,
          borderRadius: BorderRadius.circular(22),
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
              fontFamily: AppDesign.fontBody,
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
            fontFamily: AppDesign.fontBody,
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
                fontFamily: AppDesign.fontBody,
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

  /// Purchase card per the reference spec: blue-grey card with a deeper
  /// header band (title, reference on the right), the purchase date, a compact item summary with a `more`/`less` expander, and a
  /// big green total footer.
  Widget _buildPurchaseCard(PurchaseRecord purchase) {
    final expanded = _expandedPurchases.contains(purchase.id);
    final previewItems = purchase.items.take(2).toList();
    return GestureDetector(
      onTap: () => _showPurchasePreview(purchase),
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        decoration: BoxDecoration(
          color: AppDesign.purchaseCard,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppDesign.purchaseCardEdge),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header band
            Container(
              width: double.infinity,
              color: AppDesign.purchaseCardHeader,
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          purchase.title,
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            fontFamily: AppDesign.fontBody,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  Text(
                    purchase.reference,
                    style: TextStyle(
                      color: AppDesign.accent,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                ],
              ),
            ),
            // Purchase date
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
              child: Text(
                _formatCardDate(purchase.date),
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ),
            // Item summary: names left, quantities middle, prices right
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 5,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final item in previewItems)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Text(
                              item.productName,
                              style: TextStyle(
                                color: AppDesign.textHi,
                                fontSize: 11.5,
                                fontFamily: AppDesign.fontBody,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        if (purchase.items.isEmpty)
                          Text(
                            '—',
                            style: TextStyle(
                              color: AppDesign.textOnPale,
                              fontSize: 11.5,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                      ],
                    ),
                  ),
                  Expanded(
                    flex: 3,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        for (final item in previewItems)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Text(
                              '${item.qty}${item.unit.isEmpty ? '' : ' ${item.unit}'}',
                              style: TextStyle(
                                color: AppDesign.textHi,
                                fontSize: 11.5,
                                fontFamily: AppDesign.fontBody,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 4,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        for (var i = 0; i < previewItems.length; i++) ...[
                          if (i > 0)
                            Container(
                              width: 1,
                              height: 10,
                              color: AppDesign.paleLine,
                              margin: const EdgeInsets.symmetric(vertical: 2),
                            ),
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 1.5),
                            child: Text(
                              _formatPriceCompact(
                                previewItems[i].unitPriceMinorUnits,
                              ),
                              style: TextStyle(
                                color: AppDesign.textHi,
                                fontSize: 11.5,
                                fontFamily: AppDesign.fontBody,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
            // Expanded item lines + more/less toggle
            if (expanded && purchase.items.length > 2)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
                child: Column(
                  children: [
                    for (final item in purchase.items.skip(2))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                item.productName,
                                style: TextStyle(
                                  color: AppDesign.textHi,
                                  fontSize: 11.5,
                                  fontFamily: AppDesign.fontBody,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '${item.qty}${item.unit.isEmpty ? '' : ' ${item.unit}'}',
                              style: TextStyle(
                                color: AppDesign.textOnPale,
                                fontSize: 11.5,
                                fontFamily: AppDesign.fontBody,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Text(
                              _formatPriceCompact(item.unitPriceMinorUnits),
                              style: TextStyle(
                                color: AppDesign.textHi,
                                fontSize: 11.5,
                                fontFamily: AppDesign.fontBody,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            if (purchase.items.length > 2)
              Align(
                alignment: Alignment.centerLeft,
                child: GestureDetector(
                  onTap: () => setState(() {
                    expanded
                        ? _expandedPurchases.remove(purchase.id)
                        : _expandedPurchases.add(purchase.id);
                  }),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 18,
                          height: 18,
                          decoration: const BoxDecoration(
                            color: AppDesign.primary,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            expanded
                                ? CupertinoIcons.chevron_up
                                : CupertinoIcons.chevron_down,
                            size: 11,
                            color: AppDesign.onPrimary,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          expanded ? 'less' : 'more',
                          style: TextStyle(
                            color: AppDesign.primary,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            // Footer: big green total, right aligned
            Container(
              width: double.infinity,
              color: AppDesign.card,
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  _buildStatusBadge(purchase.status),
                  const SizedBox(width: 12),
                  // A large total shrinks to fit a phone card instead of
                  // running past its edge.
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        _formatBirr(purchase.totalMinorUnits),
                        style: TextStyle(
                          color: AppDesign.primary,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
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

  String _formatCardDate(DateTime date) {
    final d = date.day.toString().padLeft(2, '0');
    final m = date.month.toString().padLeft(2, '0');
    return '$d/$m/${date.year}';
  }

  /// `Birr 4,868,000.80` — grouped, two decimals, per the reference cards.
  String _formatBirr(int minorUnits) => _birrAmount(minorUnits, period: false);

  /// Compact unit price for summary rows, e.g. `Birr. 6,438.41`.
  String _formatPriceCompact(int minorUnits) =>
      _birrAmount(minorUnits, period: true, trimFraction: true);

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
          fontFamily: AppDesign.fontBody,
        ),
      ),
    );
  }

  /// Opens the details as a full page with a Material scaffold, so text and
  /// the items table render crisply (no blurred popup barrier, no missing
  /// Material ancestor).
  Future<void> _showPurchasePreview(PurchaseRecord purchase) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => _PurchasePreviewModal(purchase: purchase),
      ),
    );
  }
}

/// Birr amount with thousands separators. `period` selects `Birr. ` (preview
/// tables) vs `Birr ` (cards/totals); `trimFraction` drops trailing zeros.
String _birrAmount(
  int minorUnits, {
  required bool period,
  bool trimFraction = false,
}) {
  final plain = MoneyUtils.minorUnitsToString(minorUnits);
  final isNegative = plain.startsWith('-');
  final unsigned = isNegative ? plain.substring(1) : plain;
  final parts = unsigned.split('.');
  final whole = parts[0];
  final buffer = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    buffer.write(whole[i]);
    final remaining = whole.length - i - 1;
    if (remaining > 0 && remaining % 3 == 0) buffer.write(',');
  }
  var fraction = parts[1];
  if (trimFraction) {
    fraction = fraction.replaceAll(RegExp(r'0+$'), '');
  }
  final prefix = period ? 'Birr. ' : 'Birr ';
  final amount = fraction.isEmpty
      ? buffer.toString()
      : '${buffer.toString()}.$fraction';
  return '${isNegative ? '-' : ''}$prefix$amount';
}

/// Purchase status
enum PurchaseStatus { completed, pending, partial, cancelled }

/// Date filter options for purchase history
enum DateFilter {
  today('Today'),
  thisWeek('This Week'),
  thisMonth('This Month'),
  custom('Custom');

  const DateFilter(this.label);
  final String label;
}

/// One direct purchase as the Purchased screen shows it.
class PurchaseRecord {
  final String id;
  final String reference;
  final String title;
  final String storeId;
  final DateTime date;
  final PurchaseStatus status;
  final String? paymentMethod;
  final int totalMinorUnits;
  final List<PurchaseItem> items;

  const PurchaseRecord({
    required this.id,
    required this.reference,
    required this.title,
    required this.storeId,
    required this.date,
    required this.status,
    required this.paymentMethod,
    required this.totalMinorUnits,
    required this.items,
  });
}

/// One purchase line.
class PurchaseItem {
  final String productId;
  final String productName;
  final String qty;
  final String unit;
  final int unitPriceMinorUnits;
  final int lineTotalMinorUnits;

  const PurchaseItem({
    required this.productId,
    required this.productName,
    required this.qty,
    required this.unit,
    required this.unitPriceMinorUnits,
    required this.lineTotalMinorUnits,
  });
}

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
    // A Material Scaffold (same app bar as the Purchased screen): it gives
    // the text and the items table their Material ancestor and an opaque,
    // unblurred background.
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.appBar,
        elevation: 0,
        scrolledUnderElevation: 0,
        leading: IconButton(
          icon: Icon(CupertinoIcons.back, color: AppDesign.textHi, size: 24),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          'Purchase Details',
          style: TextStyle(
            color: AppDesign.textHi,
            fontSize: 16.5,
            fontWeight: FontWeight.w600,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        centerTitle: true,
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: _SegmentedTabs(
                tabs: const ['List Item', 'Payments'],
                selectedIndex: _selectedTab,
                onChanged: (index) => setState(() => _selectedTab = index),
              ),
            ),
            Expanded(
              child: _selectedTab == 0 ? _buildItemsTab() : _buildPaymentsTab(),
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
        _buildDetailCard('Purchase Details', [
          _GridRow(
            leftLabel: 'Reference',
            leftValue: purchase.reference,
            rightLabel: 'Date',
            rightValue: formatAddisDate(purchase.date),
          ),
          _GridRow(
            leftLabel: 'Purchase Total',
            leftValue: _birrAmount(purchase.totalMinorUnits, period: false),
            rightLabel: 'Payment Method',
            rightValue: purchase.paymentMethod ?? 'Not recorded',
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: Text(
              'Store: ${purchase.storeId}',
              style: TextStyle(
                color: AppDesign.textFaint,
                fontSize: 11,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
        ]),
        const SizedBox(height: 16),
        // Items table — horizontally scrollable per the reference.
        Container(
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: AppDesign.stroke),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
                child: Text(
                  'Items (${purchase.items.length})',
                  style: TextStyle(
                    color: AppDesign.textHi,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: DataTable(
                  columnSpacing: 24,
                  headingRowHeight: 36,
                  dataRowMinHeight: 40,
                  dataRowMaxHeight: 44,
                  columns: const [
                    DataColumn(label: Text('No.')),
                    DataColumn(label: Text('Item')),
                    DataColumn(label: Text('Quantity')),
                    DataColumn(label: Text('Unit Price')),
                    DataColumn(label: Text('Total')),
                  ],
                  rows: [
                    for (var i = 0; i < purchase.items.length; i++)
                      DataRow(
                        cells: [
                          DataCell(Text('${i + 1}')),
                          DataCell(
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 160),
                              child: Text(
                                purchase.items[i].productName,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                          DataCell(
                            Text(
                              '${purchase.items[i].qty}${purchase.items[i].unit.isEmpty ? '' : ' ${purchase.items[i].unit}'}',
                            ),
                          ),
                          DataCell(
                            Text(
                              _birrAmount(
                                purchase.items[i].unitPriceMinorUnits,
                                period: true,
                                trimFraction: true,
                              ),
                            ),
                          ),
                          DataCell(
                            Text(
                              _birrAmount(
                                purchase.items[i].lineTotalMinorUnits,
                                period: true,
                                trimFraction: true,
                              ),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
        const SizedBox(height: 12),
        // Subtotal / Total box per the reference.
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: AppDesign.panel,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Sub Total',
                    style: TextStyle(
                      color: AppDesign.textLo,
                      fontSize: 12,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  Text(
                    _birrAmount(purchase.totalMinorUnits, period: true),
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Divider(height: 1, color: AppDesign.stroke),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Total',
                    style: TextStyle(
                      color: AppDesign.textHi,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                  Text(
                    _birrAmount(purchase.totalMinorUnits, period: false),
                    style: TextStyle(
                      color: AppDesign.primary,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPaymentsTab() {
    final purchase = widget.purchase;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 100),
      children: [
        _buildDetailCard('Payment Information', [
          _DetailRow(
            'Recorded method',
            purchase.paymentMethod ?? 'Not recorded',
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Text(
              'The payment method is recorded on this direct purchase. A paid amount and remaining balance are not separately stored.',
              style: TextStyle(
                color: AppDesign.textLo,
                fontSize: 12,
                height: 1.45,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
          _DetailRow(
            'Purchase total',
            _birrAmount(purchase.totalMinorUnits, period: false),
          ),
        ]),
      ],
    );
  }

  Widget _buildDetailCard(String title, List<Widget> children) {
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
        color: AppDesign.tabTrack,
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

/// Two-column label/value row with hairline dividers, per the reference
/// Purchase Order Details card.
class _GridRow extends StatelessWidget {
  final String leftLabel;
  final String leftValue;
  final String rightLabel;
  final String rightValue;

  const _GridRow({
    required this.leftLabel,
    required this.leftValue,
    required this.rightLabel,
    required this.rightValue,
  });

  @override
  Widget build(BuildContext context) {
    Widget cell(String label, String value, {bool alignRight = false}) {
      return Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Column(
            crossAxisAlignment: alignRight
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(
                  color: AppDesign.textFaint,
                  fontSize: 10.5,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                value,
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  fontFamily: AppDesign.fontBody,
                ),
                textAlign: alignRight ? TextAlign.right : TextAlign.left,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      );
    }

    return Column(
      children: [
        Divider(height: 1, color: AppDesign.stroke),
        Row(
          children: [
            cell(leftLabel, leftValue),
            Container(width: 1, color: AppDesign.stroke),
            cell(rightLabel, rightValue, alignRight: true),
          ],
        ),
      ],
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
                fontFamily: AppDesign.fontBody,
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
                fontFamily: AppDesign.fontBody,
              ),
              textAlign: TextAlign.right,
            ),
          ),
        ],
      ),
    );
  }
}
