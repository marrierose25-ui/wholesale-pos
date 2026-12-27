import '../../../shared/cost_math.dart';
import 'entities/bulk_order.dart';

/// Derived bulk-order totals. Nothing here is stored — every figure is
/// recomputed from lines, takes and payments, and mirrored exactly in SQL.
class BulkOrderTotals {
  final int frontTotal;
  final int frontPaid;
  final int paid;
  final int balance;
  final int overpaid;
  int get ownTotal => itemsTotal + workersTotal;
  final int itemsTotal;
  final int workersTotal;
  final int grandTotal;
  final int itemsPaid;
  final int workersPaid;
  final int itemsBalance;
  final int workersBalance;

  const BulkOrderTotals({
    this.frontTotal = 0,
    this.frontPaid = 0,
    this.paid = 0,
    this.balance = 0,
    this.overpaid = 0,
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

  /// Smallest-unit milliunits reserved by a faktur. For each live line
  /// sum `smallest-unit(quantity − cancelled)` per product; a cancelled order
  /// reserves nothing. Used to compute the reserve delta on create/edit/cancel.
  static Map<String, int> reservedByProduct(BulkOrder order) {
    if (order.isCancelled) return {};
    final reserved = <String, int>{};
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final qty = smallestQtyMilli(line, activeQty(line));
      reserved[line.productId] = (reserved[line.productId] ?? 0) + qty;
    }
    return reserved;
  }

  /// Net quantity taken of a line: Σ TAKE − Σ RETURN, in billed milliunits.
  /// LATER rows are not takes and are ignored.
  static int taken(BulkOrderLine line, List<BulkOrderTake> takes) {
    var sum = 0;
    for (final t in takes) {
      if (t.lineId != line.id || t.orderId != line.orderId) continue;
      if (t.isTake) {
        sum += t.quantityMilliunits;
      } else if (t.isReturn) {
        sum -= t.quantityMilliunits;
      }
    }
    return sum;
  }

  /// Live quantity still available to take.
  static int untaken(BulkOrderLine line, List<BulkOrderTake> takes) =>
      activeQty(line) - taken(line, takes);

  /// True when the customer chose to take the rest of this line later.
  static bool isLeftForPickup(BulkOrderLine line, List<BulkOrderTake> takes) {
    for (final t in takes) {
      if (t.isLater && t.lineId == line.id && t.orderId == line.orderId) {
        return true;
      }
    }
    return false;
  }

  /// Quantity left for pickup on this line, else 0.
  static int leftForPickup(BulkOrderLine line, List<BulkOrderTake> takes) =>
      isLeftForPickup(line, takes) ? untaken(line, takes) : 0;

  static BulkOrderTotals totals(BulkOrder order) {
    var items = 0;
    var workers = 0;
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      items += lineItemsTotal(line);
      workers += lineWorkersTotal(line);
    }
    var paid = 0;
    for (final p in order.payments) {
      paid += p.paidEffect;
    }
    final front = order.isCancelled ? 0 : order.frontBalance;
    final grand = items + workers + front;
    final itemsPaid = paid < items ? paid : items;
    final rest = paid - itemsPaid;
    final workersPaid = rest < workers ? rest : workers;
    return BulkOrderTotals(
      itemsTotal: items,
      workersTotal: workers,
      frontTotal: front,
      grandTotal: grand,
      itemsPaid: itemsPaid,
      workersPaid: workersPaid,
      frontPaid: rest - workersPaid,
      paid: paid,
      balance: order.restMovedAt != null ? 0 : (grand > paid ? grand - paid : 0),
      overpaid: paid > grand ? paid - grand : 0,
      itemsBalance: items - itemsPaid,
      workersBalance: workers - workersPaid,
    );
  }

  /// How the goods of a faktur (its revenue) are paid so far; [loan] is what
  /// is still owed for them. The three add up to the items total. Money beyond
  /// the goods (workers' price, front balance) leaves cash and bank in
  /// proportion.
  static ({int cash, int bank, int loan}) itemsTender(BulkOrder order) {
    final t = totals(order);
    var bank = 0;
    for (final p in order.payments) {
      if (!p.isCash) bank += p.paidEffect;
    }
    if (t.paid > t.itemsPaid) {
      bank = CostMath.scaleByRatio(bank, t.itemsPaid, t.paid);
    }
    return (cash: t.itemsPaid - bank, bank: bank, loan: t.itemsBalance);
  }

  /// Splits a payment [amount] across the two buckets: items first, then
  /// workers. Refuses when the remainder exceeds the workers' balance.
  static ({int itemsPart, int workersPart}) allocate(
    int amount,
    BulkOrderTotals totals,
  ) {
    if (amount < 0 || amount > totals.balance) {
      throw StateError("More than the order's balance");
    }
    final workersPart = amount < totals.workersBalance ? amount : totals.workersBalance;
    final availableForWorkers = amount - (amount < totals.itemsBalance ? amount : totals.itemsBalance);
    final workersShare = availableForWorkers < workersPart ? availableForWorkers : workersPart;
    return (itemsPart: amount - workersShare, workersPart: workersShare);
  }

  /// Money already collected beyond the current totals after an edit or
  /// cancel — must be refunded before the change is accepted.
  static int refundNeeded(BulkOrderTotals totals) => totals.overpaid;

  /// What taking [milli] of [line] off the faktur is worth, workers' part
  /// included, the way the faktur itself counts it.
  static int cancelValue(BulkOrderLine line, int milli) {
    int value(int qty) =>
        (qty * line.unitPriceMinorUnits + 500) ~/ 1000 +
        (qty * line.workersPriceMinorUnits + 500) ~/ 1000;
    final active = activeQty(line);
    return value(active) - value(active - milli);
  }

  /// NONE / PARTIAL / TAKEN across the order's live lines. A line whose rest
  /// is left for pickup counts as fulfilled in step terms.
  static String fulfilment(BulkOrder order) {
    var any = false;
    var allFulfilled = true;
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final untakenQty = untaken(line, order.takes);
      if (untakenQty > 0 && !isLeftForPickup(line, order.takes)) {
        any = true;
        allFulfilled = false;
      } else if (activeQty(line) > 0) {
        any = true;
      }
    }
    if (!any) return 'NONE';
    return allFulfilled ? 'TAKEN' : 'PARTIAL';
  }

  /// UNPAID / PARTIAL / PAID.
  static String paymentStatus(BulkOrderTotals totals) {
    if (totals.balance == 0 && totals.grandTotal > 0) return 'PAID';
    if (totals.paid == 0) return 'UNPAID';
    return 'PARTIAL';
  }

}
