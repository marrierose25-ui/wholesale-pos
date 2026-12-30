import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/history/history.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import 'picklist_detail_screen.dart';

/// Warehouse history on the shared history engine:
/// one card per list with the customer, its items (qty | amount), a status
/// chip (Waiting / Partly given / Done) and the total. Read-only.
class WarehouseHistoryScreen extends StatelessWidget {
  final PicklistRepository repository;
  final BulkOrderRepository? bulkOrders;
  final bool showMoney;
  final User? currentUser;

  const WarehouseHistoryScreen({
    super.key,
    required this.repository,
    this.bulkOrders,
    this.showMoney = false,
    this.currentUser,
  });

  @override
  Widget build(BuildContext context) {
    return HistoryScreen(
      title: 'Warehouse history',
      source: WarehouseHistorySource(
        repository,
        bulkOrders: bulkOrders,
        showMoney: showMoney,
        currentUser: currentUser,
      ),
      searchHint: 'Search customer or item',
      emptyText: 'No warehouse lists in this period',
    );
  }
}

class WarehouseHistorySource implements HistorySource {
  final PicklistRepository repository;
  final BulkOrderRepository? bulkOrders;
  final bool showMoney;
  final User? currentUser;

  WarehouseHistorySource(
    this.repository, {
    this.bulkOrders,
    this.showMoney = false,
    this.currentUser,
  });

  final Map<String, Picklist> _byId = {};
  final Map<String, int> _totals = {};

  @override
  List<HistoryFilter> get filters => [
    const HistoryFilter('waiting', 'Waiting'),
    const HistoryFilter('partial', 'Partly given'),
    const HistoryFilter('done', 'Done'),
    if (bulkOrders != null) const HistoryFilter('faktur', 'Faktur'),
  ];

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    final lists = await repository.getPicklists();
    final inRange = [
      for (final p in lists)
        if (!p.createdAt.isBefore(range.start) &&
            p.createdAt.isBefore(range.end))
          p,
    ];
    final items = await Future.wait(
      inRange.map((p) => repository.getItems(p.id)),
    );
    _byId.clear();
    _totals.clear();
    final entries = [
      for (var i = 0; i < inRange.length; i++) _entry(inRange[i], items[i]),
    ];
    final bulk = bulkOrders;
    if (bulk != null) {
      for (final order in await bulk.list()) {
        final days = <DateTime, List<BulkOrderTake>>{};
        for (final take in order.takes) {
          final isPickup = order.takes.any(
            (later) =>
                later.isLater &&
                later.lineId == take.lineId &&
                !take.createdAt.isBefore(later.createdAt),
          );
          if (!take.isTake ||
              isPickup ||
              take.createdAt.isBefore(range.start) ||
              !take.createdAt.isBefore(range.end)) {
            continue;
          }
          final time = toAddisAbabaTime(take.createdAt);
          days
              .putIfAbsent(DateTime(time.year, time.month, time.day), () => [])
              .add(take);
        }
        for (final day in days.entries) {
          final lines = <String, int>{};
          for (final take in day.value) {
            lines.update(
              take.lineId,
              (n) => n + take.quantityMilliunits,
              ifAbsent: () => take.quantityMilliunits,
            );
          }
          final name = (order.customerName ?? '').trim().isEmpty
              ? order.numberLabel
              : order.customerName!.trim();
          entries.add(
            HistoryEntry(
              id: 'faktur_${order.id}_${day.key.toIso8601String()}',
              partyName: name,
              partyInitial: name.characters.first.toUpperCase(),
              partySub: '',
              docNo: order.numberLabel,
              time: toAddisAbabaTime(day.value.last.createdAt),
              day: day.key,
              lines: [
                for (final line in order.lines)
                  if (lines.containsKey(line.id))
                    HistoryLine(
                      label: line.productNameSnapshot,
                      qtyText:
                          '${MoneyUtils.milliunitsToString(lines[line.id]!)} ${line.unitLabel ?? ''}'
                              .trim(),
                    ),
              ],
              chips: const [StatusChipData('Faktur', tone: StatusTone.purple)],
              searchText: [
                name,
                order.numberLabel,
                for (final line in order.lines)
                  if (lines.containsKey(line.id)) line.productNameSnapshot,
              ].join(' ').toLowerCase(),
              filterKeys: const {'faktur'},
            ),
          );
        }
      }
    }
    return entries;
  }

  HistoryEntry _entry(Picklist p, List<PicklistItem> items) {
    _byId[p.id] = p;
    final total = items.fold<int>(0, (s, i) => s + i.lineTotalMinorUnits);
    _totals[p.id] = total;
    final name = p.customerName.trim().isEmpty
        ? 'Store refill'
        : p.customerName.trim();
    final key = switch (p.status) {
      Picklist.statusCompleted => 'done',
      Picklist.statusPartial => 'partial',
      _ => 'waiting',
    };
    final chip = switch (key) {
      'done' => const StatusChipData('Done', tone: StatusTone.green),
      'partial' => const StatusChipData('Partly given', tone: StatusTone.blue),
      _ => const StatusChipData('Waiting', tone: StatusTone.amber),
    };
    final time = toAddisAbabaTime(p.createdAt);
    String qty(PicklistItem i) {
      final unit = (i.unit ?? '').trim();
      final amount = i.formatQty(i.requestedQty);
      return unit.isEmpty ? amount : '$amount $unit';
    }

    return HistoryEntry(
      id: p.id,
      partyName: name,
      partyInitial: name.characters.first.toUpperCase(),
      partySub: '${items.length} ${items.length == 1 ? 'item' : 'items'}',
      docNo: '',
      time: time,
      lines: [
        for (final i in items)
          HistoryLine(
            label: i.productName,
            qtyText: qty(i),
            amountMinor: showMoney ? i.lineTotalMinorUnits : null,
          ),
      ],
      chips: [chip],
      totalMinor: showMoney ? total : null,
      searchText: [
        name,
        for (final i in items) i.productName,
      ].join(' ').toLowerCase(),
      filterKeys: {key},
      day: DateTime(time.year, time.month, time.day),
    );
  }

  @override
  HistorySummary summarize(List<HistoryEntry> visible) {
    var total = 0;
    for (final e in visible) {
      total += _totals[e.id] ?? 0;
    }
    final fakturs = visible.where((e) => e.filterKeys.contains('faktur')).length;
    final lists = visible.length - fakturs;
    final count = [
      if (lists > 0) plural(lists, 'list'),
      if (fakturs > 0) plural(fakturs, 'faktur'),
    ].join(' · ');
    return HistorySummary([
      HistorySummaryItem(count.isEmpty ? '0 lists' : count, ''),
      if (showMoney)
        HistorySummaryItem(
          'Total',
          MoneyUtils.formatBr(total),
          tone: HistorySummaryTone.green,
        ),
    ]);
  }

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    if (entry.filterKeys.contains('faktur')) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => HistoryPreviewScaffold(
            title: entry.docNo,
            chips: entry.chips,
            details: [
              HistoryDetail('Customer', entry.partyName),
              HistoryDetail('Date', formatHistoryDay(entry.day)),
            ],
            tabs: [
              HistoryTab(
                'Items',
                (_) => KitCard(
                  child: Column(
                    children: [
                      for (final line in entry.lines)
                        SummaryRow(line.label, line.qtyText),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      return;
    }
    final p = _byId[entry.id];
    if (p == null) return;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => PicklistDetailScreen(
          repository: repository,
          picklist: p,
          canEdit: false,
          canTake: false,
          userId: currentUser?.id,
          canUndoGive: currentUser?.role == 'OWNER',
        ),
      ),
    );
  }
}
