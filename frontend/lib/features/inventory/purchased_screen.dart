import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../../core/theme/app_design.dart';
import '../../core/utils/date_formatter.dart';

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
  final User currentUser;

  const PurchasedScreen({
    super.key,
    this.purchaseOrderRepository,
    this.purchaseReceiptRepository,
    this.directPurchaseRepository,
    this.supplierRepository,
    this.productRepository,
    required this.currentUser,
  });

  @override
  State<PurchasedScreen> createState() => _PurchasedScreenState();
}

class _PurchasedScreenState extends State<PurchasedScreen> {
  // Date filter state
  DateFilter _selectedDateFilter = DateFilter.thisMonth;
  DateTime? _customStartDate;
  DateTime? _customEndDate;

  // Search state
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  // Pagination state
  final List<PurchaseRecord> _purchases = [];
  bool _isLoading = false;
  bool _hasMore = true;
  static const _pageSize = 20;

  // Scroll controller for infinite scroll
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _refreshPurchases();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  // Name lookups for rendering — supplier ids on orders, product ids on lines.
  Map<String, String> _supplierNames = {};
  Map<String, Product> _products = {};

  /// Merged, newest-first source list; paged in memory.
  /// shortcut: repos expose no offset param, so one 200-item fetch is
  /// paged client-side; move to a contract-level offset/limit when the
  /// purchase-history endpoint lands.
  List<PurchaseRecord> _allPurchases = const [];
  int _refreshSequence = 0;

  Future<void> _loadPurchases({bool refresh = false}) async {
    if (refresh) {
      _purchases.clear();
      _hasMore = true;
      _isLoading = false;
    }
    if (!mounted || _isLoading || !_hasMore) return;

    setState(() => _isLoading = true);

    try {
      final page = _purchases.length;
      if (page >= _allPurchases.length) {
        _hasMore = false;
        if (!mounted) return;
        setState(() => _isLoading = false);
        return;
      }
      final slice = _allPurchases.skip(page).take(_pageSize).toList();
      if (!mounted) return;
      setState(() {
        _purchases.addAll(slice);
        _hasMore = page + _pageSize < _allPurchases.length;
        _isLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoading = false);
    }
  }

  Future<void> _refreshPurchases() async {
    final sequence = ++_refreshSequence;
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
        _fetchDirectPurchases(),
        _fetchOrders(),
        _fetchReceipts(),
      ]);
      if (!mounted || sequence != _refreshSequence) return;

      final direct = results[2] as List<DirectPurchase>;
      final orders = results[3] as List<PurchaseOrder>;
      final receipts = results[4] as List<PurchaseReceipt>;

      _supplierNames = results[0] as Map<String, String>;
      _products = results[1] as Map<String, Product>;
      final receiptsByOrder = <String, List<PurchaseReceipt>>{};
      for (final receipt in receipts) {
        receiptsByOrder.putIfAbsent(receipt.orderId, () => []).add(receipt);
      }

      final records = <PurchaseRecord>[
        ...direct.map(_directToRecord),
        ...orders.map(
          (order) => _orderToRecord(
            order,
            receiptsByOrder[order.id] ?? const <PurchaseReceipt>[],
          ),
        ),
      ]
          .where((record) =>
              _matchesDateFilter(record.date) && _matchesSearch(record))
          .toList()
          .asMap()
          .entries
          .toList()
        ..sort((a, b) {
          final byDate = b.value.date.compareTo(a.value.date);
          return byDate != 0 ? byDate : a.key.compareTo(b.key);
        });

      _allPurchases = records.map((entry) => entry.value).toList();
      await _loadPurchases(refresh: true);
    } catch (error) {
      if (!mounted || sequence != _refreshSequence) return;
      setState(() {
        _isLoading = false;
        _hasMore = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not load purchase history: $error')),
      );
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

  Future<List<DirectPurchase>> _fetchDirectPurchases() async {
    final repo = widget.directPurchaseRepository;
    if (repo == null) return const [];
    const pageSize = 200;
    final all = <DirectPurchase>[];
    var offset = 0;
    while (true) {
      final page = await repo.getPurchases(limit: pageSize, offset: offset);
      all.addAll(page);
      if (page.length < pageSize) break;
      offset += page.length;
    }
    return all;
  }

  Future<List<PurchaseOrder>> _fetchOrders() async {
    final repo = widget.purchaseOrderRepository;
    if (repo == null) return const [];
    const pageSize = 200;
    final all = <PurchaseOrder>[];
    var offset = 0;
    while (true) {
      final page = await repo.getOrders(limit: pageSize, offset: offset);
      all.addAll(page);
      if (page.length < pageSize) break;
      offset += page.length;
    }
    return all;
  }

  Future<List<PurchaseReceipt>> _fetchReceipts() async {
    final repo = widget.purchaseReceiptRepository;
    if (repo == null) return const [];
    const pageSize = 200;
    final all = <PurchaseReceipt>[];
    var offset = 0;
    while (true) {
      final page = await repo.getReceipts(limit: pageSize, offset: offset);
      all.addAll(page);
      if (page.length < pageSize) break;
      offset += page.length;
    }
    return all;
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

  PurchaseRecord _orderToRecord(
    PurchaseOrder order,
    List<PurchaseReceipt> receipts,
  ) {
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
      receipts: receipts,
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
    setState(() {
      _searchQuery = query;
      _refreshPurchases();
    });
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
      _refreshPurchases();
    });
  }

  @override
  Widget build(BuildContext context) {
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
                child: _isLoading && _purchases.isEmpty
                    ? const Center(child: CupertinoActivityIndicator())
                    : _purchases.isEmpty
                    ? _buildEmptyState()
                    : ListView.builder(
                        controller: _scrollController,
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 100),
                        itemCount: _purchases.length + (_hasMore ? 1 : 0),
                        itemBuilder: (context, index) {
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
          ],
        ),
      ),
    );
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
                    _refreshPurchases();
                  });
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

  void _showPurchasePreview(PurchaseRecord purchase) {
    showCupertinoModalPopup(
      context: context,
      builder: (_) => _PurchasePreviewModal(purchase: purchase),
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
