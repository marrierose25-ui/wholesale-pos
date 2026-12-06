import 'package:pos_core/inventory.dart';

/// Posted goods receipts and their history. A receipt is immutable once
/// posted — its stock effect is the linked PURCHASE_RECEIPT operation's
/// movements, written in the same transaction as the receipt rows.
abstract class PurchaseReceiptRepository {
  /// Posts a receipt against [orderId]: receipt + lines + stock operation
  /// header + PURCHASE_RECEIPT movements + balance updates + order-line
  /// received projections + PO status + audit + outbox — all atomically.
  ///
  /// [storeId] must be the order's receiving store unless
  /// [destinationOverrideReason] is supplied (audited). Each
  /// [ReceiptLineInput] quantity must be positive and within the order
  /// line's outstanding quantity.
  ///
  /// [receiptId] is an optional caller-supplied idempotency key: posting
  /// the same id twice returns the existing receipt instead of duplicating
  /// stock.
  Future<PurchaseReceipt> postReceipt({
    required String orderId,
    required String storeId,
    required List<ReceiptLineInput> lines,
    String? destinationOverrideReason,
    String? notes,
    String? receiptId,
    required String userId,
  });

  /// Receipts for an order, newest first.
  Future<List<PurchaseReceipt>> getReceiptsForOrder(String orderId);

  /// All receipts, newest first, optionally filtered by store.
  Future<List<PurchaseReceipt>> getReceipts({
    String? storeId,
    int limit = 200,
    int offset = 0,
  });

  /// Receipt lines for one receipt.
  Future<List<PurchaseReceiptLine>> getReceiptLines(String receiptId);
}
