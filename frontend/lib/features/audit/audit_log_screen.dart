import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';

/// Audit log (Task 3.4): one row per event — a plain-language action over
/// "time · user" — with a category filter chip row (All, Sales, Stock, Money,
/// Users, Settings) mapped from the existing action codes, a search box and
/// the shared period button. What is logged is unchanged.
class AuditLogScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User currentUser;

  const AuditLogScreen({
    super.key,
    required this.saleRepository,
    required this.currentUser,
  });

  @override
  State<AuditLogScreen> createState() => _AuditLogScreenState();
}

enum _AuditCategory { all, sales, stock, money, users, settings }

const _categoryLabels = ['All', 'Sales', 'Stock', 'Money', 'Users', 'Settings'];

_AuditCategory _categoryFor(String action) {
  if (action.startsWith('SALE_') ||
      action.startsWith('VOID') ||
      action == 'VOIDED_SALE_PICKLIST_RETURN') {
    return _AuditCategory.sales;
  }
  if (action.startsWith('STOCK') ||
      action.startsWith('DIRECT_PURCHASE') ||
      action.startsWith('PO_') ||
      action.startsWith('SUPPLIER_') ||
      action.startsWith('PICKLIST')) {
    return _AuditCategory.stock;
  }
  if (action.startsWith('CASH_') ||
      action.startsWith('CREDIT_') ||
      action.startsWith('SHIFT_') ||
      action.startsWith('FINANCE_')) {
    return _AuditCategory.money;
  }
  if (action.startsWith('USER_') ||
      action.startsWith('OWNER_') ||
      action.startsWith('LOGIN_') ||
      action.startsWith('PASSWORD_') ||
      action == 'DEMO_USER_SEEDED') {
    return _AuditCategory.users;
  }
  return _AuditCategory.settings;
}

/// Plain-language description of an existing audit action code plus its
/// recorded details. No new logging, only a readable presentation.
String _plainAction(String action, String details) {
  final suffix = details.trim().isEmpty ? '' : ' ${details.trim()}';
  switch (action) {
    case 'SALE_COMPLETED':
      return 'Completed sale$suffix';
    case 'SALE_VOIDED':
      return 'Voided sale$suffix';
    case 'VOID_REQUESTED':
      return 'Requested void$suffix';
    case 'VOID_REQUEST_APPROVED':
      return 'Approved void$suffix';
    case 'VOID_REQUEST_REJECTED':
      return 'Rejected void$suffix';
    case 'VOIDED_SALE_PICKLIST_RETURN':
      return 'Returned picklist stock$suffix';
    case 'STOCK_ADJUSTMENT':
      return 'Adjusted stock$suffix';
    case 'STOCK_TRANSFER':
      return 'Transferred stock$suffix';
    case 'STOCK_UNIT_RESCALE':
      return 'Rescaled stock$suffix';
    case 'STOCKTAKE_CONFIRMED':
      return 'Confirmed stocktake$suffix';
    case 'STOCKTAKE_CANCELLED':
      return 'Cancelled stocktake$suffix';
    case 'CASH_MOVEMENT_ADDED':
      return 'Recorded cash movement$suffix';
    case 'CREDIT_REPAYMENT':
      return 'Recorded credit repayment$suffix';
    case 'CREDIT_REFUND':
      return 'Refunded credit$suffix';
    case 'SHIFT_OPENED':
      return 'Opened shift$suffix';
    case 'SHIFT_CLOSED':
      return 'Closed shift$suffix';
    case 'USER_CREATED':
      return 'Created user$suffix';
    case 'USER_ACTIVATED':
      return 'Activated user$suffix';
    case 'USER_DEACTIVATED':
      return 'Deactivated user$suffix';
    case 'USER_DELETED':
      return 'Deleted user$suffix';
    case 'USER_PERMISSIONS_SET':
      return 'Changed permissions$suffix';
    case 'USER_PHONE_CHANGED':
      return 'Changed phone number$suffix';
    case 'PASSWORD_CHANGED':
      return 'Changed password$suffix';
    case 'PASSWORD_RESET':
      return 'Reset password$suffix';
    case 'OWNER_CREATED':
      return 'Created owner account$suffix';
    case 'LOGIN_SUCCEEDED':
      return 'Signed in$suffix';
    case 'LOGIN_FAILED':
      return 'Failed sign-in$suffix';
    default:
      final words = action
          .split('_')
          .where((word) => word.isNotEmpty)
          .map((word) => word[0] + word.substring(1).toLowerCase())
          .join(' ');
      return '${words.isEmpty ? 'Event' : words}$suffix';
  }
}

