import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_design.dart';

/// Shared field decoration used across the purchasing forms.
InputDecoration purchasingInputDecoration(String hint) => InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(color: AppDesign.textLo.withValues(alpha: 0.5)),
      filled: true,
      fillColor: AppDesign.cardSoft,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        borderSide: BorderSide(color: AppDesign.stroke),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        borderSide: BorderSide(color: AppDesign.stroke),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        borderSide: BorderSide(color: AppDesign.accent),
      ),
    );

/// Card container matching the inventory list rows.
class PurchasingCard extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  const PurchasingCard({super.key, required this.child, this.onTap});

  @override
  Widget build(BuildContext context) {
    final card = Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppDesign.card,
        borderRadius: BorderRadius.circular(AppDesign.radiusCard),
        border: Border.all(color: AppDesign.stroke),
        boxShadow: AppDesign.cardShadow(),
      ),
      child: child,
    );
    if (onTap == null) return card;
    return Pressable(onTap: onTap, child: card);
  }
}
