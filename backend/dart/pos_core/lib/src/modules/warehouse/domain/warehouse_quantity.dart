/// A warehouse amount is stored in whole units or thousandths of a unit.
class WarehouseQuantity {
  final int qty;
  final int scale;
  final bool billedUnit;

  const WarehouseQuantity(this.qty, this.scale, this.billedUnit);

  factory WarehouseQuantity.forSale({
    required int billedMilliunits,
    required int unitFactorMilliunits,
    required bool billedUnitAvailable,
    bool smallestUnit = false,
  }) {
    if (!smallestUnit && billedUnitAvailable && billedMilliunits % 1000 == 0) {
      return WarehouseQuantity(billedMilliunits ~/ 1000, 1, true);
    }
    final base = (billedMilliunits * unitFactorMilliunits + 500) ~/ 1000;
    if (base % 1000 == 0) return WarehouseQuantity(base ~/ 1000, 1, false);
    if (base > 2147483000) {
      return WarehouseQuantity((base + 999) ~/ 1000, 1, false);
    }
    return WarehouseQuantity(base, 1000, false);
  }

  int get milliunits => qty * (1000 ~/ scale);
}
