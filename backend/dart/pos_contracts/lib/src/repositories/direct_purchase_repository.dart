import 'package:pos_core/inventory.dart';

/// Direct purchases: an immediate buy-and-stock transaction with no
/// purchase-order step and no supplier requirement.
///
/// [createPurchase] is the single atomic boundary: purchase header + lines +
/// a POSTED `stock_operations` header of kind PURCHASE_RECEIPT + the
/// PURCHASE_RECEIPT movements + `store_inventory` balance updates + audit +
/// the sync outbox entry — all in one transaction, all or nothing. The
/// purchase aggregate is the SOLE outbox owner for its stock posting.
///
/// A posted purchase is immutable, like a receipt: corrections are new
/// purchases, never edits.
abstract class DirectPurchaseRepository {
  /// Posts a direct purchase into [storeId]: header + lines + stock
  /// operation + movements + balance updates + audit + outbox — atomically.
  ///
  /// Every [DirectPurchaseLineInput] must name an existing active product
  /// with a positive quantity and a non-negative unit cost. Product name
  /// and unit are snapshotted from the catalogue at post time.
  ///
  /// [paymentMethod] is the settlement vocabulary shared with sales
  /// ('CASH', 'BANK', 'LOAN').
  ///
  /// [purchaseId] is an optional caller-supplied idempotency key: posting
  /// the same id twice returns the existing purchase instead of
  /// duplicating stock. When omitted a fresh id is issued — repeat
  /// purchases of identical items are legitimate and must not merge, so
  /// callers that need retry safety (the confirm screen) supply the key.
  ///
  /// The full request is durably recorded before the transaction runs, so
  /// an app restart can recover it through [recoverPendingPurchases].
  Future<DirectPurchase> createPurchase({
    required String storeId,
    required String paymentMethod,
    required List<DirectPurchaseLineInput> lines,
    String? notes,
    String? purchaseId,
    required String userId,
  });

  /// Resolves every durably recorded purchase intent against committed
  /// state — call after an app restart (or whenever the flow opens) so a
  /// purchase interrupted between commit and UI acknowledgement is
  /// recognized instead of duplicated.
  ///
  /// This is a READ-ONLY classification: it never deletes records.
  /// Intents whose purchase already committed come back in
  /// [DirectPurchaseRecovery.committed] and stay recorded until the caller
  /// delivers the outcome and calls [discardPendingPurchase]; intents
  /// whose transaction never committed come back in
  /// [DirectPurchaseRecovery.pending] and can be retried through
  /// [createPurchase] with the same purchaseId and payload — an identical
  /// retry returns the existing transaction, a conflicting one is rejected.
  Future<DirectPurchaseRecovery> recoverPendingPurchases();

  /// Drops a recorded intent the cashier chose not to post (or that was
  /// just posted and acknowledged). Unknown ids are ignored.
  Future<void> discardPendingPurchase(String purchaseId);

  /// Purchases, newest first, optionally filtered by store.
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  });

  /// One purchase with its lines, or null when the id is unknown.
  Future<DirectPurchase?> getPurchase(String id);

  /// Purchase lines for one purchase, in line order.
  Future<List<DirectPurchaseLine>> getPurchaseLines(String purchaseId);

  /// Cost per ONE smallest stock unit, in cost_mm, of the most recent
  /// purchase line for [productId] across direct purchases (newest by
  /// `purchased_at`, then `created_at`) and posted purchase receipts
  /// (receipt lines always bill the biggest unit; a NULL
  /// `unit_factor_milliunits` means the same). An exact timestamp tie
  /// resolves to the direct purchase. Returns null when the product has
  /// no purchase history. Used to pre-fill purchase prices.
  Future<int?> lastUnitCostPerSmallestUnitMm(String productId);

  /// Round 4 G1: corrects a mis-entered purchase. Owner rules: an edit that
  /// would make stock negative is BLOCKED; the whole edit commits in one
  /// transaction (stock deltas, average cost, replaced lines, revision row,
  /// workers' pay adjustment, outbox entry — all or nothing).
  ///
  /// [expectedEditCount] is the stale-edit guard: when the purchase's
  /// `edit_count` differs (another device edited it first) the call is
  /// refused. The permission is exactly the one [createPurchase] uses.
  ///
  /// [storeId] moves the purchase to another store when given (old stock
  /// out at the old store, new stock in at the new one); null keeps it.
  /// [notes] replaces the header notes when given. The lines REPLACE the
  /// purchase's lines entirely — new line ids are generated on the device
  /// and travel in the outbox payload.
  Future<DirectPurchase> editPurchase({
    required String purchaseId,
    required List<DirectPurchaseLineInput> lines,
    String? storeId,
    String? notes,
    required int expectedEditCount,
    required String userId,
  });

  /// Purchase-edit revisions of one purchase, oldest first — the
  /// "Changes" tab of the purchase preview.
  Future<List<PurchaseRevision>> getPurchaseRevisions(String purchaseId);

  /// Round 6 M13: what a void of this purchase would take back, and who
  /// already took the goods when its store is short.
  Future<PurchaseVoidCheck> purchaseVoidCheck(String purchaseId);

  /// Asks the owner to void a purchase. Throws [PurchaseVoidBlocked] when
  /// its goods are already sold.
  Future<void> requestPurchaseVoid(
    String purchaseId, {
    required String reason,
    required String userId,
  });

  /// Owner only: takes the goods, their cost and the workers' pay back.
  Future<void> voidPurchase(
    String purchaseId, {
    required String reason,
    required String userId,
  });

  /// Owner only: decides the waiting request [requestId].
  Future<void> approvePurchaseVoid(String requestId, {required String userId});
  Future<void> rejectPurchaseVoid(String requestId, {required String userId});

  /// Purchases whose void still waits for the owner, oldest request first.
  Future<List<DirectPurchase>> pendingPurchaseVoids();
}
