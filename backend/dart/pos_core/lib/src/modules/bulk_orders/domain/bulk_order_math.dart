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

  /// Smallest-unit milliunits reserved by a faktur (M4). For each live line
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
  /// LATER rows are not takes (M9) and are ignored.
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

  /// True when the customer chose to take the rest of this line later (M9).
  static bool isLeftForPickup(BulkOrderLine line, List<BulkOrderTake> takes) {
    for (final t in takes) {
      if (t.isLater && t.lineId == line.id && t.orderId == line.orderId) {
        return true;
      }
    }
    return false;
  }

  /// Quantity left for pickup on this line, else 0 (M9).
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

  /// NONE / PARTIAL / TAKEN across the order's live lines. A line whose rest
  /// is left for pickup (M9) counts as fulfilled in step terms.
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
    if (totals.itemsBalance == 0 && totals.workersBalance == 0) return 'PAID';
    if (totals.itemsPaid == 0 && totals.workersPaid == 0) return 'UNPAID';
    return 'PARTIAL';
  }

  /// Older fakturs of the same customer (M7): not cancelled, strictly before
  /// [order] on `(createdAt, id)`, in oldest-first order.
  static List<BulkOrder> _olderOrders(
    BulkOrder order,
    List<BulkOrder> customerOrders,
  ) {
    final older = customerOrders.where((o) =>
        !o.isCancelled &&
        o.customerId == order.customerId &&
        (o.createdAt.isBefore(order.createdAt) ||
            (o.createdAt == order.createdAt &&
                o.id.compareTo(order.id) < 0))).toList();
    older.sort((a, b) {
      final byDate = a.createdAt.compareTo(b.createdAt);
      return byDate != 0 ? byDate : a.id.compareTo(b.id);
    });
    return older;
  }

  /// Net `PAYMENT − REFUND` on [older] made strictly before [createdAt].
  static int _netPaidBefore(BulkOrder older, DateTime createdAt) {
    var sum = 0;
    for (final p in older.payments) {
      if (!p.createdAt.isBefore(createdAt)) continue;
      sum += (p.isPayment ? 1 : -1) * p.amountMinorUnits;
    }
    return sum;
  }

  /// Previous balance (M7): what the customer still owed on older fakturs at
  /// the moment [order] was created — Σ older (grandTotal − payments before
  /// this faktur's createdAt).
  static int previousBalance(BulkOrder order, List<BulkOrder> customerOrders) {
    var sum = 0;
    for (final older in _olderOrders(order, customerOrders)) {
      sum += older.grandTotal - _netPaidBefore(older, order.createdAt);
    }
    return sum;
  }

  /// Net payments on older fakturs made at or after [order.createdAt].
  static int paidTowardPrevious(
    BulkOrder order,
    List<BulkOrder> customerOrders,
  ) {
    var sum = 0;
    for (final older in _olderOrders(order, customerOrders)) {
      for (final p in older.payments) {
        if (p.createdAt.isBefore(order.createdAt)) continue;
        sum += (p.isPayment ? 1 : -1) * p.amountMinorUnits;
      }
    }
    return sum;
  }

  /// Older fakturs that still had a balance at [order.createdAt], for the
  /// "left from F-00011 (17 Dec)" caption and the print.
  static List<BulkOrder> previousWithBalance(
    BulkOrder order,
    List<BulkOrder> customerOrders,
  ) =>
      _olderOrders(order, customerOrders)
          .where((older) =>
              older.grandTotal > _netPaidBefore(older, order.createdAt))
          .toList();

  /// Statement figures shown on the faktur editor, detail and print (M7).
  /// `remaining` always equals this faktur's balance + older fakturs' current
  /// balances.
  static ({int grand, int paid, int remaining}) statement(
    BulkOrder order,
    List<BulkOrder> customerOrders,
  ) {
    final grand = order.grandTotal + previousBalance(order, customerOrders);
    final ownPaid = order.itemsPaid + order.workersPaid;
    final paid = ownPaid + paidTowardPrevious(order, customerOrders);
    return (grand: grand, paid: paid, remaining: grand - paid);
  }
}
