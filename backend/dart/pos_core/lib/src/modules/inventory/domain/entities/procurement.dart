/// Procurement domain: suppliers, purchase orders and goods receipts.
///
/// Money is integer minor units; quantities are integer milliunits —
/// never floating point. A [PurchaseReceipt] is immutable once posted:
/// its stock effect lives in the linked stock operation's PURCHASE_RECEIPT
/// movements, and corrections must be new documents, never edits.
library;

/// A supplier the shop buys stock from. Archiving ([archivedAt]) retires
/// the supplier from new purchase orders without breaking historical
/// orders and receipts that reference it.
class Supplier {
  final String id;
  final String name;
  final String? contactPerson;
  final String? phone;
  final String? email;
  final String? address;
  final String? notes;
  final DateTime? archivedAt;
  final String createdBy;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Supplier({
    required this.id,
    required this.name,
    this.contactPerson,
    this.phone,
    this.email,
    this.address,
    this.notes,
    this.archivedAt,
    required this.createdBy,
    required this.createdAt,
    required this.updatedAt,
  });

  bool get isArchived => archivedAt != null;

  factory Supplier.fromMap(Map<String, dynamic> map) => Supplier(
        id: map['id'] as String,
        name: map['name'] as String,
        contactPerson: map['contact_person'] as String?,
        phone: map['phone'] as String?,
        email: map['email'] as String?,
        address: map['address'] as String?,
        notes: map['notes'] as String?,
        archivedAt: map['archived_at'] == null
            ? null
            : DateTime.parse(map['archived_at'] as String),
        createdBy: map['created_by'] as String,
        createdAt: DateTime.parse(map['created_at'] as String),
        updatedAt: DateTime.parse(map['updated_at'] as String),
      );
}

enum PurchaseOrderStatus {
  /// Editable draft — no stock effect, not yet sent to the supplier.
  draft,

  /// Submitted to the supplier; lines and costs are now immutable.
  ordered,

  /// At least one receipt posted; outstanding quantity remains.
  partiallyReceived,

  /// Every ordered line fully received.
  fullyReceived,

  /// Abandoned. Drafts/ordered orders cancel outright; a partially
  /// received order keeps its posted receipts and cancels the remainder.
  cancelled,
}

/// One product line on a purchase order. [receivedMilliunits] is the
/// server-of-record projection maintained inside the receipt transaction —
/// it may never exceed [orderedMilliunits].
class PurchaseOrderLine {
  final String id;
  final String orderId;
  final String productId;
  final int lineNo;
  final String? description;
  final int orderedMilliunits;
  final int receivedMilliunits;
  final int unitCostMinorUnits;

  const PurchaseOrderLine({
    required this.id,
    required this.orderId,
    required this.productId,
    required this.lineNo,
    this.description,
    required this.orderedMilliunits,
    required this.receivedMilliunits,
    required this.unitCostMinorUnits,
  });

  int get outstandingMilliunits =>
      orderedMilliunits - receivedMilliunits;

  int get lineTotalMinorUnits =>
      (orderedMilliunits * unitCostMinorUnits / 1000).round();

  factory PurchaseOrderLine.fromMap(Map<String, dynamic> map) =>
      PurchaseOrderLine(
        id: map['id'] as String,
        orderId: map['order_id'] as String,
        productId: map['product_id'] as String,
        lineNo: (map['line_no'] as num).toInt(),
        description: map['description'] as String?,
        orderedMilliunits: (map['ordered_milliunits'] as num).toInt(),
        receivedMilliunits: (map['received_milliunits'] as num).toInt(),
        unitCostMinorUnits: (map['unit_cost_minor_units'] as num).toInt(),
      );
}

/// A purchase order header. [storeId] is the intended receiving store;
/// a receipt may only post elsewhere with an explicit audited override.
class PurchaseOrder {
  final String id;
  final String supplierId;
  final String storeId;
  final PurchaseOrderStatus status;
  final String? notes;
  final String createdBy;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? submittedAt;
  final DateTime? cancelledAt;
  final DateTime? completedAt;
  final List<PurchaseOrderLine> lines;

  const PurchaseOrder({
    required this.id,
    required this.supplierId,
    required this.storeId,
    required this.status,
    this.notes,
    required this.createdBy,
    required this.createdAt,
    required this.updatedAt,
    this.submittedAt,
    this.cancelledAt,
    this.completedAt,
    this.lines = const [],
  });

