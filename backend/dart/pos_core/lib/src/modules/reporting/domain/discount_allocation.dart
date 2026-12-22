/// Splitting the header discount of one sale across its lines.
///
/// A sale can carry a shop-wide discount on the header while each line keeps
/// its own total. Revenue per line is the line total minus its fair share of
/// that header discount, and profit needs a share that sums to the discount
/// exactly — otherwise a discounted sale reports money that was never charged.
///
/// Pure Dart on purpose: the native engine and the report SQL use the same
/// rule, so the till and the web must not disagree about one sale's money.
library;

import '../../../shared/cost_math.dart';

/// Largest-remainder allocation of a header discount over the sale's lines.
abstract final class DiscountAllocation {
  /// Each line's share of [discountMinor], proportional to its total.
  ///
  /// Every line first receives `floor(lineTotal * discount / total)`. The
  /// units still unassigned (always fewer than the number of lines) then go
  /// one each to the lines with the largest remainder. A remainder that ties
  /// goes to the earlier line, so [lineTotalsMinor] must be in
  /// `sale_item_id` ascending order — the report SQL orders the same way.
  ///
  /// The shares always sum to exactly [discountMinor].
  static List<int> share({
    required List<int> lineTotalsMinor,
    required int discountMinor,
  }) {
    final count = lineTotalsMinor.length;
    if (count == 0) return const [];
    if (discountMinor <= 0) return List<int>.filled(count, 0);

    final discount = BigInt.from(discountMinor);
    var total = BigInt.zero;
    for (final lineTotal in lineTotalsMinor) {
      total += BigInt.from(lineTotal < 0 ? 0 : lineTotal);
    }
    if (total <= BigInt.zero) {
      // No line carries money, so nothing is proportional. The whole discount
      // lands on the first line so the shares still sum exactly.
      return [discountMinor, ...List<int>.filled(count - 1, 0)];
    }

    final floors = <BigInt>[];
    final remainders = <BigInt>[];
    var assigned = BigInt.zero;
    for (final lineTotal in lineTotalsMinor) {
      final scaled = BigInt.from(lineTotal < 0 ? 0 : lineTotal) * discount;
      final floor = scaled ~/ total;
      floors.add(floor);
      remainders.add(scaled - floor * total);
      assigned += floor;
    }

    var leftover = (discount - assigned).toInt();
    final order = List<int>.generate(count, (i) => i)
      ..sort((a, b) {
        final byRemainder = remainders[b].compareTo(remainders[a]);
        return byRemainder != 0 ? byRemainder : a.compareTo(b);
      });
    final shares = [for (final floor in floors) floor.toInt()];
    for (final index in order) {
      if (leftover <= 0) break;
      shares[index] += 1;
      leftover -= 1;
    }
    return shares;
  }

  /// True when [CostMath] should value this line: a line without a cost
  /// snapshot has revenue but no cost and no profit.
  static bool hasCost(int? unitCostMm) => unitCostMm != null;
}
