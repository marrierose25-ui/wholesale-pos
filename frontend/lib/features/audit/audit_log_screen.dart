import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../dashboard/sales_by_day_screen.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Audit history grouped by day, newest first — the same two-level drill-down
/// the Sales and Register histories use. Level 1 lists the days; tapping one
/// opens that day's entries. Category chips and search filter the days.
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

/// One calendar day of audit entries.
class _AuditDay {
  final DateTime day;
  final List<Map<String, dynamic>> logs;

  _AuditDay(this.day, this.logs);
}

class _AuditLogScreenState extends State<AuditLogScreen> {
  List<Map<String, dynamic>> _logs = const [];
  List<_AuditDay> _days = [];
  bool _isLoading = true;
  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;
  int _category = 0;

  @override
  void initState() {
    super.initState();
    _loadLogs();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadLogs() async {
    setState(() => _isLoading = true);
    final logs = await widget.saleRepository.getAuditLogs(
      userId: widget.currentUser.id,
    );
    if (!mounted) return;
    setState(() {
      _logs = logs;
      _rebuildDays();
      _isLoading = false;
    });
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(_rebuildDays);
    });
  }

  List<Map<String, dynamic>> _filtered() {
    final query = _searchController.text.trim().toLowerCase();
    final category = _AuditCategory.values[_category];
    final result = <Map<String, dynamic>>[];
    for (final log in _logs) {
      final action = log['action'] as String? ?? '';
      if (category != _AuditCategory.all && _categoryFor(action) != category) {
        continue;
      }
      final details = log['details'] as String? ?? '';
      final username = log['username'] as String? ?? 'System';
      final plain = _plainAction(action, details);
      if (query.isNotEmpty) {
        final haystack = '$plain $action $details $username'.toLowerCase();
        if (!haystack.contains(query)) continue;
      }
      result.add(log);
    }
    return result;
  }

  void _rebuildDays() {
    final buckets = <DateTime, List<Map<String, dynamic>>>{};
    for (final log in _filtered()) {
      final raw = log['created_at'] as String?;
      final parsed = DateTime.tryParse(raw ?? '');
      if (parsed == null) continue;
      final t = toAddisAbabaTime(parsed);
      (buckets[DateTime(t.year, t.month, t.day)] ??= []).add(log);
    }
    final keys = buckets.keys.toList()..sort((a, b) => b.compareTo(a));
    _days = [for (final k in keys) _AuditDay(k, buckets[k]!)];
  }

  void _openDay(_AuditDay group) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AuditDayScreen(day: group.day, logs: group.logs),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: _loadLogs,
          child: CustomScrollView(
            slivers: [
              IosLargeTitle.sliver(
                context,
                title: 'Audit Logs',
                actions: [
                  IconButton(
                    icon: const Icon(CupertinoIcons.arrow_clockwise),
                    onPressed: _loadLogs,
                  ),
                ],
              ),
              SliverToBoxAdapter(
                child: Padding(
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
                                setState(_rebuildDays);
                              },
                            ),
                    ),
                    onChanged: _onSearchChanged,
                    onSubmitted: (_) => setState(_rebuildDays),
                  ),
                ),
              ),
              const SliverToBoxAdapter(child: SizedBox(height: 6)),
              SliverToBoxAdapter(
                child: AppPillBar(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  items: [for (final label in _categoryLabels) AppPillItem(label)],
                  selectedIndex: _category,
                  onSelect: (i) => setState(() {
                    _category = i;
                    _rebuildDays();
                  }),
                ),
              ),
              if (_isLoading)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (_days.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Text(
                      'No audit entries yet.',
                      style: TextStyle(color: AppDesign.textLo),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                  sliver: SliverList(
                    delegate: SliverChildBuilderDelegate((context, index) {
                      final group = _days[index];
                      return FadeSlideIn(
                        delay: Duration(milliseconds: index.clamp(0, 8) * 30),
                        child: _AuditDayCard(
                          group: group,
                          isFirst: index == 0,
                          isLast: index == _days.length - 1,
                          onTap: () => _openDay(group),
                        ),
                      );
                    }, childCount: _days.length),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Level 1 row: the day and how many events it holds.
class _AuditDayCard extends StatelessWidget {
  final _AuditDay group;
  final bool isFirst;
  final bool isLast;
  final VoidCallback onTap;

  const _AuditDayCard({
    required this.group,
    required this.onTap,
    this.isFirst = false,
    this.isLast = false,
  });

  @override
  Widget build(BuildContext context) {
    final count = group.logs.length;
    return Pressable(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: AppDesign.card,
          borderRadius: BorderRadius.vertical(
            top: isFirst
                ? const Radius.circular(AppDesign.radiusGrouped)
                : Radius.zero,
            bottom: isLast
                ? const Radius.circular(AppDesign.radiusGrouped)
                : Radius.zero,
          ),
          border: isLast
              ? null
              : Border(bottom: BorderSide(color: AppDesign.stroke, width: 0.5)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                SalesByDayScreen.formatDay(group.day),
                style: TextStyle(
                  color: AppDesign.textHi,
                  fontSize: 17,
                  fontWeight: FontWeight.w500,
                  letterSpacing: -0.2,
                ),
              ),
            ),
            Text(
              '$count event${count == 1 ? '' : 's'}',
              style: TextStyle(
                color: AppDesign.textLo,
                fontSize: 13,
                fontWeight: FontWeight.w400,
              ),
            ),
            const SizedBox(width: 4),
            Icon(
              CupertinoIcons.chevron_right,
              color: AppDesign.textFaint,
              size: 18,
            ),
          ],
        ),
      ),
    );
  }
}

/// Level 2: everything logged on the tapped day, newest first.
class AuditDayScreen extends StatelessWidget {
  final DateTime day;
  final List<Map<String, dynamic>> logs;

  const AuditDayScreen({super.key, required this.day, required this.logs});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(title: SalesByDayScreen.formatDay(day)),
      body: AppBackground(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
          child: HistoryTable(
            printTitle: 'Audit log',
            columns: const ['No.', 'Time', 'User', 'Action', 'Details'],
            columnWidths: const [44, 70, 110, 170, 200],
            rows: [
              for (var i = 0; i < logs.length; i++)
                HistoryTableRow([
                  '${i + 1}',
                  formatAddisTime(
                    DateTime.parse(logs[i]['created_at'] as String),
                  ),
                  logs[i]['username'] as String? ?? 'System',
                  _plainAction(logs[i]['action'] as String? ?? '', ''),
                  (logs[i]['details'] as String? ?? '').trim().isEmpty
                      ? '—'
                      : (logs[i]['details'] as String).trim(),
                ]),
            ],
          ),
        ),
      ),
    );
  }
}
