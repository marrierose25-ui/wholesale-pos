import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/feedback/feedback.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/pickup_slip_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// Launches the swap checkout for [order]: the owner confirms the refund on
/// the pickups screen, then this callback opens the sale form in swap mode
/// (same customer, collect-later, CASH tender pre-filled with the refund).
/// Provided by the shell, which owns the sale/shift/inventory repositories.
typedef PickupSwapLauncher = Future<void> Function(
  BuildContext context, {
  required WaitingPickupOrder order,
  required Map<String, int> cancelMilliunits,
  required int refundMinor,
});

String _q(int milli) => MoneyUtils.milliunitsToString(milli);

/// Pickups (Round 3, D6, mockup 05). Wide screens: customer list on the
/// left, the selected sale on the right. Phones: the list, then the sale.
/// Hand over starts at 0 on every row; send / cancel / swap live under ⋮.
class PickupsScreen extends StatefulWidget {
  final PickupRepository repository;
  final User currentUser;
  final VoidCallback? onDataChanged;

  /// Owner-only swap entry point. Null hides Swap.
  final PickupSwapLauncher? swapLauncher;

  const PickupsScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.onDataChanged,
    this.swapLauncher,
  });

  @override
  State<PickupsScreen> createState() => _PickupsScreenState();
}

class _PickupsScreenState extends State<PickupsScreen> {
  final _search = TextEditingController();
  List<WaitingPickupOrder> _orders = const [];
  String? _selectedId;
  int _filter = 0;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = _orders.isEmpty);
    try {
      final orders = await widget.repository.listWaiting();
      if (!mounted) return;
      setState(() {
        _orders = orders;
        _loading = false;
        _error = null;
        if (_selectedId != null &&
            !orders.any((o) => o.saleId == _selectedId)) {
          _selectedId = null;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  void _changed() {
    widget.onDataChanged?.call();
    _load();
  }

  bool _hasHere(WaitingPickupOrder o) =>
      o.lines.any((l) => l.freeMilliunits > 0);

  bool _hasWarehouse(WaitingPickupOrder o) =>
      o.lines.any((l) => l.atWarehouseMilliunits > 0);

  List<WaitingPickupOrder> get _visible {
    final q = _search.text.trim().toLowerCase();
    return [
      for (final o in _orders)
        if ((q.isEmpty ||
                o.customerName.toLowerCase().contains(q) ||
                o.receiptNumber.toLowerCase().contains(q) ||
                o.lines.any((l) => l.productName.toLowerCase().contains(q))) &&
            (_filter == 0 ||
                (_filter == 1 && _hasHere(o)) ||
                (_filter == 2 && _hasWarehouse(o))))
          o,
    ];
  }

  Future<void> _openOnPhone(WaitingPickupOrder o) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PickupDetailScreen(
          order: o,
          repository: widget.repository,
          currentUser: widget.currentUser,
          swapLauncher: widget.swapLauncher,
          onChanged: widget.onDataChanged,
        ),
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Pickups',
        showBack: Navigator.of(context).canPop(),
        chips: [
          if (!_loading)
            StatusChip(
              '${_orders.length} waiting',
              tone: _orders.isEmpty ? StatusTone.grey : StatusTone.amber,
            ),
        ],
      ),
      body: AppBackground(
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (_loading) {
              return const Center(child: CupertinoActivityIndicator());
            }
            if (_error != null) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: AppDesign.textSecondary,
                          fontSize: 14,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      const SizedBox(height: 12),
                      BusyButton(
                        label: 'Try again',
                        style: BusyButtonStyle.outline,
                        onPressed: _load,
                      ),
                    ],
                  ),
                ),
              );
            }
            final wide = constraints.maxWidth >= 900;
            final visible = _visible;
            final list = _list(visible, wide);
            if (!wide) return list;
            final selected =
                visible.where((o) => o.saleId == _selectedId).firstOrNull ??
                visible.firstOrNull;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: 370, child: list),
                Expanded(
                  child: selected == null
                      ? const EmptyState('Pick a customer on the left')
                      : PickupDetailPanel(
                          key: ValueKey(_orderKey(selected)),
                          order: selected,
                          repository: widget.repository,
                          currentUser: widget.currentUser,
                          swapLauncher: widget.swapLauncher,
                          onChanged: _changed,
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _list(List<WaitingPickupOrder> visible, bool wide) {
    final here = _orders.where(_hasHere).length;
    final warehouse = _orders.where(_hasWarehouse).length;
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(wide ? 20 : 12, 16, wide ? 10 : 12, 28),
        children: [
          SearchBox(
            controller: _search,
            hint: 'Search customer, receipt or item',
            onChanged: (_) => setState(() {}),
            onClear: () => setState(_search.clear),
          ),
          const SizedBox(height: 10),
          AppPillBar(
            items: [
              AppPillItem('All', count: _orders.length),
              AppPillItem('Waiting here', count: here),
              AppPillItem('At warehouse', count: warehouse),
            ],
            selectedIndex: _filter,
            onSelect: (i) => setState(() => _filter = i),
            padding: EdgeInsets.zero,
          ),
          const SizedBox(height: 12),
          if (visible.isEmpty)
            const SizedBox(
              height: 180,
              child: EmptyState('No customers waiting to collect'),
            ),
          for (final o in visible) ...[
            _PickupCard(
              order: o,
              selected:
                  wide && o.saleId == (_selectedId ?? visible.first.saleId),
              onTap: () => wide
                  ? setState(() => _selectedId = o.saleId)
                  : _openOnPhone(o),
            ),
            const SizedBox(height: 10),
          ],
        ],
      ),
    );
  }
}

