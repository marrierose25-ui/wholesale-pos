import 'package:material_ui/material_ui.dart';
import 'package:pos_core/salesman.dart';

import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';

/// "–" while the bought price has not reached this device.
String moneyOrDash(int? minor) => minor == null ? '–' : formatMoney(minor);

/// "+20 carton" / "−20 carton".
String signedQty(int milliunits, String unit) =>
    '${milliunits < 0 ? '−' : '+'}${formatQty(milliunits.abs(), unit)}';

StatusChip salesmanItemChip(int leftMilliunits) => leftMilliunits > 0
    ? const StatusChip('Selling', tone: StatusTone.green)
    : const StatusChip('Finished');

/// Where the sale is, and whether it is paid.
List<StatusChip> salesmanSaleChips(SalesmanSale s) => [
  if (s.isCancelled)
    const StatusChip('Cancelled', tone: StatusTone.red)
  else ...[
    if (s.givenAt != null)
      const StatusChip('Given', tone: StatusTone.green)
    else if (s.releasedAt != null)
      const StatusChip('Released', tone: StatusTone.blue)
    else
      const StatusChip('Saved'),
    if (s.isPaid)
      const StatusChip('Paid', tone: StatusTone.blue)
    else
      StatusChip(
        s.paid > 0 ? '${formatMoney(s.remaining)} remaining' : 'Not paid',
        tone: StatusTone.amber,
      ),
  ],
];

class SalesmanHeading extends StatelessWidget {
  final String text;
  const SalesmanHeading(this.text, {super.key});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: Text(text, style: AppDesign.typeSectionTitle),
  );
}

/// Tiles of one height: all in a row when there is room, else two per row.
class SalesmanTiles extends StatelessWidget {
  final List<Widget> tiles;
  const SalesmanTiles(this.tiles, {super.key});

  @override
  Widget build(BuildContext context) => isPhone(context)
      ? PhoneStats(tiles)
      : LayoutBuilder(
    builder: (context, box) {
      final perRow = box.maxWidth >= 700 ? tiles.length : 2;
      return Column(
        children: [
          for (var i = 0; i < tiles.length; i += perRow)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (
                      var j = i;
                      j < i + perRow && j < tiles.length;
                      j++
                    ) ...[
                      if (j > i) const SizedBox(width: 10),
                      Expanded(child: tiles[j]),
                    ],
                  ],
                ),
              ),
            ),
        ],
      );
    },
  );
}

/// Name and small text on the left, chips under it, one value on the right.
class SalesmanRow extends StatelessWidget {
  final String title;
  final String sub;
  final String value;
  final Color? valueColor;
  final bool struck;
  final List<StatusChip> chips;

  const SalesmanRow({
    super.key,
    required this.title,
    required this.sub,
    required this.value,
    this.valueColor,
    this.struck = false,
    this.chips = const [],
  });

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 11),
    child: Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LineItemCell(title, sub: sub),
              if (chips.isNotEmpty) ...[
                const SizedBox(height: 6),
                Wrap(spacing: 6, runSpacing: 4, children: chips),
              ],
            ],
          ),
        ),
        const SizedBox(width: 10),
        Text(
          value,
          style: AppDesign.data(
            fontSize: 14,
            weight: FontWeight.w700,
            color: struck
                ? AppDesign.textMuted
                : valueColor ?? AppDesign.textStrong,
          ).copyWith(decoration: struck ? TextDecoration.lineThrough : null),
        ),
      ],
    ),
  );
}

/// Phone: the page's main buttons, always in reach of the thumb.
class SalesmanBottomBar extends StatelessWidget {
  final List<Widget> buttons;
  const SalesmanBottomBar(this.buttons, {super.key});

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: AppDesign.card,
      border: Border(top: BorderSide(color: AppDesign.cardBorder)),
    ),
    padding: EdgeInsets.fromLTRB(
      12,
      10,
      12,
      10 + MediaQuery.paddingOf(context).bottom,
    ),
    child: Row(
      children: [
        for (var i = 0; i < buttons.length; i++) ...[
          if (i > 0) const SizedBox(width: 10),
          Expanded(child: buttons[i]),
        ],
      ],
    ),
  );
}
