import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

/// Loads and caches the bundled print fonts once.
///
/// Every PDF text style uses Noto Sans as its base and Noto Sans Ethiopic as
/// its fallback, because customer and product names are often Amharic and the
/// built-in PDF fonts print boxes for them.
class PrintFonts {
  PrintFonts._();

  static pw.Font? _regular;
  static pw.Font? _bold;
  static pw.Font? _ethiopicRegular;
  static pw.Font? _ethiopicBold;

  static bool get isLoaded => _regular != null;

  static Future<void> ensureLoaded() async {
    if (_regular != null) return;
    final ByteData regular = await rootBundle.load(
      'assets/print_fonts/NotoSans-Regular.ttf',
    );
    final ByteData bold = await rootBundle.load(
      'assets/print_fonts/NotoSans-Bold.ttf',
    );
    final ByteData ethRegular = await rootBundle.load(
      'assets/print_fonts/NotoSansEthiopic-Regular.ttf',
    );
    final ByteData ethBold = await rootBundle.load(
      'assets/print_fonts/NotoSansEthiopic-Bold.ttf',
    );
    _regular = pw.Font.ttf(regular);
    _bold = pw.Font.ttf(bold);
    _ethiopicRegular = pw.Font.ttf(ethRegular);
    _ethiopicBold = pw.Font.ttf(ethBold);
  }

  static pw.Font get regular => _regular!;
  static pw.Font get bold => _bold!;
  static pw.Font get ethiopicRegular => _ethiopicRegular!;
  static pw.Font get ethiopicBold => _ethiopicBold!;

  static pw.ThemeData themeData() => pw.ThemeData.withFont(
    base: regular,
    bold: bold,
    fontFallback: [ethiopicRegular, ethiopicBold],
  );

  /// Shared text style: Noto Sans base + Noto Sans Ethiopic fallback.
  static pw.TextStyle textStyle({
    double fontSize = 9,
    bool isBold = false,
    PdfColor? color,
  }) => pw.TextStyle(
    font: isBold ? bold : regular,
    fontBold: bold,
    fontWeight: isBold ? pw.FontWeight.bold : pw.FontWeight.normal,
    fontFallback: [ethiopicRegular, ethiopicBold],
    fontSize: fontSize,
    color: color,
  );
}