  bool get isEditable => status == PurchaseOrderStatus.draft;

  /// DB stores SNAKE_UPPER ('PARTIALLY_RECEIVED'); enum names are camelCase.
  static String _camelCase(String s) {
    final parts = s.split('_');
    return parts.first +
        parts.skip(1).map((p) => p.isEmpty ? '' : p[0].toUpperCase() + p.substring(1)).join();
  }

  /// Ordered total in minor units across all lines.
  int get totalMinorUnits => lines.fold(
        0,
        (sum, l) => sum + l.lineTotalMinorUnits,
      );

  /// Received value so far, priced at each line's ordered unit cost.
  int get receivedMinorUnits => lines.fold(
        0,
        (sum, l) =>
            sum +
            (l.receivedMilliunits * l.unitCostMinorUnits / 1000).round(),
      );

  factory PurchaseOrder.fromMap(Map<String, dynamic> map) => PurchaseOrder(
        id: map['id'] as String,
        supplierId: map['supplier_id'] as String,
        storeId: map['store_id'] as String,
        status: PurchaseOrderStatus.values.byName(
          _camelCase((map['status'] as String).toLowerCase()),
        ),
        notes: map['notes'] as String?,
        createdBy: map['created_by'] as String,
        createdAt: DateTime.parse(map['created_at'] as String),
        updatedAt: DateTime.parse(map['updated_at'] as String),
        submittedAt: map['submitted_at'] == null
            ? null
            : DateTime.parse(map['submitted_at'] as String),
        cancelledAt: map['cancelled_at'] == null
            ? null
            : DateTime.parse(map['cancelled_at'] as String),
        completedAt: map['completed_at'] == null
            ? null
            : DateTime.parse(map['completed_at'] as String),
      );
}

/// A posted goods receipt — immutable. [storeId] is where stock landed;
/// it equals the order's receiving store unless an audited override was
/// recorded in [destinationOverrideReason].
class PurchaseReceipt {
  final String id;
  final String orderId;
  final String storeId;
  final String? destinationOverrideReason;
  final String? notes;
  final String receivedBy;
  final DateTime receivedAt;
  final List<PurchaseReceiptLine> lines;

  const PurchaseReceipt({
    required this.id,
    required this.orderId,
    required this.storeId,
    this.destinationOverrideReason,
    this.notes,
    required this.receivedBy,
    required this.receivedAt,
    this.lines = const [],
  });

  factory PurchaseReceipt.fromMap(Map<String, dynamic> map) =>
      PurchaseReceipt(
        id: map['id'] as String,
        orderId: map['order_id'] as String,
        storeId: map['store_id'] as String,
        destinationOverrideReason:
            map['destination_override_reason'] as String?,
        notes: map['notes'] as String?,
        receivedBy: map['received_by'] as String,
        receivedAt: DateTime.parse(map['received_at'] as String),
      );
}

/// One received quantity against a specific order line. The unit cost is
/// snapshotted from the order line at post time so later price edits can
/// never rewrite history.
class PurchaseReceiptLine {
  final String id;
  final String receiptId;
  final String orderLineId;
  final String productId;
  final int quantityMilliunits;
  final int unitCostMinorUnits;

  const PurchaseReceiptLine({
    required this.id,
    required this.receiptId,
    required this.orderLineId,
    required this.productId,
    required this.quantityMilliunits,
    required this.unitCostMinorUnits,
  });

  factory PurchaseReceiptLine.fromMap(Map<String, dynamic> map) =>
      PurchaseReceiptLine(
        id: map['id'] as String,
        receiptId: map['receipt_id'] as String,
        orderLineId: map['order_line_id'] as String,
        productId: map['product_id'] as String,
        quantityMilliunits: (map['quantity_milliunits'] as num).toInt(),
        unitCostMinorUnits:
            (map['unit_cost_minor_units'] as num).toInt(),
      );
}

/// Caller-supplied receipt input: which order line and how much of its
/// outstanding quantity arrived in this delivery.
class ReceiptLineInput {
  final String orderLineId;
  final int quantityMilliunits;

  const ReceiptLineInput({
    required this.orderLineId,
    required this.quantityMilliunits,
  });
}
