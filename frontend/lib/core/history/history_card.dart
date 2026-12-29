import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../theme/app_design.dart';
import '../theme/ui_kit/ui_kit.dart';
import 'history_models.dart';

/// "16:05" for today, otherwise "17 Dec · 16:05".
String formatHistoryTime(DateTime time, {DateTime? now}) {
  final ref = now ?? DateTime.now();
  final hh = time.hour.toString().padLeft(2, '0');
  final mm = time.minute.toString().padLeft(2, '0');
  final sameDay =
      time.year == ref.year && time.month == ref.month && time.day == ref.day;
  if (sameDay) return '$hh:$mm';
  return '${time.day} ${_monthShort[time.month - 1]} · $hh:$mm';
}

/// "Wednesday, 17 Dec 2026".
String formatHistoryDay(DateTime day) {
  final weekday = _weekdays[day.weekday - 1];
  return '$weekday, ${day.day} ${_monthShort[day.month - 1]} ${day.year}';
}

const List<String> _weekdays = [
  'Monday',
  'Tuesday',
  'Wednesday',
  'Thursday',
  'Friday',
  'Saturday',
  'Sunday',
];

const List<String> _monthShort = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// History entry card: tinted header with the party initial,
/// name, sub line, doc number and time; up to two item lines; chips and the
/// total in the footer. Voided entries show a grey struck total and a red
/// void note.
class HistoryCard extends StatelessWidget {
  final HistoryEntry entry;
  final VoidCallback? onTap;
  final DateTime? now;

  const HistoryCard({super.key, required this.entry, this.onTap, this.now});

  Color get _totalColor => switch (entry.totalTone) {
    HistoryTotalTone.green => AppDesign.amountGreen,
    HistoryTotalTone.amber => AppDesign.amountAmber,
    HistoryTotalTone.red => AppDesign.amountRed,
    HistoryTotalTone.greyStruck => AppDesign.textMuted,
  };