String _orderKey(WaitingPickupOrder o) => [
  o.saleId,
  for (final l in o.lines)
    '${l.collectedMilliunits}/${l.cancelledMilliunits}/'
        '${l.waitingMilliunits}/${l.atWarehouseMilliunits}',
].join('|');

class _PickupCard extends StatelessWidget {
  final WaitingPickupOrder order;
  final bool selected;
  final VoidCallback onTap;

  const _PickupCard({
    required this.order,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final chips = <StatusChipData>[
      for (final l in order.lines) ...[
        if (l.freeMilliunits > 0)
          StatusChipData(
            '${l.productName} ${_q(l.freeMilliunits)} waiting',
            tone: StatusTone.amber,
          ),
        if (l.atWarehouseMilliunits > 0)
          StatusChipData(
            '${l.productName} ${_q(l.atWarehouseMilliunits)} at warehouse',
            tone: StatusTone.blue,
          ),
      ],
    ];
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey('pickup_${order.saleId}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: BorderRadius.circular(AppDesign.cardRadius),
            border: Border.all(
              color: selected ? AppDesign.primary : AppDesign.cardBorder,
              width: selected ? 1.6 : 1,
            ),
            boxShadow: AppDesign.softCardShadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      order.customerName,
                      softWrap: true,
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    order.receiptNumber,
                    style: AppDesign.data(
                      fontSize: 12,
                      weight: FontWeight.w600,
                      color: AppDesign.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                formatAddisDateTime(order.saleDate),
                style: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 12,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
              if (chips.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [for (final c in chips) StatusChip.fromData(c)],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Phone: one sale as its own screen. Reloads the order after each change
/// and closes when nothing is left waiting.
class PickupDetailScreen extends StatefulWidget {
  final WaitingPickupOrder order;
  final PickupRepository repository;
  final User currentUser;
  final PickupSwapLauncher? swapLauncher;
  final VoidCallback? onChanged;

  const PickupDetailScreen({
    super.key,
    required this.order,
    required this.repository,
    required this.currentUser,
    this.swapLauncher,
    this.onChanged,
  });

  @override
  State<PickupDetailScreen> createState() => _PickupDetailScreenState();
}

class _PickupDetailScreenState extends State<PickupDetailScreen> {
  late WaitingPickupOrder _order = widget.order;

  Future<void> _reload() async {
    widget.onChanged?.call();
    try {
      final all = await widget.repository.listWaiting();
      if (!mounted) return;
      final fresh = all.where((o) => o.saleId == _order.saleId).firstOrNull;
      if (fresh == null) {
        Navigator.of(context).pop();
        return;
      }
      setState(() => _order = fresh);
    } catch (_) {
      // The panel keeps the last known numbers; the list reloads on pop.
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(title: _order.customerName),
      body: AppBackground(
        child: PickupDetailPanel(
          key: ValueKey(_orderKey(_order)),
          order: _order,
          repository: widget.repository,
          currentUser: widget.currentUser,
          swapLauncher: widget.swapLauncher,
          onChanged: _reload,
          showTitle: false,
        ),
      ),
    );
  }
}

/// The selected sale: header, items table with "Hand over now" steppers
/// (start at 0, max = waiting here), Hand over button, history timeline.
class PickupDetailPanel extends StatefulWidget {
  final WaitingPickupOrder order;
  final PickupRepository repository;
  final User currentUser;
  final PickupSwapLauncher? swapLauncher;
  final VoidCallback onChanged;
  final bool showTitle;

  const PickupDetailPanel({
    super.key,
    required this.order,
    required this.repository,
    required this.currentUser,
    this.swapLauncher,
    required this.onChanged,
    this.showTitle = true,
  });

  @override
  State<PickupDetailPanel> createState() => _PickupDetailPanelState();
}

class _PickupDetailPanelState extends State<PickupDetailPanel> {
  final Map<String, TextEditingController> _handOver = {};
  List<PickupHistoryRow> _history = const [];
  List<PickupWarehouseStore> _warehouseStores = const [];

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  WaitingPickupOrder get _order => widget.order;

  @override
  void initState() {
    super.initState();
    for (final line in _order.lines) {
      _handOver[line.saleItemId] = TextEditingController(text: '0');
    }
    _loadHistory();
    _loadWarehouseStores();
  }

  @override
  void dispose() {
    for (final c in _handOver.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _loadHistory() async {
    try {
      final rows = await widget.repository.listHistory(saleId: _order.saleId);
      if (mounted) setState(() => _history = rows);
    } catch (_) {
      // History is informational; the table still works.
    }
  }

  Future<void> _loadWarehouseStores() async {
    try {
      final stores = await widget.repository.listWarehouseStores();
      if (mounted) setState(() => _warehouseStores = stores);
    } catch (_) {
      // No store access: Send to warehouse stays disabled.
    }
  }

  int _handOverOf(WaitingPickupLine line) =>
      MoneyUtils.stringToMilliunits(_handOver[line.saleItemId]!.text.trim()) ??
      -1;

  Map<String, int>? get _handOverMap {
    final out = <String, int>{};
    for (final line in _order.lines) {
      final q = _handOverOf(line);
      if (q < 0 || q > line.freeMilliunits) return null;
      if (q > 0) out[line.saleItemId] = q;
    }
    return out;
  }

  String _lineName(String saleItemId) =>
      _order.lines
          .where((l) => l.saleItemId == saleItemId)
          .firstOrNull
          ?.productName ??
      'Item';

  Future<void> _handOverNow() async {
    final map = _handOverMap;
    if (map == null || map.isEmpty) return;
    final detail = [
      for (final e in map.entries) '${_lineName(e.key)} ${_q(e.value)}',
    ].join(' · ');
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.recordPickup(
          saleId: _order.saleId,
          quantitiesMilliunits: map,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Handed over',
      successDetail: (_) => detail,
      failTitle: 'Not handed over',
    );
    if (ok != true || !mounted) return;
    final print = await confirmAction(
      context,
      title: 'Print a pickup slip?',
      message: detail,
      confirmLabel: 'Print slip',
    );
    if (print && mounted) {
      await printDocument(
        context,
        () => _slip(collected: map),
        printFileName('PickupSlip', _order.receiptNumber),
      );
    }
    widget.onChanged();
  }

  Future<pw.Document> _slip({Map<String, int> collected = const {}}) async {
    final model = PickupSlipModel(
      receiptNumber: _order.receiptNumber,
      customerName: _order.customerName,
      date: _order.saleDate,
      collected: [
        for (final e in collected.entries)
          PickupSlipLine(item: _lineName(e.key), qty: _q(e.value)),
      ],
      waiting: [
        for (final l in _order.lines)
          if (l.waitingMilliunits - (collected[l.saleItemId] ?? 0) > 0)
            PickupSlipLine(
              item: l.productName,
              qty: _q(l.waitingMilliunits - (collected[l.saleItemId] ?? 0)),
            ),
      ],
    );
    return buildPickupSlipPrint(model: model, header: await loadPrintHeader());
  }

  int _previewRefund(Map<String, int> cancel) {
    final selected =
        _order.lines
            .where((line) => (cancel[line.saleItemId] ?? 0) > 0)
            .toList()
          ..sort((a, b) => a.saleItemId.compareTo(b.saleItemId));
    final shares = CollectLaterMath.cancelRefundShares([
      for (final line in selected)
        (
          revenueMinor: line.revenueMinorUnits,
          qtyMilliunits: cancel[line.saleItemId]!,
          orderedMilliunits: line.orderedMilliunits,
        ),
    ]);
    return shares.fold<int>(0, (sum, share) => sum + share);
  }

  /// Per-line quantity dialog shared by Send / Cancel / Swap. Steppers
  /// start at [start] and stop at [maxOf]; returns the non-zero map.
  Future<({Map<String, int> qty, String? storeId, String method})?> _qtyDialog({
    required String title,
    required String confirmLabel,
    required int Function(WaitingPickupLine) maxOf,
    required int Function(WaitingPickupLine) start,
    bool pickStore = false,
    bool refund = false,
    bool danger = false,
  }) async {
    final lines = [
      for (final l in _order.lines)
        if (maxOf(l) > 0) l,
    ];
    final controllers = {
      for (final l in lines)
        l.saleItemId: TextEditingController(text: _q(start(l))),
    };
    String? storeId = _warehouseStores.firstOrNull?.id;
    var method = 'CASH';
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) {
          final map = <String, int>{};
          var invalid = false;
          for (final l in lines) {
            final v =
                MoneyUtils.stringToMilliunits(
                  controllers[l.saleItemId]!.text.trim(),
                ) ??
                -1;
            if (v < 0 || v > maxOf(l)) invalid = true;
            if (v > 0) map[l.saleItemId] = v;
          }
          final refundMinor = refund && !invalid ? _previewRefund(map) : 0;
          return KitDialog(
            title: title,
            badge: StatusChip(_order.receiptNumber, tone: StatusTone.blue),
            body: [
              if (pickStore) ...[
                const KitLabel('Warehouse store'),
                KitSelect<String>(
                  value: storeId,
                  options: [
                    for (final s in _warehouseStores) KitOption(s.id, s.name),
                  ],
                  onChanged: (v) => setLocal(() => storeId = v),
                ),
                const SizedBox(height: 12),
              ],
              for (final l in lines)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: LineItemCell(
                          l.productName,
                          sub: 'Up to ${_q(maxOf(l))}',
                        ),
                      ),
                      QtyStepper(
                        controller: controllers[l.saleItemId]!,
                        fieldKey: ValueKey('pickup_dialog_${l.saleItemId}'),
                        max: maxOf(l),
                        onChanged: (_) => setLocal(() {}),
                      ),
                    ],
                  ),
                ),
              if (refund && refundMinor > 0) ...[
                const KitDivider(),
                SummaryRow(
                  'Refund to customer',
                  formatMoney(refundMinor),
                  bold: true,
                  tone: SummaryTone.amber,
                ),
                const SizedBox(height: 6),
                const KitLabel('Refund from'),
                KitSelect<String>(
                  key: const Key('pickup_refund_method'),
                  value: method,
                  options: const [
                    KitOption('CASH', 'Cash'),
                    KitOption('BANK', 'Bank'),
                    KitOption('LOAN', 'Reduce credit'),
                  ],
                  onChanged: (v) => setLocal(() => method = v),
                ),
              ],
              if (invalid)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    'Check the quantities.',
                    style: TextStyle(
                      color: AppDesign.amountAmber,
                      fontSize: 12,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                ),
            ],
            actions: [
              BusyButton(
                label: 'Back',
                style: BusyButtonStyle.outline,
                onPressed: () async => Navigator.of(ctx).pop(false),
              ),
              BusyButton(
                key: const Key('pickup_dialog_confirm'),
                label: confirmLabel,
                style: danger
                    ? BusyButtonStyle.danger
                    : BusyButtonStyle.primary,
                onPressed:
                    invalid || map.isEmpty || (pickStore && storeId == null)
                    ? null
                    : () async => Navigator.of(ctx).pop(true),
              ),
            ],
          );
        },
      ),
    );
    final map = <String, int>{};
    for (final l in lines) {
      final v =
          MoneyUtils.stringToMilliunits(
            controllers[l.saleItemId]!.text.trim(),
          ) ??
          0;
      if (v > 0) map[l.saleItemId] = v;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final c in controllers.values) {
        c.dispose();
      }
    });
    if (result != true) return null;
    return (qty: map, storeId: storeId, method: method);
  }

  Future<void> _send() async {
    final picked = await _qtyDialog(
      title: 'Send to warehouse',
      confirmLabel: 'Send',
      maxOf: (l) => l.freeMilliunits,
      start: (_) => 0,
      pickStore: true,
    );
    if (picked == null || !mounted) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.sendToWarehouse(
          saleId: _order.saleId,
          quantitiesMilliunits: picked.qty,
          warehouseStoreId: picked.storeId!,
          userId: widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Sent to warehouse',
      successDetail: (_) => [
        for (final e in picked.qty.entries)
          '${_lineName(e.key)} ${_q(e.value)}',
      ].join(' · '),
      failTitle: 'Not sent',
    );
    if (ok == true) widget.onChanged();
  }

  Future<void> _cancel() async {
    final picked = await _qtyDialog(
      title: 'Cancel remainder',
      confirmLabel: 'Cancel quantity',
      maxOf: (l) => l.waitingMilliunits,
      start: (l) => l.waitingMilliunits,
      refund: true,
      danger: true,
    );
    if (picked == null || !mounted) return;
    final ok = await runAction<int>(
      context,
      action: () => widget.repository.cancelRemainder(
        saleId: _order.saleId,
        cancelMilliunits: picked.qty,
        refundMethod: picked.method,
        userId: widget.currentUser.id,
      ),
      successTitle: 'Remainder cancelled',
      successDetail: (refund) => refund > 0
          ? 'Refund ${MoneyUtils.formatBr(refund)}'
          : 'Stock is back on the shelf',
      failTitle: 'Not cancelled',
    );
    if (ok != null) widget.onChanged();
  }

  Future<void> _swap() async {
    final launcher = widget.swapLauncher;
    if (launcher == null) return;
    final picked = await _qtyDialog(
      title: 'Swap item',
      confirmLabel: 'Continue to sale',
      maxOf: (l) => l.waitingMilliunits,
      start: (l) => l.waitingMilliunits,
    );
    if (picked == null || !mounted) return;
    await launcher(
      context,
      order: _order,
      cancelMilliunits: picked.qty,
      refundMinor: _previewRefund(picked.qty),
    );
    if (mounted) widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final freeAny = _order.lines.any((l) => l.freeMilliunits > 0);
    final waitingAny = _order.lines.any((l) => l.waitingMilliunits > 0);
    final map = _handOverMap;
    final menu = MoreMenu(
      items: [
        MoreMenuItem(
          label: 'Send to warehouse…',
          enabled: freeAny && _warehouseStores.isNotEmpty,
          onTap: _send,
        ),
        if (_isOwner)
          MoreMenuItem(
            label: 'Cancel remainder…',
            danger: true,
            enabled: waitingAny,
            onTap: _cancel,
          ),
        if (_isOwner && widget.swapLauncher != null)
          MoreMenuItem(label: 'Swap item…', enabled: waitingAny, onTap: _swap),
        MoreMenuItem(
          label: 'Print slip',
          onTap: () => printDocument(
            context,
            _slip,
            printFileName('PickupSlip', _order.receiptNumber),
          ),
        ),
      ],
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 20, 20, 28),
      children: [
        KitCard(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (widget.showTitle)
                      Text(
                        _order.customerName,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    Text(
                      '${_order.receiptNumber} · '
                      '${formatAddisDateTime(_order.saleDate)}',
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 12.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                ),
              ),
              RoundIconButton(
                icon: CupertinoIcons.printer,
                tooltip: 'Print slip',
                onTap: () => printDocument(
                  context,
                  _slip,
                  printFileName('PickupSlip', _order.receiptNumber),
                ),
              ),
              const SizedBox(width: 6),
              menu,
            ],
          ),
        ),
        const SizedBox(height: 14),
        LinesTable(
          rowCount: _order.lines.length,
          phoneBreakpoint: 760,
          columns: const [
            LinesTableColumn('Item', flex: 4),
            LinesTableColumn('Bought', width: 70, align: TextAlign.right),
            LinesTableColumn('Collected', width: 80, align: TextAlign.right),
            LinesTableColumn('At warehouse', width: 96, align: TextAlign.right),
            LinesTableColumn('Waiting here', width: 96, align: TextAlign.right),
            LinesTableColumn(
              'Hand over now',
              width: 164,
              align: TextAlign.right,
            ),
          ],
          cells: (i) {
            final l = _order.lines[i];
            return [
              LineItemCell(
                l.productName,
                sub: l.cancelledMilliunits > 0
                    ? '${_q(l.cancelledMilliunits)} cancelled'
                    : null,
              ),
              LineAmountCell(_q(l.orderedMilliunits), bold: false),
              LineAmountCell(_q(l.collectedMilliunits), bold: false),
              LineAmountCell(
                _q(l.atWarehouseMilliunits),
                bold: false,
                color: l.atWarehouseMilliunits > 0 ? AppDesign.blue : null,
              ),
              LineAmountCell(
                _q(l.freeMilliunits),
                color: l.freeMilliunits > 0 ? AppDesign.amountAmber : null,
              ),
              Align(alignment: Alignment.centerRight, child: _stepper(l)),
            ];
          },
          phoneRow: (i) {
            final l = _order.lines[i];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                LineItemCell(
                  '${i + 1}. ${l.productName}',
                  sub:
                      'Bought ${_q(l.orderedMilliunits)} · '
                      'Collected ${_q(l.collectedMilliunits)} · '
                      'At warehouse ${_q(l.atWarehouseMilliunits)} · '
                      'Waiting here ${_q(l.freeMilliunits)}',
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Hand over now',
                        style: TextStyle(
                          color: AppDesign.textSecondary,
                          fontSize: 12.5,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    ),
                    _stepper(l),
                  ],
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            width: 260,
            child: BusyButton(
              key: const Key('pickup_hand_over'),
              label: 'Hand over',
              big: true,
              onPressed: map == null || map.isEmpty ? null : _handOverNow,
            ),
          ),
        ),
        const SizedBox(height: 18),
        _historyCard(),
      ],
    );
  }

  Widget _stepper(WaitingPickupLine l) {
    if (l.freeMilliunits <= 0) {
      return Text(
        '—',
        style: TextStyle(color: AppDesign.textMuted, fontSize: 13),
      );
    }
    return QtyStepper(
      controller: _handOver[l.saleItemId]!,
      fieldKey: ValueKey('pickup_hand_${l.saleItemId}'),
      max: l.freeMilliunits,
      onChanged: (_) => setState(() {}),
    );
  }

  Widget _historyCard() {
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('History'),
          const SizedBox(height: 6),
          if (_history.isEmpty)
            Text(
              'Nothing collected yet',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 13,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          for (final row in _history.reversed)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    margin: const EdgeInsets.only(top: 4),
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: row.kind == 'CANCEL'
                          ? AppDesign.amountRed
                          : AppDesign.amountGreen,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${row.kind == 'CANCEL' ? 'Cancelled' : 'Handed over'} '
                          '${_lineName(row.saleItemId)} '
                          '${_q(row.quantityMilliunits)}'
                          '${row.refundMinorUnits > 0 ? ' · refund ${formatMoney(row.refundMinorUnits)} ${_method(row.refundMethod)}' : ''}',
                          style: TextStyle(
                            color: AppDesign.textStrong,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        Text(
                          '${formatAddisDateTime(row.createdAt)}'
                          '${row.actorName == null ? '' : ' · ${row.actorName}'}',
                          style: TextStyle(
                            color: AppDesign.textMuted,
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
        ],
      ),
    );
  }

  String _method(String? m) => switch (m) {
    'BANK' => 'bank',
    'LOAN' => 'credit',
    _ => 'cash',
  };
}
