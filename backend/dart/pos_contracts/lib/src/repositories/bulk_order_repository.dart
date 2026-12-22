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
/// taken, stock leaving the store only on a tick) and records PAID
/// collections. Workers' price is collected outside the app — never
/// revenue, never drawer cash, never customer credit.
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
  /// [refundMethod] ('CASH' or 'BANK', owner only) writes the refund rows.
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
  });

  /// Customers on the owner's bulk-order list, with open orders and owed.
  Future<List<BulkCustomer>> listBulkCustomers();

  /// All live faktur cities (Round 5 C3).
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

  /// Owner: adds a saved customer to the faktur list in [cityId].
  Future<void> addBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  });

  /// Owner: removes a customer from the bulk-order list (refused while the
  /// customer has open orders).
  Future<void> removeBulkCustomer(String customerId, {required String userId});

  /// Fixed per-biggest-unit prices of one bulk-order customer.
  Future<Map<String, int>> customerPrices(String customerId);

  /// Owner: replaces the customer's fixed prices (products absent from the
  /// map go back to the normal selling price).
  Future<void> saveCustomerPrices(
    String customerId,
    Map<String, int> pricesByProduct, {
    required String userId,
  });

  /// Owner: unlocks workers' take ticks.
  Future<void> release(String orderId, {required String userId});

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

  /// Records a payment split across cash and bank (0 allowed on either
  /// side, not both). Cash lands in the caller's open shift.
  Future<void> pay({
    required String orderId,
    required int cashMinorUnits,
    required int bankMinorUnits,
    required String userId,
  });

  /// Owner confirms the Paid step. Allowed with zero cash when the whole
  /// order is on credit. Never clears a later extra payment.
  Future<void> markPaidStep(String orderId, {required String userId});

  /// Owner: one payment (cash + bank) split across the customer's open
  /// fakturs oldest first, all rows sharing one group id. Returns the group id.
  Future<String> payFaktur({
    required String customerId,
    String? upToOrderId,
    required int cashMinor,
    required int bankMinor,
    required bool full,
    required String userId,
  });

  /// Owner or `bulk_orders_take`: writes a LATER take row for the untaken
  /// quantity of each chosen live line (all lines when [lineIds] is null).
  Future<void> leaveForPickup({
    required String orderId,
    List<String>? lineIds,
    required String userId,
  });

  /// Owner: cancels [quantitiesMilliunits] (billed unit, per line id) of
  /// untaken quantity; null/empty cancels every line's untaken part.
  /// [refundMethod] ('CASH' or 'BANK') is required when the cancel leaves
  /// money collected beyond the new totals.
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    required String userId,
  });

  /// Checked orders whose check time falls in [from, to).
  Future<BulkOrderReport> report({
    required DateTime from,
    required DateTime to,
  });
}
