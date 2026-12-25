import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'typography.dart';
import '../ui_kit/phone_kit.dart';

/// Rounded KPI tile (Task 3.1, restyled in Round 3 to mockups 16/29): tinted
/// rounded-square icon, label, bold tabular value, and an optional caption
/// (e.g. "▲ 12% vs last week" in green/red). [captionWidget] overrides the
/// plain caption when a caller needs custom styling.
class KpiTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final String? caption;
  final Widget? captionWidget;
  final Color? accent;
  final VoidCallback? onTap;

  const KpiTile({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    this.caption,
    this.captionWidget,
    this.accent,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) {
      return PhoneRow(
        label,
        plain: true,
        value: value,
        sub: caption,
        onTap: onTap,
      );
    }
    final tint = accent ?? AppDesign.primary;
    final tile = Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        border: Border.all(color: AppDesign.cardBorder),
        boxShadow: AppDesign.softCardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  color: tint.withValues(alpha: AppDesign.isDark ? 0.22 : 0.12),
                ),
                child: Icon(icon, size: 15, color: tint),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 2,
                  softWrap: true,
                  style: TextStyle(
                    color: AppDesign.textMuted,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    fontFamily: AppDesign.fontBody,
                    height: 1.2,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              maxLines: 1,
              style: DataTypography.kpiValue.copyWith(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                color: AppDesign.textStrong,
              ),
            ),
          ),
          if (captionWidget != null)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: captionWidget!,
            )
          else if (caption != null)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: _KpiCaption(caption!),
            ),
        ],
      ),
    );
    if (onTap == null) return tile;
    return Semantics(
      button: true,
      child: Pressable(onTap: onTap, child: tile),
    );
  }
}

/// Plain caption line. A leading "▲"/"▼" (or "+"/"-" percent) is coloured
/// green for up and red for down.
class _KpiCaption extends StatelessWidget {
  final String text;
  const _KpiCaption(this.text);

  @override
  Widget build(BuildContext context) {
    final trimmed = text.trimLeft();
    Color? tone;
    if (trimmed.startsWith('▲') || trimmed.startsWith('+')) {
      tone = AppDesign.amountGreen;
    } else if (trimmed.startsWith('▼') || trimmed.startsWith('-')) {
      tone = AppDesign.amountRed;
    }
    return Text(
      text,
      maxLines: 2,
      softWrap: true,
      style: DataTypography.caption.copyWith(
        color: tone ?? AppDesign.textMuted,
        fontWeight: tone != null ? FontWeight.w600 : FontWeight.w400,
      ),
    );
  }
}

/// KPI grid: 2 columns on phones, 3 on medium widths and 4 on wide screens,
/// chosen from the available width with [LayoutBuilder] (never a platform
/// check).
class KpiGrid extends StatelessWidget {
  final List<Widget> children;
  final double spacing;

  const KpiGrid({
    super.key,
    required this.children,
    this.spacing = 10,
  });

  static int columnsForWidth(double width) {
    if (width >= 900) return 4;
    if (width >= 600) return 3;
    return 2;
  }

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) return PhoneStats(children);
    return LayoutBuilder(
      builder: (context, constraints) {
        return TileRows(
          children,
          columns: columnsForWidth(constraints.maxWidth),
          gap: spacing,
        );
      },
    );
  }
}

/// Tiles in rows of [columns], all equally high in a row. A row that is not
/// full shares the width, so no gap is left beside it.
class TileRows extends StatelessWidget {
  final List<Widget> tiles;
  final int columns;
  final double gap;
  const TileRows(this.tiles, {super.key, required this.columns, this.gap = 12});

  @override
  Widget build(BuildContext context) => Column(
    children: [
      for (var i = 0; i < tiles.length; i += columns)
        Padding(
          padding: EdgeInsets.only(top: i == 0 ? 0 : gap),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var j = i; j < i + columns && j < tiles.length; j++) ...[
                  if (j > i) SizedBox(width: gap),
                  Expanded(child: tiles[j]),
                ],
              ],
            ),
          ),
        ),
    ],
  );
}
