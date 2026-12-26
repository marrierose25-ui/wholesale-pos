import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'phone_band.dart';
import 'status_chip.dart';

/// Phone layouts (Dec 2026 redesign) apply below 600 px only. Tablets and
/// computers keep the round 3 look.
bool isPhone(BuildContext context) => MediaQuery.sizeOf(context).width < 600;

/// The page's main buttons, fixed at the bottom in reach of the thumb. Null
/// on a computer, where the same buttons stay in the header.
class PhoneActionBar extends StatelessWidget {
  final List<Widget> buttons;

  /// One line above the buttons ("3 items ... 40,000 Br").
  final Widget? summary;

  const PhoneActionBar(this.buttons, {super.key, this.summary});

  static Widget? of(
    BuildContext context,
    List<Widget> buttons, {
    Widget? summary,
  }) => isPhone(context) && buttons.isNotEmpty
      ? PhoneActionBar(buttons, summary: summary)
      : null;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: AppDesign.card,
      border: Border(top: BorderSide(color: AppDesign.cardBorder)),
    ),
    padding: EdgeInsets.fromLTRB(
      16,
      10,
      16,
      10 + MediaQuery.paddingOf(context).bottom,
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (summary != null) ...[summary!, const SizedBox(height: 10)],
        Row(
          children: [
            for (var i = 0; i < buttons.length; i++) ...[
              if (i > 0) const SizedBox(width: 10),
              Expanded(child: buttons[i]),
            ],
          ],
        ),
      ],
    ),
  );
}

/// The one big number of a phone page.
class PhoneHero extends StatelessWidget {
  final String label;
  final String value;
  final String? sub;
  final Color? color;
  final Key? valueKey;
  final Widget? child;

  const PhoneHero({
    super.key,
    required this.label,
    required this.value,
    this.sub,
    this.color,
    this.valueKey,
    this.child,
  });

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    color: AppDesign.card,
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: AppDesign.body(color: AppDesign.textSecondary, fontSize: 13),
        ),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            key: valueKey,
            style: AppDesign.data(
              color: color ?? AppDesign.textStrong,
              fontSize: 32,
              weight: FontWeight.w700,
            ),
          ),
        ),
        if ((sub ?? '').isNotEmpty)
          Text(
            sub!,
            style: AppDesign.body(
              color: AppDesign.textSecondary,
              fontSize: 12.5,
            ),
          ),
        if (child != null) ...[const SizedBox(height: 14), child!],
      ],
    ),
  );
}

/// Grey line that names the rows under it.
class PhoneHeading extends StatelessWidget {
  final String text;
  final String? action;
  final VoidCallback? onAction;

  const PhoneHeading(this.text, {super.key, this.action, this.onAction});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
    child: Row(
      children: [
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 13,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
        if (action != null)
          InkWell(
            onTap: onAction,
            child: Text(
              action!,
              style: TextStyle(
                color: AppDesign.link,
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
      ],
    ),
  );
}

/// White band of full-width rows with hairlines between them.
class PhoneRows extends StatelessWidget {
  final List<Widget> children;
  const PhoneRows(this.children, {super.key});

  @override
  Widget build(BuildContext context) => Material(
    color: AppDesign.card,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(height: 1, color: AppDesign.hairline),
        for (var i = 0; i < children.length; i++) ...[
          if (i > 0) Divider(height: 1, indent: 16, color: AppDesign.hairline),
          children[i],
        ],
        Divider(height: 1, color: AppDesign.hairline),
      ],
    ),
  );
}

/// The numbers of a page: the big one on top, the others as plain rows.
class PhoneStats extends StatelessWidget {
  final Widget? hero;
  final List<Widget> rows;
  const PhoneStats(this.rows, {super.key, this.hero});

  @override
  Widget build(BuildContext context) => PhoneBand(
    child: Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?hero,
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0 || hero != null)
              Divider(height: 1, indent: 16, color: AppDesign.hairline),
            rows[i],
          ],
        ],
      ),
    ),
  );
}

/// One row: name with small text under it, amount on the right.
class PhoneRow extends StatelessWidget {
  final String title;
  final String? sub;
  final Color? subColor;
  final Key? titleKey;
  final Key? valueKey;
  final String? value;
  final String? valueSub;
  final Color? valueColor;
  final List<Widget> chips;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool struck;

  /// Grey name, for "label ... number" lines.
  final bool plain;

  const PhoneRow(
    this.title, {
    super.key,
    this.sub,
    this.subColor,
    this.titleKey,
    this.valueKey,
    this.value,
    this.valueSub,
    this.valueColor,
    this.chips = const [],
    this.leading,
    this.trailing,
    this.onTap,
    this.struck = false,
    this.plain = false,
  });

  @override
  Widget build(BuildContext context) {
    final line = struck ? TextDecoration.lineThrough : null;
    final small = AppDesign.body(
      color: AppDesign.textSecondary,
      fontSize: 12.5,
    );
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: 16,
          vertical: plain ? 11 : 12,
        ),
        child: Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 12)],
            Expanded(
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    key: titleKey,
                    style: TextStyle(
                      color: plain
                          ? AppDesign.textSecondary
                          : AppDesign.textStrong,
                      fontSize: plain ? 14 : 15,
                      fontWeight: plain ? FontWeight.w400 : FontWeight.w700,
                      fontFamily: AppDesign.fontBody,
                      decoration: line,
                    ),
                  ),
                  if ((sub ?? '').isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        sub!,
                        style: subColor == null
                            ? small
                            : small.copyWith(color: subColor),
                      ),
                    ),
                  if (chips.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Wrap(spacing: 6, runSpacing: 4, children: chips),
                    ),
                ],
              ),
            ),
            if (value != null) ...[
              const SizedBox(width: 10),
              Flexible(
                flex: 2,
                child: Align(
                  alignment: Alignment.centerRight,
                  heightFactor: 1,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          value!,
                          key: valueKey,
                          style: AppDesign.data(
                            color: struck
                                ? AppDesign.textMuted
                                : valueColor ?? AppDesign.textStrong,
                            fontSize: plain ? 14 : 15,
                            weight: FontWeight.w700,
                          ).copyWith(decoration: line),
                        ),
                      ),
                      if ((valueSub ?? '').isNotEmpty)
                        Text(valueSub!, textAlign: TextAlign.end, style: small),
                    ],
                  ),
                ),
              ),
            ],
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ] else if (onTap != null && !plain) ...[
              const SizedBox(width: 8),
              Icon(
                CupertinoIcons.chevron_right,
                size: 15,
                color: AppDesign.textMuted,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Status chips from their data, for [PhoneRow.chips].
List<Widget> phoneChips(Iterable<StatusChipData> chips) => [
  for (final c in chips) StatusChip.fromData(c),
];

/// Gives the header of a main page its button for the phone's side menu.
class PhoneMenu extends InheritedWidget {
  final VoidCallback? onOpen;

  /// What waits on the pages inside the menu.
  final int badge;

  const PhoneMenu({
    super.key,
    required this.onOpen,
    required this.badge,
    required super.child,
  });

  static PhoneMenu? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PhoneMenu>();

  @override
  bool updateShouldNotify(PhoneMenu oldWidget) =>
      (onOpen == null) != (oldWidget.onOpen == null) ||
      badge != oldWidget.badge;
}
