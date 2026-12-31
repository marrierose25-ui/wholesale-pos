import 'dart:convert';

/// A single queued change waiting to be pushed to a remote backend.
///
/// The outbox is a *local* concept: business tables remain the source of
/// truth, and every write also appends one of these rows inside the same
/// transaction. A background worker drains them to the cloud once a
/// [SyncBackend] is configured. Keeping the queue local means the POS keeps
/// selling with no network, and nothing is ever lost if the sync fails.
class SyncOutboxEntry {
  final String id;
  final String entityType;
  final String entityId; // id of the affected row
  final String operation; // 'UPSERT' | 'DELETE'
  final String payloadJson; // serialized aggregate (row + children)
  final DateTime createdAt;
  final DateTime? syncedAt;

  /// 'pending' while queued for push; 'quarantined' after the server
  /// permanently refused it.
  final String? status;

  /// The server's refusal reason while quarantined.
  final String? lastError;
  final DateTime? quarantinedAt;

  const SyncOutboxEntry({
    required this.id,
    required this.entityType,
    required this.entityId,
    required this.operation,
    required this.payloadJson,
    required this.createdAt,
    this.syncedAt,
    this.status,
    this.lastError,
    this.quarantinedAt,
  });

  bool get isSynced => syncedAt != null;
  bool get isQuarantined => status == 'quarantined';

  Map<String, dynamic> get payload =>
      jsonDecode(payloadJson) as Map<String, dynamic>;

  factory SyncOutboxEntry.fromMap(Map<String, Object?> map) {
    return SyncOutboxEntry(
      id: map['id'] as String,
      entityType: map['entity_type'] as String,
      entityId: map['entity_id'] as String,
      operation: map['operation'] as String,
      payloadJson: map['payload'] as String,
      createdAt: DateTime.parse(map['created_at'] as String),
      syncedAt: map['synced_at'] == null
          ? null
          : DateTime.parse(map['synced_at'] as String),
      status: map['status'] as String?,
      lastError: map['last_error'] as String?,
      quarantinedAt: map['quarantined_at'] == null
          ? null
          : DateTime.parse(map['quarantined_at'] as String),
    );
  }
}

/// Entity types written to the outbox. Kept as constants so producers and the
/// future backend agree on the vocabulary.
///
/// Two families, and the server treats them differently:
///
///   * **Ledger** ([sale], [shift], [cashMovement], [voidRequest]) is append-
///     only. The gateway stages each entity once and `pos_sync_apply` replays
///     it through the same RPCs the tills call, so a device can never restate
///     money it has already booked.
///   * **Master data** ([user], [product], [productCategory])
///     is mutable: a rename, a re-ticked permission, a collection marked
///     taken. These are re-staged on every change and applied newest-wins, so
///     the cloud copy tracks the row instead of freezing at creation.
abstract final class SyncEntities {
  static const String sale = 'sale';
  static const String shift = 'shift';
  static const String cashMovement = 'cash_movement';

  /// Asking for, approving or refusing the void of a cash movement. The
  /// movement itself is sent once and never restated, so this travels apart
  /// from it, under the movement's id.
  static const String cashVoid = 'cash_void';
  static const String voidRequest = 'void_request';
  static const String actionRequest = 'action_request';
  static const String user = 'user';
  static const String product = 'product';
  static const String picklist = 'picklist';
  static const String picklistItem = 'picklist_item';
  static const String store = 'store';
  static const String storeInventory = 'store_inventory';
  static const String productImage = 'product_image';
  static const String stockOperation = 'stock_operation';
  static const String supplier = 'supplier';
  static const String purchaseOrder = 'purchase_order';
  static const String purchaseReceipt = 'purchase_receipt';
  static const String directPurchase = 'direct_purchase';
  static const String productCategory = 'product_category';
  static const String posCustomer = 'pos_customer';
  static const String creditRepayment = 'credit_repayment';

  /// append-only collect-later ledger. Never mutable: a correction is a
  /// new PICKUP/CANCEL row, not an edit of the old one.
  static const String salePickup = 'sale_pickup';

  /// An immutable sale revision with its payment deltas and stock
  /// operation payload. Never mutable — corrections are new revisions.
  static const String saleEdit = 'sale_edit';

  /// An immutable purchase revision behind "Edit purchase".
  /// Never mutable — corrections are new revisions; the device-generated
  /// revision id is the idempotent-replay key.
  static const String purchaseEdit = 'purchase_edit';

  /// A cashier's request to void a purchase. Immutable; the
  /// owner's decision goes through pos-api, never through the outbox.
  static const String purchaseVoidRequest = 'purchase_void_request';

  /// The append-only workers' pay ledger. Earned = positive,
  /// paid = negative; the balance is the SUM.
  static const String workersPayEntry = 'workers_pay_entry';

  /// The owner's bulk-order customer list and their fixed
  /// per-product prices. Mutable master data, owner-only writes.
  static const String bulkCustomer = 'bulk_customer';
  static const String bulkCustomerPrice = 'bulk_customer_price';
  static const String fakturCity = 'faktur_city';

