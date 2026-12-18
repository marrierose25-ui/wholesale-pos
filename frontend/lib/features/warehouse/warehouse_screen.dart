import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/auth/features.dart';
import '../../core/feedback/feedback.dart';
import '../../core/take/take_widgets.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'picklist_detail_screen.dart';
import 'warehouse_alerts.dart';
import 'warehouse_history_screen.dart';

/// Warehouse (Round 3, D5, mockup 15): the same take cards as the workers'
/// To take screen. Pills "To fill" / "Done today"; each list card shows its
/// rows with "12 of 20 carton left" and a Take button that opens the
/// quantity sheet. Owners can force-finish a list; staff with the warehouse
/// tick can delete one under the card's ⋮.
class WarehouseScreen extends StatefulWidget {
  final PicklistRepository repository;
  final User currentUser;

  /// Fired after a local write so the shell can nudge the sync engine.
  final VoidCallback? onDataChanged;

  const WarehouseScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    this.onDataChanged,
  });

  @override
  State<WarehouseScreen> createState() => WarehouseScreenState();
}

class _FillList {
  final Picklist picklist;
  final List<PicklistItem> items;

  _FillList(this.picklist, this.items);

  int get left => items.where((i) => !i.isFulfilled).length;
}

class WarehouseScreenState extends State<WarehouseScreen> {
  List<_FillList> _open = const [];
  List<_FillList> _doneToday = const [];
  bool _loading = true;
  String? _error;
  int _tab = 0;

  Timer? _pollTimer;
  Set<String>? _knownOpenIds;
  final Set<String> _newIds = {};

  static const Duration _pollInterval = Duration(seconds: 20);

  bool get _isOwner => widget.currentUser.role == 'OWNER';
  bool get _canCreate => widget.currentUser.can(FeatureDef.warehouse);
  bool get _canFill => widget.currentUser.can(FeatureDef.warehouseFill);
  bool get _canTake => _isOwner || _canFill || _canCreate;
  bool get _canSeeMoney => _canCreate || _canFill;

