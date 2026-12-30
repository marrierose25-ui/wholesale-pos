import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  test('smallest unit and large amounts use the same rounding rules', () {
    final small = WarehouseQuantity.forSale(
      billedMilliunits: 1000,
      unitFactorMilliunits: 1250,
      billedUnitAvailable: true,
      smallestUnit: true,
    );
    expect((small.qty, small.scale, small.billedUnit), (1250, 1000, false));
    final large = WarehouseQuantity.forSale(
      billedMilliunits: 2147483500,
      unitFactorMilliunits: 1000,
      billedUnitAvailable: false,
    );
    expect((large.qty, large.scale), (2147484, 1));
  });
  test('warehouse quantities retain exact fractions and whole unit labels', () {
    for (final (billed, factor, expected, scale, useBilled) in [
      (1500, 1000, 1500, 1000, false),
      (2500, 1000, 2500, 1000, false),
      (1250, 1000, 1250, 1000, false),
      (300, 1000, 300, 1000, false),
      (1500, 12000, 18, 1, false),
      (2500, 12000, 30, 1, false),
      (1250, 12000, 15, 1, false),
      (300, 12000, 3600, 1000, false),
      (1250, 10000, 12500, 1000, false),
      (3000, 12000, 3, 1, true),
    ]) {
      final result = WarehouseQuantity.forSale(
        billedMilliunits: billed,
        unitFactorMilliunits: factor,
        billedUnitAvailable: true,
      );
      expect(
        (result.qty, result.scale, result.billedUnit),
        (expected, scale, useBilled),
        reason: '$billed at $factor',
      );
    }
  });
}
