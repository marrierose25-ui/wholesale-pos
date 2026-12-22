import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

/// CostMath: cost-per-smallest-unit (cost_mm) and per-unit price
/// conversions. All math is BigInt internally with round-half-up results
/// as int — the web build has 53-bit ints, so products of large values
/// must never go through double.
void main() {
  group('costMmFromBilled', () {
    test('Carton(24) at 2400.00 bills the same per-piece cost as Piece at 100.00',
        () {
      // 2400.00 = 240000 minor units per Carton; factor 24000 milliunits.
      expect(CostMath.costMmFromBilled(240000, 24000), 10000000);
      // 100.00 = 10000 minor units per Piece; factor 1000 milliunits.
      expect(CostMath.costMmFromBilled(10000, 1000), 10000000);
    });

    test('single-unit product: cost_mm is minor units scaled by 1000', () {
      expect(CostMath.costMmFromBilled(500, 1000), 500000);
      expect(CostMath.costMmFromBilled(0, 1000), 0);
    });

    test('rounds half up, not to nearest-even or truncation', () {
      // 9 * 1e6 / 16000 = 562.5 -> 563.
      expect(CostMath.costMmFromBilled(9, 16000), 563);
      // 130000 * 1e6 / 12000 = 10833333.33 -> 10833333.
      expect(CostMath.costMmFromBilled(130000, 12000), 10833333);
      // Exact .5 boundary on the other side stays up: 1 * 1e6 / 32 = 31250.
      expect(CostMath.costMmFromBilled(1, 32), 31250);
    });

    test('products beyond 2^53 stay exact (BigInt, no double)', () {
      // (2^53 + 1) * 1e6 / 1000 = 9007199254740993000 — a double cannot
      // represent the intermediate product; only BigInt math is exact.
      expect(
        CostMath.costMmFromBilled(9007199254740993, 1000),
        9007199254740993000,
      );
    });

    test('rejects a non-positive factor', () {
      expect(() => CostMath.costMmFromBilled(100, 0), throwsArgumentError);
      expect(() => CostMath.costMmFromBilled(100, -5), throwsArgumentError);
    });
  });

  group('priceForUnitMinor', () {
    test('converts cost_mm back to a billed-unit price in minor units', () {
      // cost_mm 10^7 per Piece: Carton(24) -> 240000 minor (2400.00),
      // Piece -> 10000 minor (100.00).
      expect(CostMath.priceForUnitMinor(10000000, 24000), 240000);
      expect(CostMath.priceForUnitMinor(10000000, 1000), 10000);
    });

    test('rounds half up', () {
      // 250 * 2000 / 1e6 = 0.5 -> 1; 249 * 2000 / 1e6 = 0.498 -> 0.
      expect(CostMath.priceForUnitMinor(250, 2000), 1);
      expect(CostMath.priceForUnitMinor(249, 2000), 0);
      // 1 * 1000 / 1e6 = 0.001 -> 0.
      expect(CostMath.priceForUnitMinor(1, 1000), 0);
    });

    test('large values stay exact', () {
      // 2^53 cost_mm at factor 1e6 -> 2^53 minor units exactly.
      expect(
        CostMath.priceForUnitMinor(9007199254740992, 1000000),
        9007199254740992,
      );
    });

    test('rejects a non-positive factor', () {
      expect(() => CostMath.priceForUnitMinor(100, 0), throwsArgumentError);
    });
  });

  group('valueMinor', () {
    test('qty milliunits at cost_mm gives minor units, half up', () {
      // 24 units at R$100.00/unit (cost_mm 10^7) = R$2400.00 = 240000 minor.
      expect(CostMath.valueMinor(24000, 10000000), 240000);
      // 8 units at R$111.111111 avg = R$888.888888 -> 88889 minor.
      expect(CostMath.valueMinor(8000, 11111111), 88889);
      // 1 unit (1000 milli) at 500 mm = 0.5 minor -> 1; 499 mm -> 0.
      expect(CostMath.valueMinor(1000, 500), 1);
      expect(CostMath.valueMinor(1000, 499), 0);
    });

    test('large values stay exact', () {
      // qty 2^40 milliunits at cost_mm 2^40 -> product ~2^80, far past
      // double precision; BigInt keeps it exact.
      // 2^40 * 2^40 / 10^6 = 2^80/10^6 ≈ 1.2089e18 — the intermediate
      // product (~1.2e24) overflows double; BigInt keeps it exact.
      expect(
        CostMath.valueMinor(1099511627776, 1099511627776),
        1208925819614629175,
      );
    });
  });

  group('newAverage', () {
    test("Umer's example: 8 @100 + 10 @120 -> 111.11 per unit", () {
      // cost_mm per smallest unit: R$100 -> 10^7, R$120 -> 1.2*10^7.
      final avg = CostMath.newAverage(8000, 10000000, 10000, 12000000);
      expect(avg, 11111111); // R$111.111111 -> displays 111.11
    });

    test('first stock sets the average to the inbound cost', () {
      expect(CostMath.newAverage(0, null, 5000, 7000000), 7000000);
      expect(CostMath.newAverage(-100, 5000000, 5000, 7000000), 7000000);
      expect(CostMath.newAverage(8000, null, 2000, 9000000), 9000000);
    });

    test('later purchases move the average by value', () {
      // 100 units @ R$10 then 100 @ R$20 -> R$15.
      var avg = CostMath.newAverage(0, null, 100000, 10000000);
      avg = CostMath.newAverage(100000, avg, 100000, 20000000);
      expect(avg, 15000000);
      // Small top-up barely moves it.
      avg = CostMath.newAverage(100000, avg, 1000, 50000000);
      // (100000*15e6 + 1000*50e6) / 101000 = 15,346,534.65 -> 15346535
      expect(avg, 15346535);
    });

    test('rounds half up', () {
      // (1000*1 + 1000*2) / 2000 = 1.5 -> 2.
      expect(CostMath.newAverage(1000, 1, 1000, 2), 2);
    });
  });

  group('scaleByRatio', () {
    test('rescales a cost inversely to a unit-factor change', () {
      // 10 cartons x 24 pcs @ R$1.00/pc: cost_mm 10^6 per piece... use
      // cost_mm 1000000 (R$1.00). Factor 24000 -> 12000 halves stock, so
      // cost per piece doubles to keep value: 1000000 * 24000 / 12000.
      expect(CostMath.scaleByRatio(1000000, 24000, 12000), 2000000);
      // And back.
      expect(CostMath.scaleByRatio(2000000, 12000, 24000), 1000000);
    });

    test('rounds half up and rejects bad denominators', () {
      expect(CostMath.scaleByRatio(1, 1, 2), 1); // 0.5 -> 1
      expect(CostMath.scaleByRatio(1, 1, 3), 0); // 0.333 -> 0
      expect(() => CostMath.scaleByRatio(1, 1, 0), throwsArgumentError);
      expect(() => CostMath.scaleByRatio(1, 1, -2), throwsArgumentError);
    });
  });

  test('costMmFromBilled and priceForUnitMinor round-trip through the chain',
      () {
    // Bought 2400.00 per Carton(24): per-piece cost_mm, then back to a
    // Piece price and a Carton price — both exact.
    const costMm = 10000000;
    expect(CostMath.priceForUnitMinor(costMm, 1000), 10000);
    expect(CostMath.priceForUnitMinor(costMm, 24000), 240000);
    // And a Piece-billed purchase price converts to the same cost_mm.
    expect(CostMath.costMmFromBilled(10000, 1000), costMm);
  });
}