  @override
  void initState() {
    super.initState();
    refresh();
    if (_canFill) {
      _pollTimer = Timer.periodic(_pollInterval, (_) => _pollQueue());
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  /// Re-runs the queue fetch. Called by the shell on tab-select and after a
  /// take returns.
  Future<void> refresh({bool silent = false}) async {
    if (!silent && _open.isEmpty && _doneToday.isEmpty) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final lists = await widget.repository.getPicklists();
      final open = lists.where((p) => !p.isCompleted).toList();
      _knownOpenIds ??= open.map((p) => p.id).toSet();
      final now = toAddisAbabaTime(DateTime.now());
      final done = lists.where((p) {
        if (!p.isCompleted) return false;
        final t = toAddisAbabaTime(p.updatedAt);
        return t.year == now.year && t.month == now.month && t.day == now.day;
      }).toList();
      final openItems = await Future.wait(
        open.map((p) => widget.repository.getItems(p.id)),
      );
      final doneItems = await Future.wait(
        done.map((p) => widget.repository.getItems(p.id)),
      );
      if (!mounted) return;
      setState(() {
        _open = [
          for (var i = 0; i < open.length; i++)
            _FillList(open[i], openItems[i]),
        ]..sort((a, b) => a.picklist.createdAt.compareTo(b.picklist.createdAt));
        _doneToday = [
          for (var i = 0; i < done.length; i++)
            _FillList(done[i], doneItems[i]),
        ]..sort((a, b) => b.picklist.updatedAt.compareTo(a.picklist.updatedAt));
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  /// One poll: alert the picker about lists not seen before. Failures stay
  /// silent — polling is a convenience.
  Future<void> _pollQueue() async {
    try {
      final lists = await widget.repository.getPicklists();
      if (!mounted) return;
      final open = lists.where((p) => !p.isCompleted).toList();
      final ids = open.map((p) => p.id).toSet();
      final known = _knownOpenIds;
      _knownOpenIds = ids;
      if (known == null) return;
      final fresh = open.where((p) => !known.contains(p.id)).toList();
      if (fresh.isEmpty) return;
      setState(() => _newIds.addAll(fresh.map((p) => p.id)));
      WarehouseAlerts.playNewList();
      HapticFeedback.mediumImpact();
      await refresh(silent: true);
    } catch (_) {
      // Offline: try again on the next tick.
    }
  }

  List<TakeLine> _linesOf(_FillList entry) => [
    for (final item in entry.items)
      TakeLine(
        id: item.id,
        name: item.productName,
        unitLabel: item.unit ?? '',
        totalMilli: item.requestedQty * 1000,
        leftMilli: (item.requestedQty - item.takenQty).clamp(0, 1 << 31) * 1000,
      ),
  ];

  Future<void> _take(_FillList entry, TakeLine line) async {
    final item = entry.items.firstWhere((i) => i.id == line.id);
    await showTakeQuantitySheet(
      context,
      title: 'Take ${item.productName}',
      unitLabel: item.unit ?? '',
      maxMilli: line.leftMilli,
      wholeOnly: true,
      onConfirm: (milli) async {
        final n = milli ~/ 1000;
        final ok = await runAction<bool>(
          context,
          action: () async {
            await widget.repository.updateItemQuantities(entry.picklist.id, [
              item.copyWith(
                takenQty: item.takenQty + n,
                updatedAt: DateTime.now(),
              ),
            ]);
            return true;
          },
          successTitle: 'Taken',
          successDetail: (_) =>
              '${item.productName} $n ${item.unit ?? ''}'.trim(),
          failTitle: 'Not taken',
        );
        return ok == true;
      },
    );
    setState(() => _newIds.remove(entry.picklist.id));
    widget.onDataChanged?.call();
    if (mounted) await refresh(silent: true);
  }

  Future<void> _finish(_FillList entry) async {
    final left = entry.left;
    final ok = await confirmAction(
      context,
      title: 'Finish this list?',
      message:
          '$left ${left == 1 ? 'item is' : 'items are'} not taken yet. '
          'They will be marked as taken.',
      confirmLabel: 'Finish list',
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.updateItemQuantities(entry.picklist.id, [
          for (final i in entry.items)
            if (!i.isFulfilled)
              i.copyWith(takenQty: i.requestedQty, updatedAt: DateTime.now()),
        ]);
        return true;
      },
      successTitle: 'List finished',
      successDetail: (_) => entry.picklist.customerName,
      failTitle: 'List not finished',
    );
    if (done == true) {
      widget.onDataChanged?.call();
      await refresh(silent: true);
    }
  }

  Future<void> _delete(_FillList entry) async {
    final ok = await confirmAction(
      context,
      title: 'Delete this list?',
      message:
          'The list for "${entry.picklist.customerName}" and all its items '
          'are removed from every device.',
      confirmLabel: 'Delete list',
      danger: true,
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.deletePicklist(entry.picklist.id);
        return true;
      },
      successTitle: 'List deleted',
      successDetail: (_) => entry.picklist.customerName,
      failTitle: 'List not deleted',
    );
    if (done == true) {
      widget.onDataChanged?.call();
      await refresh(silent: true);
    }
  }

  Future<void> _openList(_FillList entry) async {
    setState(() => _newIds.remove(entry.picklist.id));
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => PicklistDetailScreen(
          repository: widget.repository,
          picklist: entry.picklist,
          showMoney: _canSeeMoney,
          canEdit: _canCreate || _isOwner,
          canTake: _canTake,
        ),
      ),
    );
    if (changed == true) widget.onDataChanged?.call();
    if (mounted) await refresh(silent: true);
  }

  Future<void> _openHistory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => WarehouseHistoryScreen(
          repository: widget.repository,
          showMoney: _canSeeMoney,
        ),
      ),
    );
    if (mounted) await refresh(silent: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Warehouse',
        showBack: Navigator.of(context).canPop(),
        chips: [
          if (!_loading)
            StatusChip(
              '${_open.length} ${_open.length == 1 ? 'list' : 'lists'}',
              tone: StatusTone.blue,
            ),
        ],
        actions: [
          MoreMenu(
            tooltip: 'Warehouse options',
            items: [
              MoreMenuItem(label: 'History', onTap: _openHistory),
              MoreMenuItem(label: 'Refresh', onTap: refresh),
            ],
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
                onPressed: refresh,
              ),
            ],
          ),
        ),
      );
    }
    final lists = _tab == 0 ? _open : _doneToday;
    return RefreshIndicator(
      onRefresh: refresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 28),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Align(
                alignment: Alignment.centerLeft,
                child: AppPillBar(
                  items: [
                    AppPillItem('To fill', count: _open.length),
                    AppPillItem('Done today', count: _doneToday.length),
                  ],
                  selectedIndex: _tab,
                  onSelect: (i) => setState(() => _tab = i),
                  padding: EdgeInsets.zero,
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (lists.isEmpty)
            SizedBox(
              height: 220,
              child: EmptyState(
                _tab == 0 ? 'No lists to fill' : 'No lists finished today',
              ),
            ),
          for (final entry in lists)
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: _card(entry),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _card(_FillList entry) {
    final p = entry.picklist;
    final done = p.isCompleted;
    final left = entry.left;
    return TakeOrderCard(
      key: ValueKey('fill_${p.id}'),
      title: p.customerName.trim().isEmpty ? 'Store refill' : p.customerName,
      subtitle:
          '${formatAddisDateTime(p.createdAt)} · '
          '${entry.items.length} ${entry.items.length == 1 ? 'item' : 'items'}',
      chips: [
        if (_newIds.contains(p.id))
          const StatusChipData('New', tone: StatusTone.red),
        if (done)
          const StatusChipData('Done', tone: StatusTone.green)
        else if (entry.items.any((i) => i.takenQty > 0))
          const StatusChipData('Partly taken', tone: StatusTone.blue),
      ],
      lines: _linesOf(entry),
      onTake: !done && _canTake ? (line) => _take(entry, line) : null,
      onOpen: () => _openList(entry),
      menu: MoreMenu(
        items: [
          MoreMenuItem(label: 'Open list', onTap: () => _openList(entry)),
          if (!done && (_canCreate || _isOwner))
            MoreMenuItem(
              label: 'Delete list',
              danger: true,
              onTap: () => _delete(entry),
            ),
        ],
      ),
      footer: !done && _isOwner && left > 0
          ? BusyButton(
              label: 'Finish list ($left ${left == 1 ? 'item' : 'items'} left)',
              style: BusyButtonStyle.outline,
              onPressed: () => _finish(entry),
            )
          : null,
    );
  }
}