  /// Salesman. Items, bought prices and sales are edited in place;
  /// customers, payments and adjustments are written once.
  static const String salesmanItem = 'salesman_item';
  static const String salesmanItemCost = 'salesman_item_cost';
  static const String salesmanCustomer = 'salesman_customer';
  static const String salesmanSale = 'salesman_sale';
  static const String salesmanPayment = 'salesman_payment';
  static const String salesmanAdjustment = 'salesman_adjustment';

  /// Goods of a given Salesman sale that came back. Append-only like a
  /// pickup: a correction is a new return, never an edit.
  static const String salesmanReturn = 'salesman_return';

  /// Entities whose payload names its writer in `actor_id`.
  static const Set<String> actorStamped = {
    cashVoid,
    bulkOrder,
    bulkOrderTake,
    bulkOrderPayment,
    bulkOrderCancel,
    bulkOrderReserve,
    salePickup,
    salesmanItem,
    salesmanItemCost,
    salesmanCustomer,
    salesmanSale,
    salesmanPayment,
    salesmanAdjustment,
    salesmanReturn,
  };

  /// bulk orders. The order itself is mutable (owner edits, check,
  /// release, cancel re-stage newest-wins); takes and payments are
  /// append-only ledger rows like [salePickup].
  static const String bulkOrder = 'bulk_order';
  static const String bulkOrderTake = 'bulk_order_take';
  static const String bulkOrderReserve = 'bulk_order_reserve';
  static const String bulkOrderPayment = 'bulk_order_payment';
  static const String bulkOrderCancel = 'bulk_order_cancel';

  /// Shop print header. One mutable row, id `shop`.
  static const String shopProfile = 'shop_profile';

  /// Master data: the newest payload wins, so a later edit of the same id must
  /// replace what is already staged rather than be dropped as a duplicate.
  static const Set<String> mutable = {
    cashVoid,
    user,
    product,
    // A picklist's status and its items' taken quantities change over time as
    // warehouse workers tick stock off, so both are re-staged on every edit.
    picklist,
    picklistItem,
    // Stores and per-store stock are edited after creation (rename is not in
    // this release, but stock quantities will move), so both are mutable.
    store,
    storeInventory,
    // A product photo is its own entity: image bytes never ride the product
    // payload, and a replaced photo re-stages newest-wins like any mutable row.
    productImage,
    // A product category label; re-ticked/renamed triggers newest-wins staging.
    productCategory,
    // A stocktake moves DRAFT -> POSTED/CANCELLED, so the newest payload wins;
    // posted operations carry immutable movement rows the server applies once.
    stockOperation,
    // Suppliers archive/unarchive and orders move DRAFT -> ORDERED ->
    // receiving states; newest-wins keeps pull consumers convergent.
    supplier,
    purchaseOrder,
    purchaseReceipt,
    // A credit customer's name/phone/notes are edited in place; the newest
    // payload wins. Deletes arrive as soft-deletes inside the same payload.
    posCustomer,
    // A bulk order's lines, prices and check/release/cancel stamps change
    // in place; the newest payload wins.
    bulkOrder,
    // The bulk-order list, its price list and faktur cities are edited in place.
    bulkCustomer,
    bulkCustomerPrice,
    fakturCity,
    salesmanItem,
    salesmanItemCost,
    salesmanSale,
    // The owner edits the shop header in place; newest payload wins.
    shopProfile,
  };

  /// Payload key each entity type is filed under, so the gateway and the
  /// server-side apply agree on one shape without a per-type branch.
  static const Map<String, String> payloadKeys = {
    sale: 'sale',
    shift: 'shift',
    cashMovement: 'cash_movement',
    cashVoid: 'cash_void',
    voidRequest: 'void_request',
    actionRequest: 'action_request',
    user: 'user',
    product: 'product',
    picklist: 'picklist',
    picklistItem: 'picklist_item',
    store: 'store',
    storeInventory: 'store_inventory',
    productImage: 'product_image',
    stockOperation: 'stock_operation',
    supplier: 'supplier',
    purchaseOrder: 'purchase_order',
    purchaseReceipt: 'purchase_receipt',
    directPurchase: 'direct_purchase',
    productCategory: 'product_category',
    posCustomer: 'pos_customer',
    creditRepayment: 'credit_repayment',
    salePickup: 'sale_pickup',
    bulkOrder: 'bulk_order',
    bulkOrderTake: 'bulk_order_take',
    bulkOrderReserve: 'bulk_order_reserve',
    bulkOrderPayment: 'bulk_order_payment',
    bulkOrderCancel: 'bulk_order_cancel',
    shopProfile: 'shop_profile',
    purchaseEdit: 'purchase_edit',
    purchaseVoidRequest: 'purchase_void_request',
    workersPayEntry: 'workers_pay_entry',
    bulkCustomer: 'bulk_customer',
    bulkCustomerPrice: 'bulk_customer_price',
    fakturCity: 'faktur_city',
    salesmanItem: 'salesman_item',
    salesmanItemCost: 'salesman_item_cost',
    salesmanCustomer: 'salesman_customer',
    salesmanSale: 'salesman_sale',
    salesmanPayment: 'salesman_payment',
    salesmanAdjustment: 'salesman_adjustment',
    salesmanReturn: 'salesman_return',
  };
}

abstract final class SyncOperations {
  static const String upsert = 'UPSERT';
  static const String delete = 'DELETE';
}
