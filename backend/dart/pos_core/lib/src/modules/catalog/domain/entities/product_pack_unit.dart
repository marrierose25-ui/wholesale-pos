/// A smaller unit contained inside the product's main [Product.unit].
///
/// Units form a biggest → smallest chain: [Product.unit] is the biggest
/// (and the unit stock is counted and priced in), and each
/// [ProductPackUnit] entry describes the next-smaller unit. Entries are
/// ordered from bigger to smaller, and each [factorMilliunits] says how
/// many of *this* unit fit inside **one of the unit directly above it**,
/// scaled by 1000 — e.g. on a "Carton" product, `{unit: 'Pack',
/// factorMilliunits: 2000}` means 1 Carton = 2 Packs, and a following
/// `{unit: 'Piece', factorMilliunits: 6000}` means 1 Pack = 6 Pieces.
///
/// Internally every stored quantity (stock on hand, stock movements,
/// purchase quantities) is kept in milliunits of the **smallest** unit so
/// odd ratios like 1 piece = 1/12 carton stay exact. [factorMilliunits]
/// is never stored on its own — sale lines persist the resolved
/// `unit_factor_milliunits` (smallest-unit milliunits per 1000 billed
/// milliunits) so deduction paths need no product lookup.
class ProductPackUnit {
  final String unit;
  final int factorMilliunits;

  /// Optional sell price per this unit, in minor units. Null means "derive
  /// proportionally from the biggest unit's price" — the POS falls back to
  /// `Product.priceForUnitIndex` chain math.
  final int? priceMinorUnits;

  const ProductPackUnit({
    required this.unit,
    required this.factorMilliunits,
    this.priceMinorUnits,
  });

  Map<String, dynamic> toMap() => {
    'unit': unit,
    'factor_milliunits': factorMilliunits,
    if (priceMinorUnits != null) 'price_minor_units': priceMinorUnits,
  };

  factory ProductPackUnit.fromMap(Map<String, dynamic> map) {
    return ProductPackUnit(
      unit: map['unit'] as String? ?? '',
      factorMilliunits: (map['factor_milliunits'] as num?)?.toInt() ?? 0,
      priceMinorUnits: (map['price_minor_units'] as num?)?.toInt(),
    );
  }
}
