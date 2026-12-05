import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import 'purchase_items_screen.dart';

/// Mutable state shared by the three Direct Purchase steps: the item rows
/// from Purchase Items, the receiving store from Select Store, and the
/// payment method chosen on Payment & Review.
///
/// The draft lives for exactly one flow session — the draft itself is never
/// persisted, but the repository durably records the purchase intent at
/// confirm time so a restart can recover it.
/// [purchaseId] is generated lazily on first use so every confirm retry of
/// the same draft converges on one idempotent server/local write instead of
/// double-posting stock.
class DirectPurchaseDraft {
  /// The editable line rows owned by this draft. PurchaseItemsScreen mutates
  /// this list directly (Add Item appends); the draft disposes every row.
  final List<PurchaseItemRow> rows = [PurchaseItemRow()];

  /// Receiving store chosen on step 2.
  Store? store;

  /// Settlement method code ('CASH' / 'BANK' / 'LOAN'), same vocabulary as
  /// sales. Null until the cashier picks one on step 3; kept on the draft
  /// so the choice survives back/forward navigation through the flow.
  String? paymentMethod;

  String? _purchaseId;

  /// Stable idempotency key for this draft's purchase. Generated once and
  /// reused by every confirm attempt.
  String get purchaseId => _purchaseId ??= const Uuid().v4();

  void dispose() {
    for (final row in rows) {
      row.dispose();
    }
  }
}
