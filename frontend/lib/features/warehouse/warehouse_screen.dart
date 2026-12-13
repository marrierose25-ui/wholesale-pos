import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/auth/features.dart';


import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import '../../core/theme/app_design.dart';
import 'picklist_detail_screen.dart';
import 'warehouse_alerts.dart';
import 'warehouse_history_screen.dart';
import 'warehouse_shared.dart';

/// The Warehouse tab. Picklists are created automatically when a sale posts
/// against a store flagged for it, so this screen has exactly one job: the
/// picker's queue of lists still to be pulled, plus History.
///
/// An account sees the queue when it holds either warehouse tick — the old
/// "New List" creation job is gone, so `warehouse` and `warehouse_fill` now
/// open the same surface. The owner gets no mode switch.
class WarehouseScreen extends StatefulWidget {
  final PicklistRepository repository;
  final User currentUser;

  /// Fired after a local write so the shell can nudge the sync engine to ship
  /// the queued outbox rows promptly (same cadence the ledger writes use).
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

class WarehouseScreenState extends State<WarehouseScreen> {
  /// Open lists plus their lines, so the queue cards can show what has to be
  /// pulled without opening each list first.
  late Future<List<_FillList>> _future;

  /// Polls the cloud for lists the shop sends while the picker is on this tab,
  /// so a new order is noticed without a manual pull-to-refresh.
  Timer? _pollTimer;

  /// The open-list ids seen on the last poll. The first successful load only
  /// records the baseline, so signing in never replays the backlog as "new".
  Set<String>? _knownOpenIds;

  /// Lists that arrived while this tab was open. They carry a NEW badge until
  /// the picker opens them.
  final Set<String> _newIds = {};

  static const Duration _pollInterval = Duration(seconds: 20);

  bool get _canCreate => widget.currentUser.can(FeatureDef.warehouse);
  bool get _canFill => widget.currentUser.can(FeatureDef.warehouseFill);

  /// Both warehouse jobs see money now: the shop side always did, and the
  /// owner asked for the fill workers to see it too. Guarded by the two ticks
  /// so this screen can never show money to an account with neither.
  bool get _canSeeMoney => _canCreate || _canFill;

  @override
  void initState() {
    super.initState();
    _future = _load();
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
  /// create / fulfillment returns.
  Future<void> refresh({bool silent = false}) async {
    setState(() {
      _future = _load();
    });
  }

  /// One poll: look for open lists we have not seen before, alert the picker,
  /// then rebuild the queue. Failures stay silent — polling is a convenience,
  /// never a reason to blank a screen that already has data.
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
      _announce(fresh);
      refresh();
    } catch (_) {
      // Offline or a transient server error: try again on the next tick.
    }
  }

  /// Sound + in-app notification for a list that just reached the queue.
  void _announce(List<Picklist> fresh) {
    WarehouseAlerts.playNewList();
    HapticFeedback.mediumImpact();

    final names = fresh
        .map((p) => p.customerName)
        .where((name) => name.trim().isNotEmpty)
        .toSet();
    final shown = names.take(2).join(', ');
    final extra = names.length > 2 ? ' +${names.length - 2} more' : '';
    final message = fresh.length == 1
        ? 'New list from $shown$extra'
        : '${fresh.length} new lists from $shown$extra';

    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 8),
          content: Row(
            children: [
              const Icon(
                CupertinoIcons.bell_fill,
                color: AppDesign.onBlue,
                size: 20,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  message,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          action: SnackBarAction(
            label: 'View',
            textColor: AppDesign.onBlue,
            onPressed: () {
              if (!mounted) return;
              refresh();
            },
          ),
        ),
      );
  }