class _AuditLogScreenState extends State<AuditLogScreen> {
  List<Map<String, dynamic>> _logs = const [];
  bool _isLoading = true;
  String? _error;
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;
  int _category = 0;
  final PeriodController _periodController = PeriodController.allTime();

  @override
  void initState() {
    super.initState();
    _periodController.addListener(_onFilterChanged);
    _loadLogs();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _periodController.removeListener(_onFilterChanged);
    _periodController.dispose();
    super.dispose();
  }

  void _onFilterChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadLogs() async {
    if (!mounted) return;
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final logs = await widget.saleRepository.getAuditLogs(
        userId: widget.currentUser.id,
      );
      if (!mounted) return;
      setState(() {
        _logs = logs;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = e.toString().replaceAll('Exception: ', '');
      });
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      () {
        if (mounted) setState(() {});
      },
    );
  }

  List<Map<String, dynamic>> _filtered() {
    final query = _searchController.text.trim().toLowerCase();
    final range = _periodController.range;
    final category = _AuditCategory.values[_category];
    final result = <Map<String, dynamic>>[];
    for (final log in _logs) {
      final action = log['action'] as String? ?? '';
      if (category != _AuditCategory.all &&
          _categoryFor(action) != category) {
        continue;
      }
      final createdAt = DateTime.tryParse(log['created_at'] as String? ?? '');
      if (createdAt != null && !range.contains(createdAt)) continue;
      final details = log['details'] as String? ?? '';
      final username = log['username'] as String? ?? 'System';
      final plain = _plainAction(action, details);
      if (query.isNotEmpty) {
        final haystack =
            '$plain $action $details $username'.toLowerCase();
        if (!haystack.contains(query)) continue;
      }
      result.add(log);
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final visible = _filtered();
    final dayKeys = <String>{};
    for (final log in visible) {
      final created = DateTime.tryParse(log['created_at'] as String? ?? '');
      if (created != null) {
        final local = toAddisAbabaTime(created);
        dayKeys.add('${local.year}-${local.month}-${local.day}');
      }
    }
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        backgroundColor: AppDesign.bg,
        foregroundColor: AppDesign.textHi,
        title: const Text('Audit Logs'),
        actions: [
          PeriodButton(controller: _periodController),
          IconButton(
            icon: const Icon(CupertinoIcons.arrow_clockwise),
            tooltip: 'Refresh',
            onPressed: _loadLogs,
          ),
        ],
      ),
      body: AppBackground(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: TextField(
                controller: _searchController,
                decoration: InputDecoration(
                  hintText: 'Search audit',
                  prefixIcon: const Icon(CupertinoIcons.search),
                  isDense: true,
                  suffixIcon: _searchController.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Clear search',
                          icon: const Icon(CupertinoIcons.xmark),
                          onPressed: () {
                            _searchController.clear();
                            setState(() {});
                          },
                        ),
                ),
                onChanged: _onSearchChanged,
                onSubmitted: (_) => setState(() {}),
              ),
            ),
            const SizedBox(height: 6),
            PillTabBar(
              tabs: _categoryLabels,
              selectedIndex: _category,
              onSelected: (i) => setState(() => _category = i),
            ),
            if (!_isLoading && _error == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                child: KpiGrid(
                  children: [
                    KpiTile(
                      icon: CupertinoIcons.list_bullet,
                      label: 'Events',
                      value: '${visible.length}',
                      accent: AppDesign.blue,
                    ),
                    KpiTile(
                      icon: CupertinoIcons.calendar,
                      label: 'Days',
                      value: '${dayKeys.length}',
                      accent: AppDesign.primary,
                    ),
                  ],
                ),
              ),
            Expanded(child: _buildBody(visible)),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(List<Map<String, dynamic>> visible) {
    if (_isLoading) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_error != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                _error!,
                textAlign: TextAlign.center,
                style: DataTypography.bodyMuted,
              ),
            ),
            TextButton(onPressed: _loadLogs, child: const Text('Retry')),
          ],
        ),
      );
    }
    if (visible.isEmpty) {
      return const EmptyState('No audit entries yet.');
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      itemCount: visible.length,
      separatorBuilder: (_, _) => Divider(
        height: 1,
        thickness: 1,
        color: AppDesign.stroke,
      ),
      itemBuilder: (context, index) {
        final log = visible[index];
        final action = log['action'] as String? ?? '';
        final details = log['details'] as String? ?? '';
        final username = log['username'] as String? ?? 'System';
        final created = DateTime.tryParse(log['created_at'] as String? ?? '');
        final when = created == null ? '' : formatAddisTime(created);
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _plainAction(action, details),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: DataTypography.rowPrimary,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$when · $username',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: DataTypography.rowSecondary,
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
