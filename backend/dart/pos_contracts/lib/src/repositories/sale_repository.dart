import 'package:pos_core/sales.dart';
import 'package:pos_contracts/src/utils/date_range.dart';

/// Thrown by [SaleRepository.voidSale] and
/// [SaleRepository.approveVoidRequest] when the void would give back money the
/// customer repaid on a credit sale and the caller did not say how it goes
/// back (owner decision 2026-12-13). Ask the owner, then call again with a
/// `refund`.
class VoidRefundRequiredException implements Exception {
  /// What would be refunded, in minor units (always > 0).
  final int refundMinorUnits;

  const VoidRefundRequiredException(this.refundMinorUnits);

  @override
  String toString() =>
      'The customer already repaid part of this sale. Confirm the refund to '
      'void it.';
}

abstract class SaleRepository {
  /// Escapes LIKE wildcards so user search text matches literally.
  static String escapeLike(String value) {
    return value
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
  }

  /// Persists a completed sale.
  ///
  /// **Caller must verify the `pos` feature first.** Typically by calling
  /// [nextReceiptNumber] with the same user id, which requires the `pos`
  /// tick. This method does NOT re-check the permission — one write, one gate.
  Future<void> saveSale(Sale sale);

  /// Rewrites a completed sale in one transaction, keeping its receipt
  /// number and appending an immutable revision plus signed payment deltas.
  Future<void> editSale(SaleEdit edit, {String? userId});

  /// The sale's edits, oldest first (empty when never edited).
  Future<List<SaleRevision>> getSaleRevisions(String saleId, {String? userId});

  Future<String> nextReceiptNumber({String? userId});

  /// The money a void of this sale gives back to the customer now: what was
  /// paid for it and is not refunded yet, with what was repaid on its loan.
  /// Also with the id of a void request. 0 when no money goes back.
  Future<int> voidRefundAmount(String saleOrRequestId, {String? userId});

  /// Voids a sale and gives its money back by [refund]. Without one it goes
  /// back the way it was paid; for a repaid loan [VoidRefundRequiredException]
  /// is thrown instead and nothing changes.
  Future<void> voidSale(
    String saleId,
    String userId,
    String reason, {
    RefundWay? refund,
  });

  Future<List<Sale>> getSales({
    String? userId,
    String? searchQuery,
    DateRange? period,
    String? status,
    int? limit,
  });

  Future<List<Sale>> getRecentSales({String? userId, int limit = 5});

  Future<List<Sale>> getVoidedSalesForShift(String shiftId, {String? userId});

  Future<void> requestVoid(String saleId, String userId, String reason);

  Future<List<VoidRequest>> getPendingVoidRequests({String? userId});

  /// Approves a cashier's void request; refunds work as in [voidSale].
  Future<void> approveVoidRequest(
    String requestId,
    String ownerId, {
    RefundWay? refund,
  });

  Future<void> rejectVoidRequest(String requestId, String ownerId);

  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  });

  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  });

  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  });

  Future<int> getTodayRevenue({String? userId});

  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  });

  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  });
}
