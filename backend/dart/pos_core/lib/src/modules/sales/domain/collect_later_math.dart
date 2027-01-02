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

  /// What the customer gets back for [qtyMilliunits] of a line worth
  /// [revenueMinor] (after its part of the sale's discount), when
  /// [cancelledMilliunits] of it were cancelled before: the worth of what was
  /// left less the worth of what is left now. So the parts always make the
  /// whole, in whatever steps the goods are cancelled. SQL
  /// `pos_pickup_cancel_core` does the same, and a faktur does too.
  static int cancelRefund({
    required int revenueMinor,
    required int orderedMilliunits,
    required int cancelledMilliunits,
    required int qtyMilliunits,
  }) {
    if (qtyMilliunits <= 0) return 0;
    int worth(int left) =>
        CostMath.scaleByRatio(left, revenueMinor, orderedMilliunits);
    final left = orderedMilliunits - cancelledMilliunits;
    return worth(left) - worth(left - qtyMilliunits);
  }
}
