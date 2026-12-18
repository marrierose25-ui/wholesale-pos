import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/history/history.dart';
import '../../core/pickers/customer_type_ahead.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'bulk_order_editor_screen.dart';

/// Bulk orders list (Round 3, D3, mockup 13) on the shared history engine:
/// customer cards with the B-number, first two lines, a "x of y taken"
/// progress bar, step chips and the grand total.
class BulkOrdersScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final VoidCallback? onDataChanged;

  /// Kept for the dashboard: writing 2 opens the "To pay" filter (the old
  /// Unpaid tab index).
  final ValueNotifier<int>? tabRequest;

  /// Opened as a pushed screen (back button) instead of a nav tab.
  final bool showBack;

  const BulkOrdersScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.creditRepository,
    this.posInventory,
    this.onDataChanged,
    this.tabRequest,
    this.showBack = false,
  });

  @override
  State<BulkOrdersScreen> createState() => _BulkOrdersScreenState();
}

class _BulkOrdersScreenState extends State<BulkOrdersScreen> {
  late final BulkOrderHistorySource _source = BulkOrderHistorySource(
    repository: widget.repository,
    currentUser: widget.currentUser,
    creditRepository: widget.creditRepository,
    posInventory: widget.posInventory,
    onChanged: widget.onDataChanged,
  );
  final ValueNotifier<String?> _filter = ValueNotifier<String?>(null);
  final ChangeNotifierReload _reload = ChangeNotifierReload();

  bool get _canEnter =>
      widget.currentUser.role == 'OWNER' ||
      widget.currentUser.can('bulk_orders');

  @override
  void initState() {
    super.initState();
    widget.tabRequest?.addListener(_onTabRequest);
    _onTabRequest();
  }

  void _onTabRequest() {
    final i = widget.tabRequest?.value;
    _filter.value = switch (i) {
      1 => 'taking',
      2 => 'to_pay',
      3 => 'finished',
      4 => 'cancelled',
      _ => null,
    };
  }

  @override
  void dispose() {
    widget.tabRequest?.removeListener(_onTabRequest);
    _filter.dispose();
    _reload.dispose();
    super.dispose();
  }

  Future<void> _newOrder() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => BulkOrderEditorScreen(
          repository: widget.repository,
          currentUser: widget.currentUser,
          creditRepository: widget.creditRepository,
          posInventory: widget.posInventory,
        ),
      ),
    );
    if (saved == true) {
      widget.onDataChanged?.call();
      _reload.fire();
    }
  }

  @override
  Widget build(BuildContext context) {
    return HistoryScreen(
      title: 'Bulk orders',
      source: _source,
      showBack: widget.showBack,
      filterRequest: _filter,
      reloadSignal: _reload,
      searchHint: 'Search customer, phone, item or B-number',
      emptyText: 'No bulk orders in this period',
      actions: [
        if (_canEnter)
          TopBarPill(
            key: const Key('bulk_new'),
            icon: CupertinoIcons.add,
            label: 'New bulk order',
            onTap: _newOrder,
          ),
      ],
    );
  }
}

/// Tiny notifier the list fires to make the history screen reload.
class ChangeNotifierReload extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// History source for bulk orders.
class BulkOrderHistorySource implements HistorySource {
  final BulkOrderRepository repository;
  final User currentUser;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? posInventory;
  final VoidCallback? onChanged;

  BulkOrderHistorySource({
    required this.repository,
    required this.currentUser,
    this.creditRepository,
    this.posInventory,
    this.onChanged,
  });

  final Map<String, BulkOrder> _byId = {};

