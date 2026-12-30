import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../../core/shell/refresh.dart';
import '../../core/theme/app_design.dart';
import '../../core/history/history.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Audit history on the shared day layout: the days on the left,
/// the chosen day's entries on the right, category pills and search inside it.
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

enum _AuditCategory { sales, stock, money, users, settings }

const _auditFilters = [
  HistoryFilter('sales', 'Sales'),
  HistoryFilter('stock', 'Stock'),
  HistoryFilter('money', 'Money'),
  HistoryFilter('users', 'Users'),
];

// shortcut: only the newest 5,000 rows load (the web server caps it lower);
// give the contract a period parameter when a shop outgrows this.
const _auditLimit = 5000;

_AuditCategory _categoryFor(String action) {
  if (action.startsWith('VOID_CASH')) return _AuditCategory.money;
  if (action.startsWith('SALE_') ||
      action.startsWith('SALESMAN_') ||
      action.startsWith('VOID') ||
      action.startsWith('BULK_ORDER') ||
      action.startsWith('BULK_CUSTOMER') ||
      action.startsWith('FAKTUR_') ||
      action.startsWith('CUSTOMER_') ||
      action.startsWith('PICKUP') ||
      action == 'VOIDED_SALE_PICKLIST_RETURN') {
    return _AuditCategory.sales;
  }
  if (action.startsWith('STOCK') ||
      action.startsWith('DIRECT_PURCHASE') ||
      action.startsWith('PURCHASE') ||
      action.startsWith('PRODUCT') ||
      action.startsWith('IMPORT_') ||
      action.startsWith('PO_') ||
      action.startsWith('SUPPLIER_') ||
      action.startsWith('PICKLIST')) {
    return _AuditCategory.stock;
  }
  if (action.startsWith('CASH_') ||
      action.startsWith('WORKERS_') ||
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

/// old rows carry raw ids; show `#` + the first 6 characters upper-case.
final _auditUuid = RegExp(
  '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}',
  caseSensitive: false,
);

String _scrubAuditIds(String text) => text
    .replaceAllMapped(
      _auditUuid,
      (m) => '#${m.group(0)!.substring(0, 6).toUpperCase()}',
    )
    // Some records carry money as plain cents.
    .replaceAllMapped(
      RegExp(r'(\d+) \(?minor units\)?'),
      (m) => _auditMoney(m[1]!),
    )
    .replaceAllMapped(
      RegExp(r'cash movement (DEPOSIT|WITHDRAWAL|EXPENSE) (\d+)'),
      (m) => 'cash ${m[1] == 'DEPOSIT' ? 'in' : 'out'} ${_auditMoney(m[2]!)}',
    )
    .replaceAllMapped(
      RegExp(r'(Purchase edited: total) (\d+) -> (\d+)'),
      (m) => '${m[1]} ${_auditMoney(m[2]!)} to ${_auditMoney(m[3]!)}',
    )
    .replaceAllMapped(
      RegExp(r'(Expected|Counted|Difference): (-?\d+)'),
      (m) => '${m[1]}: ${_auditMoney(m[2]!)}',
    )
    .replaceAllMapped(
      RegExp(r' revision \d+ \((ITEMS|PAYMENTS|RETURN|STORE)\)'),
      (m) =>
          ' changed: ${const {'ITEMS': 'items', 'PAYMENTS': 'payment', 'RETURN': 'goods given back', 'STORE': 'store'}[m[1]]}',
    )
    .replaceAll(' (offline sync)', '');

String _auditMoney(String minor) => MoneyUtils.formatBr(int.parse(minor));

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
      return 'Saved faktur$suffix';
    case 'BULK_ORDER_CHECKED':
      return 'Checked faktur$suffix';
    case 'BULK_ORDER_EDITED':
      return 'Edited faktur$suffix';
    case 'BULK_ORDER_PAID_STEP':
      return 'Marked faktur paid$suffix';
    case 'BULK_ORDER_CANCELLED':
      return 'Cancelled faktur lines$suffix';
    case 'FAKTUR_PAYMENT':
      return 'Faktur payment$suffix';
    case 'FAKTUR_PAYMENT_UNDONE':
      return 'Undid faktur payment$suffix';
    case 'FAKTUR_ARCHIVED':
      return 'Saved faktur to history$suffix';
    case 'FAKTUR_REST_MOVED':
      return 'Moved faktur rest$suffix';
    case 'FAKTUR_REST_UNDONE':
      return 'Undid moved faktur rest$suffix';
    case 'PICKUP_RECORDED':
      return 'Handed over goods$suffix';
    case 'PICKUP_CANCEL':
      return 'Cancelled waiting goods$suffix';
    case 'PICKUP_SWAP':
      return 'Swapped waiting goods$suffix';
    case 'PICKUP_TO_WAREHOUSE':
      return 'Sent goods to warehouse$suffix';
    case 'BULK_ORDER_PAID':
      return 'Marked faktur paid$suffix';
    case 'BULK_ORDER_RELEASED':
      return 'Released faktur to workers$suffix';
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

class _AuditLogScreenState extends State<AuditLogScreen> {
  List<Map<String, dynamic>> _logs = const [];
  bool _isLoading = true;
  String? _error;
  final PeriodController _period = PeriodController(
    preset: DataPeriodPreset.thisWeek,
  );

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
    super.dispose();
  }

  Future<void> _loadLogs() async {
    setState(() {
      _isLoading = _logs.isEmpty;
      _error = null;
    });
    try {
      final logs = await widget.saleRepository.getAuditLogs(
        userId: widget.currentUser.id,
        limit: _auditLimit,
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

  List<HistoryEntry> _entries() {
    final range = _period.range;
    final result = <HistoryEntry>[];
    for (final (i, log) in _logs.indexed) {
      final parsed = DateTime.tryParse(log['created_at'] as String? ?? '');
      if (parsed == null) continue;
      final time = toAddisAbabaTime(parsed);
      final day = DateTime(time.year, time.month, time.day);
      if (day.isBefore(range.start) || !day.isBefore(range.end)) continue;
      final action = log['action'] as String? ?? '';
      final details = log['details'] as String? ?? '';
      final user = log['username'] as String? ?? 'System';
      final text = _plainAction(action, details);
      final (label, tone) = _chipFor(action);
      result.add(
        HistoryEntry(
          id: '$i',
          partyName: user,
          partyInitial: user.isEmpty ? '?' : user.characters.first.toUpperCase(),
          partySub: '',
          docNo: '',
          time: time,
          day: day,
          lines: [HistoryLine(label: text, qtyText: '')],
          chips: [StatusChipData(label, tone: tone)],
          filterKeys: {_categoryFor(action).name},
          searchText: '$text $action $details $user'.toLowerCase(),
        ),
      );
    }
    return result;
  }

  Future<void> _open(HistoryEntry entry) => Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => HistoryPreviewScaffold(
        title: 'Audit log',
        chips: entry.chips,
        details: [
          HistoryDetail('User', entry.partyName),
          HistoryDetail('Date', _time(_logs[int.parse(entry.id)])),
        ],
        tabs: [
          HistoryTab(
            'Details',
            (_) => KitCard(
              child: SelectableText(
                entry.lines.single.label,
                style: TextStyle(color: AppDesign.textStrong, fontSize: 14),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Audit logs',
        showBack: openedOverAPage(context),
        actions: [
          PeriodButton(controller: _period),
          RefreshButton(onRefresh: _loadLogs),
        ],
      ),
      body: AppBackground(
        child: _isLoading
            ? const Center(child: CupertinoActivityIndicator())
            : _error != null && _logs.isEmpty
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppDesign.danger),
                    ),
                    TextButton(
                      onPressed: _loadLogs,
                      child: const Text('Retry'),
                    ),
                  ],
                ),
              )
            : HistoryDayLayout(
                entries: _entries(),
                filters: _auditFilters,
                summarize: (entries) => HistorySummary([
                  HistorySummaryItem(
                    plural(entries.length, 'entry', 'entries'),
                    '',
                  ),
                ]),
                onOpen: _open,
                emptyText: 'No audit entries in this period',
                onRefresh: _loadLogs,
              ),
      ),
    );
  }

  static String _time(Map<String, dynamic> log) {
    final parsed = DateTime.tryParse(log['created_at'] as String? ?? '');
    if (parsed == null) return '—';
    return formatAddisDateTime(parsed);
  }
}

/// Action chip: SALE green, SALE EDITED amber, VOID red, DEBIT red,
/// CREDIT green, STOCK grey, FAKTUR blue, USER purple.
(String, StatusTone) _chipFor(String a) {
  if (a.contains('VOID')) return ('VOID', StatusTone.red);
  if (a == 'SALE_EDITED' || a.startsWith('SALE_EDIT') || a == 'SALE_RETURN') {
    return ('SALE EDITED', StatusTone.amber);
  }
  if (a.startsWith('SALE_')) return ('SALE', StatusTone.green);
  if (a.startsWith('BULK_ORDER') || a.startsWith('FAKTUR_')) {
    return ('FAKTUR', StatusTone.blue);
  }
  if (a.startsWith('PICKUP') || a.startsWith('COLLECT')) {
    return ('ቀሪ እቃ', StatusTone.blue);
  }
  if (a.startsWith('CUSTOMER_')) return ('CUSTOMER', StatusTone.blue);
  if (a.startsWith('IMPORT_')) return ('STOCK', StatusTone.grey);
  if (a.startsWith('CASH_')) {
    final debit = a.contains('OUT') || a.contains('DEBIT') ||
        a.contains('WITHDRAW');
    return debit ? ('DEBIT', StatusTone.red) : ('CREDIT', StatusTone.green);
  }
  if (a.startsWith('CREDIT_')) return ('CREDIT', StatusTone.green);
  if (a.startsWith('WORKERS_')) return ('DEBIT', StatusTone.red);
  if (a.startsWith('SHIFT_')) {
    return ('MONEY', StatusTone.green);
  }
  if (a.startsWith('STOCK') ||
      a.startsWith('DIRECT_PURCHASE') ||
      a.startsWith('PURCHASE') ||
      a.startsWith('PICKLIST') ||
      a.startsWith('PRODUCT')) {
    return ('STOCK', StatusTone.grey);
  }
  if (_categoryFor(a) == _AuditCategory.users) {
    return ('USER', StatusTone.purple);
  }
  if (a.startsWith('SALESMAN_')) return ('SALESMAN', StatusTone.green);
  return ('SETTINGS', StatusTone.grey);
}

