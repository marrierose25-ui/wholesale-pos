import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// Labelled field container: small label above a 46 px rounded box with the
/// field fill and a 1 px border.
class FieldBox extends StatelessWidget {
  final String label;
  final Widget child;
  final String? trailingLabel;

  const FieldBox({
    super.key,
    required this.label,
    required this.child,
    this.trailingLabel,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  color: AppDesign.textSecondary,
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ),
            if (trailingLabel != null)
              Text(
                trailingLabel!,
                style: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 11.5,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
          ],
        ),
        const SizedBox(height: 5),
        Container(
          constraints: const BoxConstraints(minHeight: AppDesign.fieldHeight),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: AppDesign.fieldFill,
            borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
            border: Border.all(color: AppDesign.fieldBorder),
          ),
          child: child,
        ),
      ],
    );
  }
}
