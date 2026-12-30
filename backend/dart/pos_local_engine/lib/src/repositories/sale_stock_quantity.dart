import 'package:pos_core/pos_core.dart';
import 'package:sqflite/sqflite.dart';

/// The line keeps its billed factor. Stock uses the current factor for the
/// same named unit, falling back to the original factor if it was removed.
Future<int> currentSaleUnitFactor(
  DatabaseExecutor txn,
  Map<String, Object?> line,
) async {
  final stored = (line['unit_factor_milliunits'] as num?)?.toInt() ?? 1000;
  final text = (line['quantity_text'] as String? ?? '').trim();
  final label = text
      .replaceFirst(RegExp(r'^\s*[\d.,]+\s*'), '')
      .trim()
      .toLowerCase();
  if (label.isEmpty) return stored;
  final rows = await txn.query(
    'products',
    columns: ['unit', 'pack_units_json'],
    where: 'id = ?',
    whereArgs: [line['product_id']],
    limit: 1,
  );
  if (rows.isEmpty) return stored;
  final packs = Product.packUnitsFromJson(rows.single['pack_units_json']);
  final labels = [
    rows.single['unit'] as String? ?? '',
    for (final p in packs) p.unit,
  ];
  for (var i = 0; i < labels.length; i++) {
    if (labels[i].trim().toLowerCase() == label) {
      return Product.unitFactorMilliunitsForChain(i, packs);
    }
  }
  return stored;
}
