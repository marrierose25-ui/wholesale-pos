// Extracted verbatim from the pre-Stage-6 application implementation.
// Signatures and documentation are unchanged; only the SQLite factory
// line (which belongs to the implementation package) was removed.
import 'package:pos_core/sales.dart';
import 'package:pos_contracts/src/utils/date_range.dart';

/// Thrown by [SaleRepository.voidSale] and
/// [SaleRepository.approveVoidRequest] when the void would refund money the
/// customer already repaid on a credit sale and the caller has not confirmed
/// the refund yet (owner decision 2026-12-13). Ask the owner, then call again
/// with `refundConfirmed: true`.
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

  /// R3: the sale's edits, oldest first (empty when never edited).
  Future<List<SaleRevision>> getSaleRevisions(String saleId, {String? userId});

  Future<String> nextReceiptNumber({String? userId});

  /// Voids a sale. When the customer already repaid more than the debt that
  /// survives the void, the excess is refunded from the open shift — but only
  /// with [refundConfirmed]; otherwise [VoidRefundRequiredException] is
  /// thrown and nothing changes.
  Future<void> voidSale(
    String saleId,
    String userId,
    String reason, {
    bool refundConfirmed = false,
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
    bool refundConfirmed = false,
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
