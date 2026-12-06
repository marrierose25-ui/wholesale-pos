import 'package:pos_core/inventory.dart';

/// Input for one purchase-order line at create/update time.
class PurchaseOrderLineInput {
  final String productId;
  final int orderedMilliunits;
  final int unitCostMinorUnits;
  final String? description;

  const PurchaseOrderLineInput({
    required this.productId,
    required this.orderedMilliunits,
    required this.unitCostMinorUnits,
    this.description,
  });
}

/// Purchase orders: draft → ordered → partially/fully received, or
/// cancelled. Purchase orders never move stock — only posted receipts do.
/// Only DRAFT orders are editable; once ordered, lines and costs freeze.
abstract class PurchaseOrderRepository {
  Future<List<PurchaseOrder>> getOrders({
    String? supplierId,
    PurchaseOrderStatus? status,
    int limit = 200,
    int offset = 0,
  });

  Future<PurchaseOrder> getOrder(String id);

  /// Creates a DRAFT order. The supplier must be live (not archived); the
  /// receiving store must exist. At least one line with positive ordered
  /// quantity and non-negative unit cost is required.
  Future<PurchaseOrder> createOrder({
    required String supplierId,
    required String storeId,
    required List<PurchaseOrderLineInput> lines,
    String? notes,
    required String userId,
  });

  /// Replaces a DRAFT order's header fields and lines wholesale.
  /// Rejected once the order leaves DRAFT.
  Future<PurchaseOrder> updateDraftOrder({
    required String id,
    String? supplierId,
    String? storeId,
    List<PurchaseOrderLineInput>? lines,
    String? notes,
    required String userId,
  });

  /// DRAFT → ORDERED. Lines and costs become immutable.
  Future<PurchaseOrder> submitOrder({required String id, required String userId});

  /// Cancels an order. DRAFT/ORDERED cancel outright; PARTIALLY_RECEIVED
  /// keeps its posted receipts and cancels only the outstanding remainder.
  /// Terminal states cannot be cancelled. [reason] is optional context
  /// recorded in the audit trail when supplied.
  Future<PurchaseOrder> cancelOrder({
    required String id,
    String? reason,
    required String userId,
  });
}