  /// The phone's card: a blue strip with the name and time, one line per item
  /// with its amount, then the chips and the total.
  Widget _phoneCard() {
    final where = [
      entry.docNo,
      entry.partySub,
    ].where((t) => t.trim().isNotEmpty).join(' · ');
    final lines = entry.lines.take(3).toList();
    final extra = entry.lines.length - lines.length;
    final showAmount = entry.lines.any((l) => l.amountMinor != null);
    final small = AppDesign.body(
      color: AppDesign.textSecondary,
      fontSize: 12.5,
    );
    final body = <Widget>[
      if (lines.isNotEmpty)
        Table(
          columnWidths: const {
            0: FlexColumnWidth(),
            1: MinColumnWidth(IntrinsicColumnWidth(), FractionColumnWidth(.35)),
            2: MinColumnWidth(IntrinsicColumnWidth(), FractionColumnWidth(.35)),
          },
          children: [
            for (final line in lines)
              TableRow(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      line.label,
                      style: AppDesign.body(
                        color: AppDesign.textStrong,
                        fontSize: 14,
                        weight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 4, 0, 4),
                    child: Text(
                      line.qtyText,
                      textAlign: TextAlign.right,
                      style: small.copyWith(fontSize: 13),
                    ),
                  ),
                  if (showAmount)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 4, 0, 4),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Text(
                          line.amountMinor == null
                              ? '—'
                              : formatMoney(line.amountMinor!),
                          style: AppDesign.data(
                            fontSize: 14,
                            weight: FontWeight.w600,
                            color: line.amountMinor == null
                                ? AppDesign.textMuted
                                : AppDesign.textStrong,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      if (extra > 0) _more(extra),
      ..._rest(),
      ..._progress(),
      if (entry.chips.isNotEmpty || entry.totalMinor != null)
        Padding(
          padding: EdgeInsets.only(top: lines.isEmpty ? 0 : 10),
          child: Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: phoneChips(entry.chips),
                ),
              ),
              if (entry.totalMinor != null) ...[
                const SizedBox(width: 8),
                _TotalText(
                  text: formatMoney(entry.totalMinor!),
                  struck: entry.totalTone == HistoryTotalTone.greyStruck,
                  color: _totalColor,
                ),
              ],
            ],
          ),
        ),
      if (entry.voidNote != null) _voidNote(),
    ];
    // Unlike other cards, a history entry stays a rounded card on a phone.
    return Material(
      color: AppDesign.card,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: AppDesign.historyStrip),
      ),
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Ink(
              color: AppDesign.historyStrip,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          entry.partyName,
                          style:
                              AppDesign.body(
                                color: AppDesign.textStrong,
                                fontSize: 16,
                                weight: FontWeight.w700,
                              ).copyWith(
                                decoration: entry.partyStruck
                                    ? TextDecoration.lineThrough
                                    : null,
                              ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          formatHistoryTime(entry.time, now: now),
                          style: small.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                    ],
                  ),
                  if (where.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Text(where, style: small),
                    ),
                ],
              ),
            ),
            if (body.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 11, 16, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: body,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _more(int extra) => Padding(
    padding: const EdgeInsets.only(top: 4),
    child: Text(
      '+$extra more',
      style: TextStyle(
        color: AppDesign.link,
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        fontFamily: AppDesign.fontBody,
      ),
    ),
  );

  /// What went to ቀሪ እቃ, with where each stands.
  List<Widget> _rest() => [
    if (entry.restLines.isNotEmpty) ...[
      const SizedBox(height: 8),
      Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
        decoration: BoxDecoration(
          color: AppDesign.headerTint,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'ቀሪ እቃ',
              style: AppDesign.body(color: AppDesign.textMuted, fontSize: 12),
            ),
            for (final line in entry.restLines)
              Row(
                children: [
                  Expanded(child: _LineRow(line: line, showAmount: false)),
                  const SizedBox(width: 10),
                  StatusChip.fromData(line.status!),
                ],
              ),
          ],
        ),
      ),
    ],
  ];

  List<Widget> _progress() => [
    if (entry.progress != null) ...[
      const SizedBox(height: 10),
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          value: entry.progress!.clamp(0, 1),
          minHeight: 6,
          backgroundColor: AppDesign.hairline,
          color: entry.progress! >= 1 ? AppDesign.amountGreen : AppDesign.blue,
        ),
      ),
      if (entry.progressLabel != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            entry.progressLabel!,
            style: TextStyle(
              color: AppDesign.textMuted,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
    ],
  ];

  Widget _voidNote() => Padding(
    padding: const EdgeInsets.only(top: 6),
    child: Text(
      entry.voidNote!,
      softWrap: true,
      style: TextStyle(
        color: AppDesign.amountRed,
        fontSize: 12,
        fontWeight: FontWeight.w500,
        fontFamily: AppDesign.fontBody,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) return _phoneCard();
    final firstLines = entry.lines.take(entry.maxLines).toList();
    final extra = entry.lines.length - firstLines.length;

    final card = Container(
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: AppDesign.cardBorder),
        boxShadow: AppDesign.softCardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            color: AppDesign.headerTint,
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppDesign.chipBlueFill,
                  ),
                  child: Text(
                    entry.partyInitial,
                    style: TextStyle(
                      color: AppDesign.chipBlueText,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        entry.partyName,
                        softWrap: true,
                        style: TextStyle(
                          color: AppDesign.textStrong,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          fontFamily: AppDesign.fontBody,
                          height: 1.2,
                          decoration: entry.partyStruck
                              ? TextDecoration.lineThrough
                              : null,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        entry.partySub,
                        softWrap: true,
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                          fontFamily: AppDesign.fontBody,
                          height: 1.25,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (entry.docNo.isNotEmpty)
                      Text(
                        entry.docNo,
                        style: TextStyle(
                          color: AppDesign.link,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                    const SizedBox(height: 2),
                    Text(
                      formatHistoryTime(entry.time, now: now),
                      style: TextStyle(
                        color: AppDesign.textMuted,
                        fontSize: 11.5,
                        fontFamily: AppDesign.fontBody,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final line in firstLines)
                  _LineRow(
                    line: line,
                    showAmount: entry.lines.any((l) => l.amountMinor != null),
                  ),
                if (extra > 0) _more(extra),
                ..._rest(),
                ..._progress(),
                const SizedBox(height: 10),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final chip in entry.chips)
                            StatusChip.fromData(chip),
                        ],
                      ),
                    ),
                    // Cards about goods only have no money to show.
                    if (entry.totalMinor != null) ...[
                      const SizedBox(width: 8),
                      Flexible(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: _TotalText(
                            text: MoneyUtils.formatBr(entry.totalMinor!),
                            struck:
                                entry.totalTone == HistoryTotalTone.greyStruck,
                            color: _totalColor,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                if (entry.voidNote != null) _voidNote(),
              ],
            ),
          ),
        ],
      ),
    );

    if (onTap == null) return card;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        onTap: onTap,
        child: card,
      ),
    );
  }
}

class _LineRow extends StatelessWidget {
  final HistoryLine line;
  final bool showAmount;
  const _LineRow({required this.line, required this.showAmount});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Text(
              line.label,
              softWrap: true,
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                fontFamily: AppDesign.fontBody,
                height: 1.25,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              line.qtyText,
              textAlign: TextAlign.right,
              style: TextStyle(
                color: AppDesign.textSecondary,
                fontSize: 12.5,
                fontFamily: AppDesign.fontBody,
                height: 1.25,
              ),
            ),
          ),
          if (showAmount) ...[
            const SizedBox(width: 14),
            SizedBox(
              width: 96,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  line.amountMinor == null
                      ? '—'
                      : MoneyUtils.formatBr(line.amountMinor!),
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  softWrap: false,
                  style: AppDesign.data(
                    fontSize: 12.5,
                    weight: FontWeight.w600,
                    color: line.amountMinor == null
                        ? AppDesign.textMuted
                        : AppDesign.textStrong,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _TotalText extends StatelessWidget {
  final String text;
  final bool struck;
  final Color color;

  const _TotalText({
    required this.text,
    required this.struck,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      textAlign: TextAlign.right,
      style: AppDesign.data(
        fontSize: 16,
        weight: FontWeight.w700,
        color: color,
      ).copyWith(decoration: struck ? TextDecoration.lineThrough : null),
    );
  }
}
