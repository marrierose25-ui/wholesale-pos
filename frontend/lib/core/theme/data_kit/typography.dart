import 'package:material_ui/material_ui.dart';

import '../app_design.dart';

/// Type scale for data screens (Task 3.1).
///
/// Titles 17–18, section titles 15 semibold, body 13–14. Nothing here is
/// larger than 22 px — the app bar title is the only larger text on a screen.
/// Getters (not constants) so colours track [AppDesign.setMode].
class DataTypography {
  DataTypography._();

  /// Screen-level heading inside a body: 18 / w700.
  static TextStyle get pageTitle => TextStyle(
    color: AppDesign.textHi,
    fontSize: 18,
    fontWeight: FontWeight.w700,
    fontFamily: AppDesign.fontBody,
    height: 1.2,
  );

  /// Card / section heading: 15 / w600.
  static TextStyle get sectionTitle => TextStyle(
    color: AppDesign.textHi,
    fontSize: 15,
    fontWeight: FontWeight.w600,
    fontFamily: AppDesign.fontBody,
    height: 1.25,
  );

  /// Body copy: 14.
  static TextStyle get body => TextStyle(
    color: AppDesign.textHi,
    fontSize: 14,
    fontFamily: AppDesign.fontBody,
    height: 1.35,
  );

  /// Muted body copy / empty-state line: 13.
  static TextStyle get bodyMuted => TextStyle(
    color: AppDesign.textLo,
    fontSize: 13,
    fontFamily: AppDesign.fontBody,
    height: 1.35,
  );

  /// Tile label / field label: 12.5 / w500.
  static TextStyle get label => TextStyle(
    color: AppDesign.textLo,
    fontSize: 12.5,
    fontWeight: FontWeight.w500,
    fontFamily: AppDesign.fontBody,
    height: 1.2,
  );

  /// Small caption under a tile value: 11.5 muted.
  static TextStyle get caption => TextStyle(
    color: AppDesign.textLo,
    fontSize: 11.5,
    fontFamily: AppDesign.fontBody,
    height: 1.25,
  );

  /// KPI value: 19 / w600, tabular figures.
  static TextStyle get kpiValue => TextStyle(
    color: AppDesign.textHi,
    fontSize: 19,
    fontWeight: FontWeight.w600,
    fontFamily: AppDesign.fontData,
    fontFeatures: const [FontFeature.tabularFigures()],
    height: 1.15,
  );

  /// Data-list column header: 11.5 / w600 muted.
  static TextStyle get tableHeader => TextStyle(
    color: AppDesign.textLo,
    fontSize: 11.5,
    fontWeight: FontWeight.w600,
    fontFamily: AppDesign.fontBody,
    height: 1.2,
  );

  /// Numeric cell: 13 / w500, tabular figures.
  static TextStyle get dataCell => TextStyle(
    color: AppDesign.textHi,
    fontSize: 13,
    fontWeight: FontWeight.w500,
    fontFamily: AppDesign.fontData,
    fontFeatures: const [FontFeature.tabularFigures()],
    height: 1.25,
  );

  /// List row primary text: 13.5 / w600.
  static TextStyle get rowPrimary => TextStyle(
    color: AppDesign.textHi,
    fontSize: 13.5,
    fontWeight: FontWeight.w600,
    fontFamily: AppDesign.fontBody,
    height: 1.25,
  );

  /// List row secondary line: 12 muted.
  static TextStyle get rowSecondary => TextStyle(
    color: AppDesign.textLo,
    fontSize: 12,
    fontFamily: AppDesign.fontBody,
    height: 1.25,
  );
}
