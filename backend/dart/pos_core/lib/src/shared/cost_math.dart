/// Cost and price conversions for multi-unit products.
///
/// Money is integer minor units, quantities are integer milliunits, and
/// `cost_mm` is the cost of ONE smallest stock unit expressed in
/// millionths of a minor unit (see [CostMath.costMmFromBilled]). Every
/// conversion is BigInt internally — a product of two large ints exceeds
/// the web build's 53-bit safe range — and every result is an int rounded
/// half up.
abstract final class CostMath {
  /// Cost per ONE smallest unit in cost_mm: the [unitCostMinor] price of
  /// [factorMilli] smallest-unit milliunits, i.e.
  /// `round_half_up(unitCostMinor * 1,000,000 / factorMilli)`.
  ///
  /// [factorMilli] is a `unit_factor_milliunits` chain value: 1000 for
  /// the smallest unit, proportionally more for bigger units.
  static int costMmFromBilled(int unitCostMinor, int factorMilli) {
    _requirePositiveFactor(factorMilli);
    return _roundHalfUp(
      BigInt.from(unitCostMinor) * BigInt.from(1000000),
      BigInt.from(factorMilli),
    );
  }

  /// Price in minor units for [factorMilli] smallest-unit milliunits at
  /// [costMm] per smallest unit: `round_half_up(costMm * factorMilli /
  /// 1,000,000)` — the inverse direction of [costMmFromBilled].
  static int priceForUnitMinor(int costMm, int factorMilli) {
    _requirePositiveFactor(factorMilli);
    return _roundHalfUp(
      BigInt.from(costMm) * BigInt.from(factorMilli),
      BigInt.from(1000000),
    );
  }

  /// Stock value in minor units: [qtyMilli] smallest-unit milliunits at
  /// [costMm] per smallest unit, `round_half_up(qtyMilli * costMm /
  /// 1,000,000)`.
  static int valueMinor(int qtyMilli, int costMm) {
    return _roundHalfUp(
      BigInt.from(qtyMilli) * BigInt.from(costMm),
      BigInt.from(1000000),
    );
  }

  /// Smallest-unit milliunits behind a billed quantity: the line's
  /// `billing_quantity_milliunits` scaled by its `unit_factor_milliunits`
  /// (`2 cartons of 12` = 24000). A missing billed quantity is zero, and a
  /// missing, zero or 1000 factor leaves the billed quantity alone — the
  /// fallbacks the product-summary report already uses, so one line is worth
  /// the same quantity to every report.
  static int smallestQtyMilli({
    required int? billingQtyMilli,
    required int? unitFactorMilli,
  }) {
    if (billingQtyMilli == null) return 0;
    final factor = unitFactorMilli ?? 1000;
    if (factor == 0 || factor == 1000) return billingQtyMilli;
    // round_half_up below is the same as SQL's `(qty * factor + 500) / 1000`
    // integer division for the non-negative quantities this takes.
    return _roundHalfUp(
      BigInt.from(billingQtyMilli) * BigInt.from(factor),
      BigInt.from(1000),
    );
  }

  /// Moving weighted-average cost per smallest unit after [inMilli]
  /// smallest-unit milliunits arrive at [inCostMm]. [onHandMilli] is the
  /// product's total stock BEFORE the inbound quantity posts and [avgMm]
  /// its current average (null = unknown). With no stock on hand or no
  /// known average the inbound cost becomes the average outright.
  static int newAverage(
    int onHandMilli,
    int? avgMm,
    int inMilli,
    int inCostMm,
  ) {
    if (onHandMilli <= 0 || avgMm == null) return inCostMm;
    return _roundHalfUp(
      BigInt.from(onHandMilli) * BigInt.from(avgMm) +
          BigInt.from(inMilli) * BigInt.from(inCostMm),
      BigInt.from(onHandMilli + inMilli),
    );
  }

  /// `round_half_up(value * numerator / denominator)` — generic ratio
  /// scaling for values that must move inversely to a unit-factor change
  /// (e.g. `avg_cost_mm` when the biggest unit's piece count changes, so
  /// the stock's total value is unchanged). Denominator must be positive.
  static int scaleByRatio(int value, int numerator, int denominator) {
    if (denominator <= 0) {
      throw ArgumentError.value(
        denominator,
        'denominator',
        'must be greater than 0',
      );
    }
    return _roundHalfUp(
      BigInt.from(value) * BigInt.from(numerator),
      BigInt.from(denominator),
    );
  }

  /// Convert a line's original smallest-unit quantity to today's unit size.
  static int stockQty(int base, int storedFactor, int currentFactor) =>
      scaleByRatio(base, currentFactor, storedFactor);

  static void _requirePositiveFactor(int factorMilli) {
    if (factorMilli <= 0) {
      throw ArgumentError.value(
        factorMilli,
        'factorMilli',
        'must be greater than 0',
      );
    }
  }

  /// `floor(numerator / denominator + 1/2)` for denominator > 0 —
  /// round-half-up for both signs. Computed as `floor((2n + d) / 2d)`;
  /// Dart's `~/` truncates toward zero, so the floor adjustment is made
  /// explicitly for negative numerators.
  static int _roundHalfUp(BigInt numerator, BigInt denominator) {
    final n = numerator * BigInt.two + denominator;
    final d = denominator * BigInt.two;
    var q = n ~/ d;
    if (n % d != BigInt.zero && n < BigInt.zero) q -= BigInt.one;
    return q.toInt();
  }
}
