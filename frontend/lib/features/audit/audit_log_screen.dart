import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../dashboard/sales_by_day_screen.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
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

const _categoryLabels = ['All', 'Sales', 'Stock', 'Money', 'Users'];

_AuditCategory _categoryFor(String action) {
  if (action.startsWith('VOID_CASH')) return _AuditCategory.money;
  if (action.startsWith('SALE_') ||
      action.startsWith('VOID') ||
      action.startsWith('BULK_ORDER') ||
      action.startsWith('PICKUP') ||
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
      action.startsWith('SHIFT_')) {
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

/// J1: old rows carry raw ids; show `#` + the first 6 characters upper-case.
final _auditUuid = RegExp(
  '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}',
  caseSensitive: false,
);

String _scrubAuditIds(String text) => text.replaceAllMapped(
  _auditUuid,
  (m) => '#${m.group(0)!.substring(0, 6).toUpperCase()}',
);

/// Plain-language description of an existing audit action code plus its
/// recorded details. No new logging, only a readable presentation. When the
/// details already start with a capital-letter sentence, show them only (no
/// repeated action prefix).
String _plainAction(String action, String details) {
  final trimmed = details.trim();
  if (trimmed.isNotEmpty && RegExp(r'^[A-Z][a-z]').hasMatch(trimmed)) {
    return _scrubAuditIds(trimmed);
  }
  return _scrubAuditIds(_plainActionLegacy(action, trimmed));
}

String _plainActionLegacy(String action, String details) {
  final suffix = details.trim().isEmpty ? '' : ' ${details.trim()}';
  switch (action) {
    case 'SALE_COMPLETED':
      return 'Completed sale$suffix';
    case 'SALE_EDITED':
      return 'Edited sale$suffix';
    case 'SALE_RETURN':
      return 'Returned items$suffix';
    case 'VOID_CASH_REQUEST':
      return 'Asked to void a cash entry$suffix';
    case 'VOID_CASH_APPROVED':
      return 'Approved cash entry void$suffix';
    case 'VOID_CASH_REJECTED':
      return 'Rejected cash entry void$suffix';
    case 'BULK_ORDER_CREATED':
      return 'Saved bulk order$suffix';
    case 'BULK_ORDER_CHECKED':
      return 'Checked bulk order$suffix';
    case 'BULK_ORDER_EDITED':
      return 'Edited bulk order$suffix';
    case 'BULK_ORDER_PAID_STEP':
      return 'Marked bulk order paid$suffix';
    case 'BULK_ORDER_CANCELLED':
      return 'Cancelled bulk order lines$suffix';
    case 'PICKUP_RECORDED':
      return 'Handed over goods$suffix';
    case 'PICKUP_CANCEL':
      return 'Cancelled waiting goods$suffix';
    case 'PICKUP_SWAP':
      return 'Swapped waiting goods$suffix';
    case 'PICKUP_TO_WAREHOUSE':
      return 'Sent goods to warehouse$suffix';
    case 'BULK_ORDER_PAID':
      return 'Marked bulk order paid$suffix';
    case 'BULK_ORDER_RELEASED':
      return 'Released bulk order to workers$suffix';
    case 'BULK_ORDER_TAKE':
      return 'Workers took items$suffix';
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
class _AuditLogScreenState extends State<AuditLogScreen> {
  List<Map<String, dynamic>> _logs = const [];
  bool _isLoading = true;
  String? _error;
  final TextEditingController _searchController = TextEditingController();
  final PeriodController _period = PeriodController(
    preset: DataPeriodPreset.thisWeek,
  );
  int _category = 0;

  @override
  void initState() {
    super.initState();
    _period.addListener(_onPeriod);
    _loadLogs();
  }

  void _onPeriod() => setState(() {});

  @override
  void dispose() {
    _period.removeListener(_onPeriod);
    _period.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadLogs() async {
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
        _error = friendlyError(e);
      });
    }
  }

  List<Map<String, dynamic>> _filtered() {
    final query = _searchController.text.trim().toLowerCase();
    final category = _AuditCategory.values[_category];
    final range = _period.range;
    final result = <Map<String, dynamic>>[];
    for (final log in _logs) {
      final parsed = DateTime.tryParse(log['created_at'] as String? ?? '');
      if (parsed == null) continue;
      final local = toAddisAbabaTime(parsed);
      final day = DateTime(local.year, local.month, local.day);
      if (day.isBefore(range.start) || !day.isBefore(range.end)) continue;
      final action = log['action'] as String? ?? '';
      if (category != _AuditCategory.all && _categoryFor(action) != category) {
        continue;
      }
      final details = log['details'] as String? ?? '';
      final username = log['username'] as String? ?? 'System';
      if (query.isNotEmpty) {
        final haystack =
            '${_plainAction(action, details)} $action $details $username'
                .toLowerCase();
        if (!haystack.contains(query)) continue;
      }
      result.add(log);
    }
    return result;
  }

  Widget _userCell(String name) => Row(
    children: [
      Container(
        width: 26,
        height: 26,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: AppDesign.accent.withValues(alpha: 0.12),
          shape: BoxShape.circle,
        ),
        child: Text(
          name.isEmpty ? '?' : name[0].toUpperCase(),
          style: TextStyle(
            color: AppDesign.accent,
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      const SizedBox(width: 8),
      Flexible(child: LineTextCell(name)),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final rows = _isLoading ? const <Map<String, dynamic>>[] : _filtered();
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Audit logs',
        showBack: false,
        actions: [
          PeriodButton(controller: _period),
          MoreMenu(items: [MoreMenuItem(label: 'Refresh', onTap: _loadLogs)]),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _loadLogs,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
          children: [
            LayoutBuilder(
              builder: (context, c) {
                final search = SearchBox(
                  controller: _searchController,
                  hint: 'Search user, action or details',
                  onChanged: (_) => setState(() {}),
                  onClear: () => setState(_searchController.clear),
                );
                final pills = AppPillBar(
                  key: const ValueKey('audit_pills'),
                  items: [for (final l in _categoryLabels) AppPillItem(l)],
                  selectedIndex: _category,
                  onSelect: (i) => setState(() => _category = i),
                );
                if (c.maxWidth < 640) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [search, const SizedBox(height: 10), pills],
                  );
                }
                return Row(
                  children: [
                    SizedBox(width: 320, child: search),
                    const SizedBox(width: 14),
                    Expanded(child: pills),
                  ],
                );
              },
            ),
            const SizedBox(height: 14),
            if (_isLoading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CupertinoActivityIndicator()),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.danger),
                ),
              )
            else
              LinesTable(
                key: const ValueKey('audit_table'),
                columns: const [
                  LinesTableColumn('Time', width: 120),
                  LinesTableColumn('User', width: 140),
                  LinesTableColumn('Action', width: 130),
                  LinesTableColumn('Details', flex: 4),
                ],
                rowCount: rows.length,
                emptyText: 'No audit entries in this period',
                cells: (i) {
                  final log = rows[i];
                  final action = log['action'] as String? ?? '';
                  final details = (log['details'] as String? ?? '').trim();
                  return [
                    LineTextCell(_time(log)),
                    _userCell(log['username'] as String? ?? 'System'),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: _actionChip(action),
                    ),
                    LineTextCell(_plainAction(action, details)),
                  ];
                },
                phoneRow: (i) {
                  final log = rows[i];
                  final action = log['action'] as String? ?? '';
                  final details = (log['details'] as String? ?? '').trim();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          _actionChip(action),
                          Text(
                            '${log['username'] as String? ?? 'System'} · ${_time(log)}',
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _plainAction(action, details),
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 13,
                        ),
                      ),
                    ],
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  static String _time(Map<String, dynamic> log) {
    final parsed = DateTime.tryParse(log['created_at'] as String? ?? '');
    if (parsed == null) return '—';
    final t = toAddisAbabaTime(parsed);
    return '${t.day.toString().padLeft(2, '0')}/${t.month.toString().padLeft(2, '0')} '
        '${formatAddisTime(parsed)}';
  }
}

/// Coloured action chip: SALE green, SALE EDITED amber, VOID red, DEBIT red,
/// CREDIT green, STOCK grey, BULK ORDER blue, USER purple.
Widget _actionChip(String action) {
  final (label, tone) = _chipFor(action);
  return StatusChip(label, tone: tone);
}

(String, StatusTone) _chipFor(String a) {
  if (a.contains('VOID')) return ('VOID', StatusTone.red);
  if (a == 'SALE_EDITED' || a.startsWith('SALE_EDIT') || a == 'SALE_RETURN') {
    return ('SALE EDITED', StatusTone.amber);
  }
  if (a.startsWith('SALE_')) return ('SALE', StatusTone.green);
  if (a.startsWith('BULK_ORDER')) return ('BULK ORDER', StatusTone.blue);
  if (a.startsWith('PICKUP') || a.startsWith('COLLECT')) {
    return ('PICKUP', StatusTone.blue);
  }
  if (a.startsWith('CASH_')) {
    final debit = a.contains('OUT') || a.contains('DEBIT') ||
        a.contains('WITHDRAW');
    return debit ? ('DEBIT', StatusTone.red) : ('CREDIT', StatusTone.green);
  }
  if (a.startsWith('CREDIT_')) return ('CREDIT', StatusTone.green);
  if (a.startsWith('SHIFT_')) {
    return ('MONEY', StatusTone.green);
  }
  if (a.startsWith('STOCK') ||
      a.startsWith('DIRECT_PURCHASE') ||
      a.startsWith('PICKLIST') ||
      a.startsWith('PRODUCT')) {
    return ('STOCK', StatusTone.grey);
  }
  if (_categoryFor(a) == _AuditCategory.users) {
    return ('USER', StatusTone.purple);
  }
  return ('SETTINGS', StatusTone.grey);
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