  @override
  List<HistoryFilter> get filters => const [
    HistoryFilter('to_check', 'To check'),
    HistoryFilter('to_pay', 'To pay'),
    HistoryFilter('taking', 'Workers taking'),
    HistoryFilter('finished', 'Finished'),
    HistoryFilter('cancelled', 'Cancelled'),
  ];

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    final orders = await repository.list();
    final customers = <String, PosCustomer>{};
    final credit = creditRepository;
    if (credit != null) {
      try {
        for (final c in await credit.listCustomers()) {
          customers[c.id] = c;
        }
      } catch (_) {
        // Phone / number are decoration; the order still shows.
      }
    }
    _byId.clear();
    final out = <HistoryEntry>[];
    for (final o in orders) {
      if (o.createdAt.isBefore(range.start) ||
          !o.createdAt.isBefore(range.end)) {
        continue;
      }
      _byId[o.id] = o;
      out.add(entryFor(o, customers[o.customerId]));
    }
    return out;
  }

  static HistoryEntry entryFor(BulkOrder o, PosCustomer? customer) {
    final name = (customer?.name ?? o.customerName ?? '').trim().isEmpty
        ? 'Customer'
        : (customer?.name ?? o.customerName)!.trim();
    final live = o.lines.where((l) => !l.isDeleted).toList()
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    final totals = o.totals;
    final payment = BulkOrderMath.paymentStatus(totals);
    final takenCount = live
        .where(
          (l) =>
              BulkOrderMath.activeQty(l) > 0 &&
              BulkOrderMath.untaken(l, o.takes) <= 0,
        )
        .length;
    final step = o.step;
    final keys = <String>{
      if (o.isOpen && !o.isChecked) 'to_check',
      if (o.isOpen && o.balance > 0) 'to_pay',
      if (step == BulkOrderStep.released) 'taking',
      if (step == BulkOrderStep.finished) 'finished',
      if (step == BulkOrderStep.cancelled) 'cancelled',
    };
    final chips = <StatusChipData>[
      switch (step) {
        BulkOrderStep.created => const StatusChipData(
          'To check',
          tone: StatusTone.amber,
        ),
        BulkOrderStep.checked => const StatusChipData(
          'Checked',
          tone: StatusTone.blue,
        ),
        BulkOrderStep.paid => const StatusChipData(
          'Paid',
          tone: StatusTone.blue,
        ),
        BulkOrderStep.released => const StatusChipData(
          'Released',
          tone: StatusTone.purple,
        ),
        BulkOrderStep.finished => const StatusChipData(
          'Finished',
          tone: StatusTone.green,
        ),
        BulkOrderStep.cancelled => const StatusChipData(
          'Cancelled',
          tone: StatusTone.red,
        ),
      },
      if (!o.isCancelled && payment == 'PARTIAL')
        const StatusChipData('Part paid', tone: StatusTone.amber),
    ];
    final time = toAddisAbabaTime(o.createdAt);
    return HistoryEntry(
      id: o.id,
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: customer == null ? '' : customerSubline(customer),
      docNo: o.orderNo == null ? 'Not synced yet' : o.numberLabel,
      time: time,
      lines: [
        for (final l in live)
          HistoryLine(
            label: l.productNameSnapshot,
            qtyText:
                '${MoneyUtils.milliunitsToString(BulkOrderMath.activeQty(l))} '
                        '${l.unitLabel ?? ''}'
                    .trim(),
            amountMinor: BulkOrderMath.lineItemsTotal(l),
          ),
      ],
      chips: chips,
      totalMinor: totals.grandTotal,
      totalTone: o.isCancelled
          ? HistoryTotalTone.greyStruck
          : o.balance > 0 && o.isChecked
          ? HistoryTotalTone.amber
          : HistoryTotalTone.green,
      progress: o.isReleased && live.isNotEmpty
          ? takenCount / live.length
          : null,
      progressLabel: o.isReleased && live.isNotEmpty
          ? '$takenCount of ${live.length} taken'
          : null,
      searchText: [
        name,
        customer?.phone ?? '',
        if (customer != null) customerSubline(customer),
        o.orderNo == null ? '' : o.numberLabel,
        for (final l in live) l.productNameSnapshot,
      ].join(' ').toLowerCase(),
      filterKeys: keys,
      day: DateTime(time.year, time.month, time.day),
    );
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) {
    var total = 0;
    var unpaid = 0;
    for (final e in visible) {
      final o = _byId[e.id];
      if (o == null || o.isCancelled) continue;
      total += o.grandTotal;
      unpaid += o.balance;
    }
    return HistorySummary([
      HistorySummaryItem('Orders', '${visible.length}'),
      HistorySummaryItem(
        'Total',
        MoneyUtils.formatBr(total),
        tone: HistorySummaryTone.green,
      ),
      HistorySummaryItem(
        'Unpaid',
        MoneyUtils.formatBr(unpaid),
        tone: unpaid > 0 ? HistorySummaryTone.amber : HistorySummaryTone.normal,
      ),
    ]);
  }

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    final order = _byId[entry.id];
    if (order == null) return;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => BulkOrderEditorScreen(
          repository: repository,
          currentUser: currentUser,
          creditRepository: creditRepository,
          posInventory: posInventory,
          order: order,
        ),
      ),
    );
    onChanged?.call();
  }
}
