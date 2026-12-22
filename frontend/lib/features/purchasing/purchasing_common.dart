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
