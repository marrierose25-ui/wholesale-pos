import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../app_design.dart';

/// Semantic colour for an [AmountText].
enum AmountTone {
  /// Negative amounts red, otherwise the explicit `color` or text colour.
  auto,
  green,
  amber,
  red,
  grey,
  muted,
}

/// Money formatted with [MoneyUtils.formatBr], tabular figures, negative
/// amounts in the theme's error colour ([AppDesign.danger]). Optional [tone]
/// picks a Round 3 money colour; [strike] renders a struck-through voided
/// total.
class AmountText extends StatelessWidget {
  final int minorUnits;
  final double fontSize;
  final FontWeight fontWeight;
  final Color? color;
  final TextAlign textAlign;
  final AmountTone tone;
  final bool strike;

  const AmountText(
    this.minorUnits, {
    super.key,
    this.fontSize = 13,
    this.fontWeight = FontWeight.w600,
    this.color,
    this.textAlign = TextAlign.start,
    this.tone = AmountTone.auto,
    this.strike = false,
  });

  @override
  Widget build(BuildContext context) {
    final negative = minorUnits < 0;
    final Color resolved = switch (tone) {
      AmountTone.auto =>
        negative ? AppDesign.danger : (color ?? AppDesign.textHi),
      AmountTone.green => AppDesign.amountGreen,
      AmountTone.amber => AppDesign.amountAmber,
      AmountTone.red => AppDesign.amountRed,
      AmountTone.grey => AppDesign.textMuted,
      AmountTone.muted => AppDesign.textMuted,
    };
    return Text(
      MoneyUtils.formatBr(minorUnits),
      maxLines: 1,
      softWrap: false,
      textAlign: textAlign,
      style: AppDesign.data(
        fontSize: fontSize,
        weight: fontWeight,
        color: resolved,
      ).copyWith(decoration: strike ? TextDecoration.lineThrough : null),
    );
  }
}
