import 'package:pos_core/pos_core.dart';

/// One row of the bulk-orders report: the order plus its derived totals.
class BulkOrderReportRow {
  final BulkOrder order;
  final int itemsTotalMinorUnits;
  final int workersTotalMinorUnits;
  final int paidMinorUnits;
  final int balanceMinorUnits;

  const BulkOrderReportRow({
    required this.order,
    required this.itemsTotalMinorUnits,
    required this.workersTotalMinorUnits,
    required this.paidMinorUnits,
    required this.balanceMinorUnits,
  });
}

/// Aggregate + per-order rows for the Bulk orders report tab.
class BulkOrderReport {
  final int orderCount;
  final int itemsTotalMinorUnits;
  final int workersPaidMinorUnits;
  final int unpaidBalanceMinorUnits;
  final List<BulkOrderReportRow> rows;

  const BulkOrderReport({
    required this.orderCount,
    required this.itemsTotalMinorUnits,
    required this.workersPaidMinorUnits,
    required this.unpaidBalanceMinorUnits,
    required this.rows,
  });
}

/// Bulk orders: large sales paid later. The owner CHECKs an order (it then
/// counts as revenue on the check day), RELEASEs it (workers may tick rows
/// taken) and notes what was paid. Payments and refunds never move the
/// drawer, and workers' price is never revenue or customer credit.
abstract class BulkOrderRepository {
  /// Orders, optionally filtered by status and searched by customer name,
  /// phone or order number.
  Future<List<BulkOrder>> list({String? status, String? search});

  /// One order with its lines, takes and payments plus derived totals.
  Future<BulkOrder> get(String id);

  /// Creates (unchecked, unreleased OPEN order) or edits one. The creator
  /// may edit while unchecked; after CHECK only the owner may. A line's
  /// quantity can never drop below taken + cancelled; a taken line cannot
  /// be deleted (cancel it instead). Throws "Refund needed: <amount>"
  /// when the edit over-collects and no refund accompanies it;
  /// [refundMethod] ('CASH', 'BANK' or 'BOTH' with [refundCashMinor] of it in
  /// cash; owner only) writes the refund rows.
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
  });

  /// Customers on the owner's bulk-order list, with open orders and owed.
  Future<List<BulkCustomer>> listBulkCustomers();

  /// All live faktur cities.
  Future<List<FakturCity>> listCities();

  /// Owner: creates or renames a faktur city.
  Future<FakturCity> saveCity({
    String? id,
    required String name,
    required String userId,
  });

  /// Owner: deletes a faktur city (refused while customers use it).
  Future<void> deleteCity(String cityId, {required String userId});

  /// Owner: moves a bulk customer to another city.
  Future<void> moveBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  });

  /// Owner: whether this customer's new fakturs use the discount prices.
  Future<void> setBulkCustomerDiscount(
    String customerId, {
    required bool on,
    required String userId,
  });

  /// Owner: adds a saved customer to the faktur list in [cityId].
  Future<void> addBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  });

  /// Owner: removes a customer from the bulk-order list (refused while the
  /// customer has open orders).
  Future<void> removeBulkCustomer(String customerId, {required String userId});

  /// Owner: unlocks workers' take ticks.
  Future<void> release(String orderId, {required String userId});

  Future<void> archive(String orderId, {required String userId});

  Future<void> setRestMoved(String orderId, bool moved, {required String userId});

  /// Owner: relocks take ticks; takes already made stay.
  Future<void> unrelease(String orderId, {required String userId});

  /// TAKE: moves [quantityMilliunits] (billed unit) out of the order's
  /// store, one stock operation + one outbox entry. Owner or a user with
  /// the `bulk_orders_take` tick; the order must be released.
  Future<void> take({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  });

  /// RETURN: owner only; puts taken quantity back at the line's cost.
  Future<void> untake({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  });

  /// Owner: payment belongs to one faktur, also one in history.
  Future<String> payFaktur({
    required String orderId,
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required bool full,
    required String userId,
  });

  /// Owner: takes back a payment that was typed wrong, also in history. It is
  /// owed again and no money moves. Undoing it twice counts once.
  Future<void> undoPayment(String paymentId, {required String userId});

  /// Owner or `bulk_orders_take`: writes a LATER take row for the untaken
  /// quantity of each chosen live line (all lines when [lineIds] is null).
  Future<void> leaveForPickup({
    required String orderId,
    List<String>? lineIds,
    required String userId,
  });

  /// Owner: cancels [quantitiesMilliunits] (billed unit, per line id) of
  /// untaken quantity; null/empty cancels every line's untaken part.
  /// [refundMethod] is required when something was paid, and always for ቀሪ እቃ
  /// goods: 'CASH', 'BANK' and 'BOTH' ([refundCashMinor] of it in cash) give
  /// back the value of ቀሪ እቃ goods, and at most what was paid for other goods;
  /// 'REST' gives no money back. Cash leaves the open shift's drawer.
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
  });

  /// Checked orders whose check time falls in [from, to).
  Future<BulkOrderReport> report({
    required DateTime from,
    required DateTime to,
  });
}