  Future<List<_FillList>> _load() async {
    final lists = await widget.repository.getPicklists();
    final open = lists.where((p) => !p.isCompleted).toList();
    _knownOpenIds ??= open.map((p) => p.id).toSet();
    // Never turn a failed item fetch into an apparently empty picklist.
    // The FutureBuilder surfaces the error and offers Retry, preventing staff
    // from mistaking missing data for a genuinely empty order.
    final itemSets = await Future.wait(
      open.map((p) => widget.repository.getItems(p.id)),
    );
    return [
      for (var i = 0; i < open.length; i++) _FillList(open[i], itemSets[i]),
    ];
  }

  Future<void> _openPicklist(Picklist picklist) async {
    setState(() => _newIds.remove(picklist.id));
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (context) => PicklistDetailScreen(
          repository: widget.repository,
          picklist: picklist,
          showMoney: _canSeeMoney,
        ),
      ),
    );
    if (changed == true) {
      widget.onDataChanged?.call();
      refresh();
    }
  }

  /// Deletes a whole list from the queue card, after a confirmation. The
  /// repository writes a soft-delete tombstone (header + lines) so the removal
  /// reaches every device through sync rather than vanishing locally.
  Future<void> _deletePicklist(Picklist picklist) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete this list?'),
        content: Text(
          'The list for "${picklist.customerName}" and all its items will be '
          'removed from every device. This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: FilledButton.styleFrom(backgroundColor: AppDesign.danger),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.repository.deletePicklist(picklist.id);
      if (!mounted) return;
      setState(() {
        _newIds.remove(picklist.id);
      });
      widget.onDataChanged?.call();
      refresh();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceAll('Exception: ', '')),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _openHistory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => WarehouseHistoryScreen(
          repository: widget.repository,
          showMoney: _canSeeMoney,
        ),
      ),
    );
    refresh(silent: true);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        title: const Text('Warehouse'),
        actions: [
          PopupMenuButton<String>(
            tooltip: 'Warehouse options',
            icon: const Icon(CupertinoIcons.ellipsis),
            onSelected: (value) {
              if (value == 'history') _openHistory();
            },
            itemBuilder: (context) => const [
              PopupMenuItem<String>(
                value: 'history',
                child: Row(
                  children: [
                    Icon(CupertinoIcons.time, size: 18),
                    SizedBox(width: 8),
                    Text('History'),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: AppBackground(child: _buildFillBody()),
    );
  }

  Widget _buildFillBody() {
    return FutureBuilder<List<_FillList>>(
      future: _future,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          final message = (snapshot.error?.toString() ?? '').replaceAll(
            'Exception: ',
            '',
          );
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  message.isEmpty ? 'Could not load lists.' : message,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.textLo, fontSize: 13),
                ),
                const SizedBox(height: 8),
                TextButton(onPressed: refresh, child: const Text('Retry')),
              ],
            ),
          );
        }
        final open = snapshot.data ?? const <_FillList>[];
        return RefreshIndicator(
          onRefresh: () => refresh(),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Lists to fill',
                      style: TextStyle(
                        color: AppDesign.textHi,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Text(
                    '${open.length}',
                    style: TextStyle(
                      color: AppDesign.textLo,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (open.isEmpty)
                _buildEmptyQueue()
              else
                for (final entry in open) _buildFillCard(entry),
            ],
          ),
        );
      },
    );
  }

  Widget _buildEmptyQueue() {
    return GlassCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 26),
      child: Column(
        children: [
          Icon(
            CupertinoIcons.cube_box,
            size: 30,
            color: AppDesign.textFaint,
          ),
          const SizedBox(height: 8),
          Text(
            'No lists to fill.',
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            'Lists appear here automatically when a sale is made.',
            style: TextStyle(color: AppDesign.textLo, fontSize: 12),
          ),
        ],
      ),
    );
  }

  /// One queue card, shaped like the Sales History cards: a tinted customer
  /// header, a short item summary, and one tap to start filling. Quantities
  /// only here; prices and totals live on the fill screen and in History.
  Widget _buildFillCard(_FillList entry) {
    final picklist = entry.picklist;
    final items = entry.items;
    final shown = items.take(3).toList();
    final shortId = picklist.id.length >= 4
        ? picklist.id.substring(0, 4).toUpperCase()
        : picklist.id.toUpperCase();
    final countLabel = '${items.length} item${items.length == 1 ? '' : 's'}';
    final headerFill = AppDesign.blue.withValues(
      alpha: AppDesign.isDark ? 0.16 : 0.07,
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: GlassCard(
        padding: EdgeInsets.zero,
        radius: AppDesign.radiusCardSm,
        onTap: () => _openPicklist(picklist),
        border: _newIds.contains(picklist.id)
            ? Border.all(
                color: AppDesign.warning.withValues(alpha: 0.55),
                width: 1.3,
              )
            : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(12, 9, 12, 9),
              decoration: BoxDecoration(
                color: headerFill,
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(AppDesign.radiusCardSm),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          picklist.customerName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppDesign.textHi,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${formatPicklistDate(picklist.createdAt)} · '
                          '$countLabel',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_newIds.contains(picklist.id)) ...[
                    const _NewBadge(),
                    const SizedBox(width: 6),
                  ],
                  if (picklist.saleId != null) ...[
                    Tooltip(
                      message: 'Auto-created from a POS sale',
                      child: Icon(
                        CupertinoIcons.bag,
                        size: 13,
                        color: AppDesign.isDark
                            ? AppDesign.accent
                            : AppDesign.blue,
                      ),
                    ),
                    const SizedBox(width: 5),
                  ],
                  Text(
                    'WL-$shortId',
                    style: TextStyle(
                      color: AppDesign.isDark
                          ? AppDesign.accent
                          : AppDesign.blue,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'List actions',
                    padding: EdgeInsets.zero,
                    splashRadius: 18,
                    icon: Icon(
                      CupertinoIcons.ellipsis,
                      size: 18,
                      color: AppDesign.textLo,
                    ),
                    onSelected: (value) {
                      if (value == 'delete') _deletePicklist(picklist);
                    },
                    itemBuilder: (context) => const [
                      PopupMenuItem<String>(
                        value: 'delete',
                        child: Row(
                          children: [
                            Icon(CupertinoIcons.trash, size: 18),
                            SizedBox(width: 8),
                            Text('Delete list'),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Column(
                children: [
                  if (items.isEmpty)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'No products on this list.',
                        style: TextStyle(
                          color: AppDesign.textLo,
                          fontSize: 11.5,
                        ),
                      ),
                    )
                  else
                    for (final item in shown)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2.5),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                item.productName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: AppDesign.textHi,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              _qtyLabel(item),
                              style: TextStyle(
                                color: AppDesign.textLo,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                  if (items.length > shown.length)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          '+${items.length - shown.length} more',
                          style: TextStyle(
                            color: AppDesign.textLo,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Divider(height: 1, thickness: 1, color: AppDesign.stroke),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 7, 10, 7),
              child: Row(
                children: [
                  PicklistStatusChip(status: picklist.status),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Tap to fill',
                      textAlign: TextAlign.right,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: AppDesign.isDark
                            ? AppDesign.accent
                            : AppDesign.blue,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    CupertinoIcons.chevron_right,
                    color: AppDesign.textFaint,
                    size: 17,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One open list and its lines, cached for the queue card.
class _FillList {
  final Picklist picklist;
  final List<PicklistItem> items;

  const _FillList(this.picklist, this.items);
}

String _qtyLabel(PicklistItem item) {
  final unit = (item.unit == null || item.unit!.isEmpty) ? '' : ' ${item.unit}';
  return '${item.requestedQty}$unit';
}

/// The NEW pill on a queue card that arrived while the picker was watching.
class _NewBadge extends StatelessWidget {
  const _NewBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppDesign.warning.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(AppDesign.radiusPill),
        border: Border.all(color: AppDesign.warning.withValues(alpha: 0.45)),
      ),
      child: Text(
        'NEW',
        style: TextStyle(
          color: AppDesign.warning,
          fontSize: 9.5,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}
