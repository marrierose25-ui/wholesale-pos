import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/feedback/feedback.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// Workers' "To take" (Round 3, D4, mockup 04): released, unfinished bulk
/// orders as take cards. Phone first; on wide screens the same cards sit in
/// a centred 520 px column. Take opens the quantity sheet (starts at what is
/// left) and posts one take per confirm.
class ToTakeScreen extends StatefulWidget {
  final BulkOrderRepository repository;
  final User currentUser;
  final PosInventoryRepository? posInventory;
  final VoidCallback? onDataChanged;

  const ToTakeScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.posInventory,
    this.onDataChanged,
  });

  @override
  State<ToTakeScreen> createState() => ToTakeScreenState();
}

class ToTakeScreenState extends State<ToTakeScreen> {
  List<BulkOrder> _orders = const [];
  Map<String, String> _storeNames = const {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    load();
  }

  /// Public so the shell can refresh the tab after sync.
  Future<void> load() async {
    setState(() {
      _loading = _orders.isEmpty;
      _error = null;
    });
    try {
      final all = await widget.repository.list(status: 'OPEN');
      final names = <String, String>{};
      final inv = widget.posInventory;
      if (inv != null) {
        try {
          for (final s in await inv.getSellableStores()) {
            names[s.id] = s.name;
          }
        } catch (_) {
          // Store names are decoration on the card.
        }
      }
      final open = <BulkOrder>[];
      for (final o in all) {
        if (!o.isOpen || !o.isReleased) continue;
        // The list rows may not carry takes; load the full order.
        final full = await widget.repository.get(o.id);
        if (full.step == BulkOrderStep.released) open.add(full);
      }
      open.sort((a, b) => a.releasedAt!.compareTo(b.releasedAt!));
      if (!mounted) return;
      setState(() {
        _orders = open;
        _storeNames = names;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  List<TakeLine> _linesOf(BulkOrder o) {
    final live = o.lines.where((l) => !l.isDeleted).toList()
      ..sort((a, b) => a.lineNo.compareTo(b.lineNo));
    return [
      for (final l in live)
        if (BulkOrderMath.activeQty(l) > 0)
          TakeLine(
            id: l.id,
            name: l.productNameSnapshot,
            unitLabel: l.unitLabel ?? '',
            totalMilli: BulkOrderMath.activeQty(l),
            leftMilli: BulkOrderMath.untaken(l, o.takes),
          ),
    ];
  }

  Future<void> _take(BulkOrder order, TakeLine line) async {
    final store = _storeNames[order.storeId] ?? 'the store';
    await showTakeQuantitySheet(
      context,
      title: 'Take ${line.name}',
      unitLabel: line.unitLabel,
      maxMilli: line.leftMilli,
      onConfirm: (milli) async {
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.take(
              lineId: line.id,
              quantityMilliunits: milli,
              userId: widget.currentUser.id,
            );
            return true;
          },
          successTitle: 'Taken',
          successDetail: (_) =>
              '${line.name} ${MoneyUtils.milliunitsToString(milli)} '
                      '${line.unitLabel}'
                  .trim(),
          failTitle: 'Not taken from $store',
        );
        return ok == true;
      },
    );
    widget.onDataChanged?.call();
    if (mounted) await load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'To take',
        showBack: Navigator.of(context).canPop(),
        chips: [
          if (!_loading)
            StatusChip(
              '${_orders.length} ${_orders.length == 1 ? 'order' : 'orders'}',
              tone: StatusTone.blue,
            ),
        ],
        actions: [
          RoundIconButton(
            icon: CupertinoIcons.refresh,
            tooltip: 'Refresh',
            onTap: load,
          ),
        ],
      ),
      body: AppBackground(child: _body()),
    );
  }

  Widget _body() {
    if (_loading) return const Center(child: CupertinoActivityIndicator());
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
                onPressed: load,
              ),
            ],
          ),
        ),
      );
    }
    if (_orders.isEmpty) {
      return RefreshIndicator(
        onRefresh: load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: const [
            SizedBox(height: 120),
            EmptyState('Nothing to take right now'),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 16, 12, 28),
        children: [
          for (final o in _orders)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: TakeOrderCard(
                    key: ValueKey('to_take_${o.id}'),
                    title: o.customerName ?? 'Customer',
                    subtitle: 'From ${_storeNames[o.storeId] ?? 'store'}',
                    docNo: o.orderNo == null ? null : o.numberLabel,
                    lines: _linesOf(o),
                    onTake: (line) => _take(o, line),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
