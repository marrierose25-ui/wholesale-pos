import '../../../shared/cost_math.dart';

/// Shared collect-later quantity math.
///
/// A sale line is billed in the unit the cashier chose; stock and every
/// `sale_pickups.quantity_milliunits` row are in that line's SMALLEST unit.
/// The same conversions are mirrored in SQL so a till and the server derive
/// identical waiting quantities.
abstract final class CollectLaterMath {
  /// The full line quantity removed from stock at sale time, in smallest-unit
  /// milliunits. Missing numeric billing quantity means no stock line.
  static int lineOutMilliunits({
    required int? billingQuantityMilliunits,
    int? unitFactorMilliunits,
  }) =>
      CostMath.smallestQtyMilli(
        billingQtyMilli: billingQuantityMilliunits,
        unitFactorMilli: unitFactorMilliunits,
      );

  /// Converts a "Take now" quantity entered in the line's BILLED unit into
  /// smallest-unit milliunits for a PICKUP row.
  static int takeNowMilliunits({
    required int takeNowBillingMilliunits,
    int? unitFactorMilliunits,
  }) {
    if (takeNowBillingMilliunits <= 0) return 0;
    return CostMath.smallestQtyMilli(
      billingQtyMilli: takeNowBillingMilliunits,
      unitFactorMilli: unitFactorMilliunits,
    );
  }

  /// Waiting quantity left on a line. Collected + cancelled can exceed the
  /// line only through bad data; the UI never shows a negative waiting count.
  static int waitingMilliunits({
    required int lineOutMilliunits,
    required int collectedMilliunits,
    required int cancelledMilliunits,
  }) {
    final left = lineOutMilliunits -
        collectedMilliunits -
        cancelledMilliunits;
    return left > 0 ? left : 0;
  }

  static BigInt _gcd(BigInt a, BigInt b) {
    while (b != BigInt.zero) {
      final r = a % b;
      a = b;
      b = r;
    }
    return a;
  }

  /// `floor((2n + d) / 2d)` for non-negative n — round half up, the same rule
  /// [CostMath] and the SQL `round()` use for the refund shares.
  static int _roundHalfUp(BigInt n, BigInt d) =>
      ((n * BigInt.two + d) ~/ (d * BigInt.two)).toInt();

  /// D-REFUND: the cancelled quantity's share of each selected line's
  /// revenue (line revenue after its header-discount share). The exact
  /// share of line i is `revenue_i * qty_i / ordered_i`; every fraction is
  /// put over the least common denominator and the total is split by
  /// largest remainder, ties going to the earlier line — identical to the
  /// SQL `pos_pickup_cancel_core` pass 2 and to
  /// [SqflitePickupRepository]'s cancel path, so a confirm dialog can show
  /// the refund the repository will actually return.
  ///
  /// [lines] must be ordered by `sale_item_id` ascending — the same order
  /// the repositories select — so a tie resolves identically everywhere.
  static List<int> cancelRefundShares(
    List<({int revenueMinor, int qtyMilliunits, int orderedMilliunits})> lines,
  ) {
    if (lines.isEmpty) return const [];
    var den = BigInt.one;
    for (final line in lines) {
      final b = BigInt.from(line.orderedMilliunits);
      den = den * b ~/ _gcd(den, b);
    }
    final scaled = <BigInt>[
      for (final line in lines)
        BigInt.from(line.revenueMinor) *
            BigInt.from(line.qtyMilliunits) *
            (den ~/ BigInt.from(line.orderedMilliunits)),
    ];
    final total = _roundHalfUp(
      scaled.fold(BigInt.zero, (a, b) => a + b),
      den,
    );
    final shares = <int>[for (final s in scaled) (s ~/ den).toInt()];
    final remainders = <BigInt>[for (final s in scaled) s % den];
    var leftover = total - shares.fold<int>(0, (a, b) => a + b);
    final order = List<int>.generate(lines.length, (i) => i)
      ..sort((a, b) {
        final byRemainder = remainders[b].compareTo(remainders[a]);
        return byRemainder != 0 ? byRemainder : a.compareTo(b);
      });
    for (final i in order) {
      if (leftover <= 0) break;
      shares[i]++;
      leftover--;
    }
    return shares;
  }
}
