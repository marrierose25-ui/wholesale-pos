import '../../../shared/cost_math.dart';
import 'entities/bulk_order.dart';

/// Derived bulk-order totals. Nothing here is stored — every figure is
/// recomputed from lines, takes and payments, and mirrored exactly in SQL.
class BulkOrderTotals {
  final int itemsTotal;
  final int workersTotal;
  final int grandTotal;
  final int itemsPaid;
  final int workersPaid;
  final int itemsBalance;
  final int workersBalance;

  const BulkOrderTotals({
    required this.itemsTotal,
    required this.workersTotal,
    required this.grandTotal,
    required this.itemsPaid,
    required this.workersPaid,
    required this.itemsBalance,
    required this.workersBalance,
  });
}

/// Pure bulk-order math. Quantities are billed-unit milliunits, prices are
/// minor units per billed unit, and every product goes through BigInt
/// ([CostMath]) with round-half-up — the same rule the SQL mirrors.
abstract final class BulkOrderMath {
  /// Live (not cancelled) billed quantity of a line.
  static int activeQty(BulkOrderLine line) =>
      line.quantityMilliunits - line.cancelledMilliunits;

  /// Revenue share of one live line: `round(activeQty × unitPrice / 1000)`.
  static int lineItemsTotal(BulkOrderLine line) => CostMath.scaleByRatio(
    activeQty(line),
    line.unitPriceMinorUnits,
    1000,
  );

  /// Workers'-price share of one live line (never revenue).
  static int lineWorkersTotal(BulkOrderLine line) => CostMath.scaleByRatio(
    activeQty(line),
    line.workersPriceMinorUnits,
    1000,
  );

  /// Stock value of the live quantity at the CHECK-time cost snapshot;
  /// null when the line has no cost.
  static int? lineCost(BulkOrderLine line) {
    final costMm = line.unitCostMm;
    if (costMm == null) return null;
    return CostMath.valueMinor(
      CostMath.smallestQtyMilli(
        billingQtyMilli: activeQty(line),
        unitFactorMilli: line.unitFactorMilliunits,
      ),
      costMm,
    );
  }

  /// Smallest-unit milliunits behind [billedMilli] of this line.
  static int smallestQtyMilli(BulkOrderLine line, int billedMilli) =>
      CostMath.smallestQtyMilli(
        billingQtyMilli: billedMilli,
        unitFactorMilli: line.unitFactorMilliunits,
      );

  /// Net quantity taken of a line: Σ TAKE − Σ RETURN, in billed milliunits.
  static int taken(BulkOrderLine line, List<BulkOrderTake> takes) {
    var sum = 0;
    for (final t in takes) {
      if (t.lineId != line.id || t.orderId != line.orderId) continue;
      sum += t.isTake ? t.quantityMilliunits : -t.quantityMilliunits;
    }
    return sum;
  }

  /// Live quantity still available to take.
  static int untaken(BulkOrderLine line, List<BulkOrderTake> takes) =>
      activeQty(line) - taken(line, takes);

  static BulkOrderTotals totals(BulkOrder order) {
    var items = 0;
    var workers = 0;
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      items += lineItemsTotal(line);
      workers += lineWorkersTotal(line);
    }
    var itemsPaid = 0;
    var workersPaid = 0;
    for (final p in order.payments) {
      final sign = p.isPayment ? 1 : -1;
      itemsPaid += sign * p.itemsPartMinorUnits;
      workersPaid += sign * p.workersPartMinorUnits;
    }
    final itemsBalance = items - itemsPaid;
    final workersBalance = workers - workersPaid;
    return BulkOrderTotals(
      itemsTotal: items,
      workersTotal: workers,
      grandTotal: items + workers,
      itemsPaid: itemsPaid,
      workersPaid: workersPaid,
      itemsBalance: itemsBalance,
      workersBalance: workersBalance,
    );
  }

  /// Splits a payment [amount] across the two buckets: items first, then
  /// workers. Refuses when the remainder exceeds the workers' balance.
  static ({int itemsPart, int workersPart}) allocate(
    int amount,
    BulkOrderTotals totals,
  ) {
    final itemsPart = amount < totals.itemsBalance
        ? amount
        : totals.itemsBalance;
    final workersPart = amount - itemsPart;
    if (workersPart > totals.workersBalance) {
      throw StateError("More than the order's balance");
    }
    return (itemsPart: itemsPart, workersPart: workersPart);
  }

  /// Money already collected beyond the current totals after an edit or
  /// cancel — must be refunded before the change is accepted.
  static ({int itemsRefund, int workersRefund}) refundNeeded(
    BulkOrderTotals totals,
  ) => (
    itemsRefund: totals.itemsPaid > totals.itemsTotal
        ? totals.itemsPaid - totals.itemsTotal
        : 0,
    workersRefund: totals.workersPaid > totals.workersTotal
        ? totals.workersPaid - totals.workersTotal
        : 0,
  );

  /// NONE / PARTIAL / TAKEN across the order's live lines.
  static String fulfilment(BulkOrder order) {
    var any = false;
    var allTaken = true;
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final untakenQty = untaken(line, order.takes);
      if (untakenQty > 0) {
        any = true;
        allTaken = false;
      } else if (activeQty(line) > 0) {
        any = true;
      }
    }
    if (!any) return 'NONE';
    return allTaken ? 'TAKEN' : 'PARTIAL';
  }

  /// UNPAID / PARTIAL / PAID.
  static String paymentStatus(BulkOrderTotals totals) {
    if (totals.itemsBalance == 0 && totals.workersBalance == 0) return 'PAID';
    if (totals.itemsPaid == 0 && totals.workersPaid == 0) return 'UNPAID';
    return 'PARTIAL';
  }
}
