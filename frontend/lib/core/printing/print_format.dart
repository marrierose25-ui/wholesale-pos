/// Formats a smallest/billed milliunit quantity as a short number string
/// ("2", "1.5", "0.250").
String formatQtyMilli(int milli) {
  final sign = milli < 0 ? '-' : '';
  final abs = milli.abs();
  final whole = abs ~/ 1000;
  final frac = (abs % 1000).toString().padLeft(3, '0');
  if (frac == '000') return '$sign$whole';
  var trimmed = frac.replaceAll(RegExp(r'0+$'), '');
  if (trimmed.isEmpty) trimmed = '0';
  return '$sign$whole.$trimmed';
}

/// Formats basis points as a percentage string, e.g. 1250 -> "12.5%".
String formatBasisPoints(int? bp) {
  if (bp == null) return '—';
  final whole = bp ~/ 100;
  final frac = (bp.abs() % 100).toString().padLeft(2, '0').replaceAll(RegExp(r'0+$'), '');
  return frac.isEmpty ? '$whole%' : '$whole.$frac%';
}
