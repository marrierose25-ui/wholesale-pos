import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../core/history/history.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';

/// True when [take] gave goods that already waited in ቀሪ እቃ.
bool isPickupTake(BulkOrder order, BulkOrderTake take) =>
    take.isTake &&
    order.takes.any(
      (later) =>
          later.isLater &&
          later.lineId == take.lineId &&
          !take.createdAt.isBefore(later.createdAt),
    );

String _qty(BulkOrderLine line, int milli) =>
    '${MoneyUtils.milliunitsToString(milli)} ${line.unitLabel ?? ''}'.trim();

/// "10 bag · 6 given · 4 refunded", or only "10 bag" when all were given.
String _cardQty(BulkOrder order, BulkOrderLine line, int givenThatDay) {
  if (givenThatDay == line.quantityMilliunits) {
    return _qty(line, givenThatDay);
  }
  // A card of a refund tells what was given before it.
  final given = givenThatDay > 0
      ? givenThatDay
      : BulkOrderMath.taken(line, order.takes);
  String n(int milli) => MoneyUtils.milliunitsToString(milli);
  return [
    _qty(line, line.quantityMilliunits),
    if (given > 0) '${n(given)} given',
    if (line.cancelledMilliunits > 0) '${n(line.cancelledMilliunits)} refunded',
  ].join(' · ');
}

/// Whether some of what [line] sent to ቀሪ እቃ was refunded there.
bool _refundedInPickup(BulkOrder order, BulkOrderLine line) {
  var rest = -BulkOrderMath.leftForPickup(line, order.takes);
  for (final t in order.takes) {
    if (t.lineId != line.id) continue;
    if (t.isLater) rest += t.quantityMilliunits;
    if (isPickupTake(order, t)) rest -= t.quantityMilliunits;
  }
  return rest > 0 && line.cancelledMilliunits > 0;
}

/// One card for each day of [order] in [range]: what Warehouse gave, or with
/// [pickup] what was given or refunded from ቀሪ እቃ.
List<HistoryEntry> fakturGiveEntries(
  BulkOrder order,
  DateRange range, {
  required bool pickup,
  String chip = 'Faktur',
}) {
  // Per day: when it last changed, and the quantity given of each line.
  final days = <DateTime, ({DateTime last, Map<String, int> given})>{};
  void add(DateTime at, String lineId, int milli) {
    if (at.isBefore(range.start) || !at.isBefore(range.end)) return;
    final t = toAddisAbabaTime(at);
    final day = DateTime(t.year, t.month, t.day);
    final old = days[day];
    days[day] = (
      last: old == null || t.isAfter(old.last) ? t : old.last,
      given: {
        ...?old?.given,
        lineId: (old?.given[lineId] ?? 0) + milli,
      },
    );
  }

  for (final take in order.takes) {
    if (take.isTake && isPickupTake(order, take) == pickup) {
      add(take.createdAt, take.lineId, take.quantityMilliunits);
    }
  }
  if (pickup) {
    for (final line in order.lines) {
      // shortcut: a refund keeps no time of its own, so the line's last
      // change is its day; give refunds their own row if that must be exact.
      if (!line.isDeleted &&
          _refundedInPickup(order, line) &&
          !order.takes.any(
            (t) => t.lineId == line.id && isPickupTake(order, t),
          )) {
        add(line.updatedAt, line.id, 0);
      }
    }
  }
  final entries = <HistoryEntry>[];
  final customer = (order.customerName ?? '').trim();
  final name = customer.isEmpty ? order.numberLabel : customer;
  for (final MapEntry(key: day, value: (:last, :given)) in days.entries) {
    final lines = [
      for (final l in order.lines)
        if (given.containsKey(l.id)) l,
    ];
    entries.add(
      HistoryEntry(
        id: 'faktur_${order.id}_${day.toIso8601String()}',
        partyName: name,
        partyInitial: name.characters.first.toUpperCase(),
        partySub: '',
        docNo: order.numberLabel,
        time: last,
        day: day,
        lines: [
          for (final l in lines)
            HistoryLine(
              label: l.productNameSnapshot,
              qtyText: _cardQty(order, l, given[l.id]!),
            ),
        ],
        chips: [StatusChipData(chip, tone: StatusTone.purple)],
        searchText: [
          name,
          order.numberLabel,
          for (final l in lines) l.productNameSnapshot,
        ].join(' ').toLowerCase(),
        filterKeys: {'faktur', if (pickup) 'rest'},
      ),
    );
  }
  return entries;
}

