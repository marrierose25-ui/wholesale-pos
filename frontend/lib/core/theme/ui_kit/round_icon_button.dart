import 'package:material_ui/material_ui.dart';

import '../app_design.dart';
import 'phone_kit.dart';

/// Round 40×40 icon (or text-label) button used in the shared top bar and
/// for trailing actions (print, ⋮, refresh). White circle, 1 px border and a
/// soft shadow; the icon is 18 px.
class RoundIconButton extends StatelessWidget {
  final IconData? icon;
  final String? label;
  final String tooltip;
  final VoidCallback? onTap;

  const RoundIconButton({
    super.key,
    this.icon,
    this.label,
    required this.tooltip,
    this.onTap,
  }) : assert(icon != null || label != null);

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final child = Container(
      width: AppDesign.roundIconButtonSize,
      height: AppDesign.roundIconButtonSize,
      alignment: Alignment.center,
      decoration: isPhone(context) ? null : BoxDecoration(
        shape: BoxShape.circle,
        color: AppDesign.card,
        border: Border.all(color: AppDesign.fieldBorder),
        boxShadow: AppDesign.pillShadow,
      ),
      child: icon != null
          ? Icon(icon, size: 18, color: AppDesign.textStrong)
          : Text(
              label!,
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
    );

    return Semantics(
      button: true,
      enabled: enabled,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Opacity(opacity: enabled ? 1 : 0.45, child: child),
          ),
        ),
      ),
    );
  }
}
