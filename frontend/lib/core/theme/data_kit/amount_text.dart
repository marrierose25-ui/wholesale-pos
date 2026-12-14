import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';

import '../app_design.dart';

/// Money formatted with [MoneyUtils.formatBr], tabular figures, negative
/// amounts in the theme's error colour ([AppDesign.danger]).
class AmountText extends StatelessWidget {
  final int minorUnits;
  final double fontSize;
  final FontWeight fontWeight;
  final Color? color;
  final TextAlign textAlign;

  const AmountText(
    this.minorUnits, {
    super.key,
    this.fontSize = 13,
    this.fontWeight = FontWeight.w600,
    this.color,
    this.textAlign = TextAlign.start,
  });

  @override
  Widget build(BuildContext context) {
    final negative = minorUnits < 0;
    return Text(
      MoneyUtils.formatBr(minorUnits),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: textAlign,
      style: AppDesign.data(
        fontSize: fontSize,
        weight: fontWeight,
        color: negative ? AppDesign.danger : (color ?? AppDesign.textHi),
      ),
    );
  }
}
