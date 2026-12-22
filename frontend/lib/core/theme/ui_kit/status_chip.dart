import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// Tone of a [StatusChip] / [StatusChipData].
enum StatusTone { green, blue, amber, red, grey, purple }

/// Plain data form of a status chip (used by history entries).
class StatusChipData {
  final String text;
  final StatusTone tone;

  const StatusChipData(this.text, {this.tone = StatusTone.grey});
}

/// Small rounded status pill (e.g. "Cash", "Credit", "Voided").
class StatusChip extends StatelessWidget {
  final String text;
  final StatusTone tone;

  const StatusChip(this.text, {super.key, this.tone = StatusTone.grey});

  StatusChip.fromData(StatusChipData data, {super.key})
    : text = data.text,
      tone = data.tone;

  static (Color fill, Color text) colorsFor(StatusTone tone) {
    switch (tone) {
      case StatusTone.green:
        return (AppDesign.chipGreenFill, AppDesign.chipGreenText);
      case StatusTone.blue:
        return (AppDesign.chipBlueFill, AppDesign.chipBlueText);
      case StatusTone.amber:
        return (AppDesign.chipAmberFill, AppDesign.chipAmberText);
      case StatusTone.red:
        return (AppDesign.chipRedFill, AppDesign.chipRedText);
      case StatusTone.grey:
        return (AppDesign.chipGreyFill, AppDesign.chipGreyText);
      case StatusTone.purple:
        return (AppDesign.chipPurpleFill, AppDesign.chipPurpleText);
    }
  }

  @override
  Widget build(BuildContext context) {
    final (fill, textColor) = colorsFor(tone);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        text,
        maxLines: 1,
        style: TextStyle(
          color: textColor,
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          fontFamily: AppDesign.fontBody,
          height: 1.2,
        ),
      ),
    );
  }
}
