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

  Widget _phoneRow() {
    final where = [
      entry.docNo,
      formatHistoryTime(entry.time, now: now),
      entry.partySub,
    ].where((t) => t.trim().isNotEmpty).join(' · ');
    final shown = entry.lines.take(3).map((l) {
      final qty = l.qtyText.trim();
      return qty.isEmpty ? l.label : '${l.label} $qty';
    });
    final extra = entry.lines.length - shown.length;
    return PhoneBand(
      child: PhoneRow(
        entry.partyName,
        sub: [
          where,
          if (entry.lines.isNotEmpty)
            '${shown.join(', ')}${extra > 0 ? ' +$extra more' : ''}',
          if (entry.progressLabel != null) entry.progressLabel!,
          for (final l in entry.restLines)
            'ቀሪ እቃ: ${l.label} ${l.qtyText}, ${l.status!.text}',
          if (entry.voidNote != null) entry.voidNote!,
        ].join('\n'),
        struck: entry.partyStruck,
        value: entry.totalMinor == null ? null : formatMoney(entry.totalMinor!),
        valueColor: _totalColor,
        chips: phoneChips(entry.chips),
        onTap: onTap,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) return _phoneRow();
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
                if (extra > 0)
                  Padding(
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
                  ),
                if (entry.restLines.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 6),
                    decoration: BoxDecoration(
                      color: AppDesign.headerTint,
                      borderRadius: BorderRadius.circular(
                        AppDesign.fieldRadius,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'ቀሪ እቃ',
                          style: AppDesign.body(
                            color: AppDesign.textMuted,
                            fontSize: 12,
                          ),
                        ),
                        for (final line in entry.restLines)
                          Row(
                            children: [
                              Expanded(
                                child: _LineRow(line: line, showAmount: false),
                              ),
                              const SizedBox(width: 10),
                              StatusChip.fromData(line.status!),
                            ],
                          ),
                      ],
                    ),
                  ),
                ],
                if (entry.progress != null) ...[
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: entry.progress!.clamp(0, 1),
                      minHeight: 6,
                      backgroundColor: AppDesign.hairline,
                      color: entry.progress! >= 1
                          ? AppDesign.amountGreen
                          : AppDesign.blue,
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
                          child: _TotalText(entry: entry, color: _totalColor),
                        ),
                      ),
                    ],
                  ],
                ),
                if (entry.voidNote != null)
                  Padding(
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
                  ),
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
  final HistoryEntry entry;
  final Color color;

  const _TotalText({required this.entry, required this.color});

  @override
  Widget build(BuildContext context) {
    final struck = entry.totalTone == HistoryTotalTone.greyStruck;
    return Text(
      MoneyUtils.formatBr(entry.totalMinor!),
      textAlign: TextAlign.right,
      style: AppDesign.data(
        fontSize: 16,
        weight: FontWeight.w700,
        color: color,
      ).copyWith(decoration: struck ? TextDecoration.lineThrough : null),
    );
  }
}