/// The whole faktur behind a history card: what was bought, given, refunded
/// and is left of every item, and each time goods were given.
class FakturGiveDetail extends StatelessWidget {
  final BulkOrder order;
  final HistoryEntry entry;

  const FakturGiveDetail({super.key, required this.order, required this.entry});

  @override
  Widget build(BuildContext context) {
    final lines = [
      for (final l in order.lines)
        if (!l.isDeleted) l,
    ];
    int given(BulkOrderLine l) => BulkOrderMath.taken(l, order.takes);
    int left(BulkOrderLine l) => BulkOrderMath.untaken(l, order.takes);
    final moves = [...order.takes]
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    String what(BulkOrderTake t) => t.isLater
        ? 'Sent to ቀሪ እቃ'
        : t.isReturn
        ? 'Returned'
        : isPickupTake(order, t)
        ? 'Given from ቀሪ እቃ'
        : 'Given by warehouse';
    return HistoryPreviewScaffold(
      title: entry.docNo,
      chips: entry.chips,
      details: [
        HistoryDetail('Customer', entry.partyName),
        HistoryDetail('Date', formatHistoryDay(entry.day)),
      ],
      tabs: [
        HistoryTab(
          'Items',
          (_) => LinesTable(
            rowCount: lines.length,
            phoneBreakpoint: 640,
            columns: const [
              LinesTableColumn('Item', flex: 5),
              LinesTableColumn('Bought', width: 110, align: TextAlign.right),
              LinesTableColumn('Given', width: 110, align: TextAlign.right),
              LinesTableColumn('Refunded', width: 110, align: TextAlign.right),
              LinesTableColumn('Left', width: 110, align: TextAlign.right),
            ],
            cells: (i) {
              final l = lines[i];
              return [
                LineItemCell(l.productNameSnapshot),
                LineAmountCell(_qty(l, l.quantityMilliunits), bold: false),
                LineAmountCell(_qty(l, given(l)), bold: false),
                LineAmountCell(
                  _qty(l, l.cancelledMilliunits),
                  bold: false,
                  color: l.cancelledMilliunits > 0 ? AppDesign.amountRed : null,
                ),
                LineAmountCell(_qty(l, left(l)), bold: false),
              ];
            },
            phoneRow: (i) {
              final l = lines[i];
              return LineItemCell(
                '${i + 1}. ${l.productNameSnapshot}',
                sub:
                    'Bought ${_qty(l, l.quantityMilliunits)} · '
                    'Given ${_qty(l, given(l))} · '
                    'Refunded ${_qty(l, l.cancelledMilliunits)} · '
                    'Left ${_qty(l, left(l))}',
              );
            },
          ),
        ),
        HistoryTab(
          'By time',
          (_) => KitCard(
            child: Column(
              children: [
                for (final t in moves)
                  if (lines.where((l) => l.id == t.lineId).firstOrNull
                      case final l?)
                    SummaryRow(
                      [
                        '${what(t)} · ${formatAddisDateTime(t.createdAt)}',
                        if ((t.createdByName ?? '').trim().isNotEmpty)
                          t.createdByName!.trim(),
                      ].join(' · '),
                      '${l.productNameSnapshot} '
                      '${_qty(l, t.quantityMilliunits)}',
                    ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
