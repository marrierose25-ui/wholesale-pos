import '../bulk_order_math.dart';
import '../../../credit/domain/entities/pos_customer.dart';

/// Owner-facing progress of a bulk order. `paid` means the owner pressed
/// Paid and confirmed the method, even when nothing was paid in cash.
enum BulkOrderStep { created, checked, paid, released, finished, cancelled }

/// A bulk order: a large sale paid later. The owner checks it (it then
/// counts as revenue on the check day), releases it (workers may tick rows
/// taken), and records payments. Workers' price is collected outside the
/// app — it is never revenue, drawer cash or customer credit.
class BulkOrder {
  final String id;

  /// Server-assigned per-tenant serial; null until the first pull brings it.
  final int? orderNo;
  final String customerId;
  final String storeId;

  /// OPEN or CANCELLED.
  final String status;
  final String? note;
  final String createdBy;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? checkedAt;
  final String? checkedBy;
  final DateTime? paidStepAt;
  final String? paidStepBy;
  final DateTime? releasedAt;
  final String? releasedBy;
  final DateTime? cancelledAt;
  final String? cancelledBy;
  final int frontBalance;
  final bool discountOn;
  final DateTime? archivedAt;
  final String? archivedBy;
  final DateTime? restMovedAt;
  final String? restMovedBy;

  /// When the faktur this edit started from was last changed — never stored.
  /// The server refuses the save when someone changed it since.
  final DateTime? basedOn;

  /// Display name of the customer, joined by the repository — never stored.
  final String? customerName;

  /// Populated by [BulkOrderRepository.get]; empty for header-only rows.
  final List<BulkOrderLine> lines;
  final List<BulkOrderTake> takes;
  final List<BulkOrderPayment> payments;

  const BulkOrder({
    required this.id,
    this.orderNo,
    required this.customerId,
    required this.storeId,
    this.status = 'OPEN',
    this.note,
    required this.createdBy,
    required this.createdAt,
    required this.updatedAt,
    this.checkedAt,
    this.checkedBy,
    this.paidStepAt,
    this.paidStepBy,
    this.releasedAt,
    this.releasedBy,
    this.cancelledAt,
    this.cancelledBy,
    this.frontBalance = 0,
    this.discountOn = false,
    this.archivedAt,
    this.archivedBy,
    this.restMovedAt,
    this.restMovedBy,
    this.basedOn,
    this.customerName,
    this.lines = const [],
    this.takes = const [],
    this.payments = const [],
  });

  /// The same faktur with the discount switched; saving it reprices the lines
  /// still at their automatic price.
  BulkOrder withDiscount(bool on) => BulkOrder(
    discountOn: on,
    id: id,
    orderNo: orderNo,
    customerId: customerId,
    storeId: storeId,
    status: status,
    note: note,
    createdBy: createdBy,
    createdAt: createdAt,
    updatedAt: DateTime.now(),
    basedOn: updatedAt,
    checkedAt: checkedAt,
    checkedBy: checkedBy,
    paidStepAt: paidStepAt,
    paidStepBy: paidStepBy,
    releasedAt: releasedAt,
    releasedBy: releasedBy,
    cancelledAt: cancelledAt,
    cancelledBy: cancelledBy,
    frontBalance: frontBalance,
    archivedAt: archivedAt,
    archivedBy: archivedBy,
    restMovedAt: restMovedAt,
    restMovedBy: restMovedBy,
    customerName: customerName,
    lines: lines,
    takes: takes,
    payments: payments,
  );

  /// Money or goods have moved, or it is closed: its prices stay as agreed.
  bool get keepsPrices =>
      isCancelled ||
      isPaidStep ||
      archivedAt != null ||
      restMovedAt != null ||
      takes.isNotEmpty ||
      payments.isNotEmpty;

  bool get isOpen => status == 'OPEN';
  bool get isChecked => checkedAt != null;
  bool get isReleased => releasedAt != null;
  bool get isPaidStep => paidStepAt != null;
  bool get isCancelled => status == 'CANCELLED';

  /// Created → Released → Loading → Finished. Cancelled wins over
  /// every other step; Finished is derived from the take ledger.
  BulkOrderStep get step {
    if (isCancelled) return BulkOrderStep.cancelled;
    if (isReleased &&
        lines.isNotEmpty &&
        BulkOrderMath.fulfilment(this) == 'TAKEN') {
      return BulkOrderStep.finished;
    }
    if (isReleased) return BulkOrderStep.released;
    return BulkOrderStep.created;
  }

  /// Any live line whose rest was left for pickup.
  bool get hasPickupLeft => lines.any((line) =>
      !line.isDeleted && BulkOrderMath.leftForPickup(line, takes) > 0);

  /// `F-00012` once the server number arrives, else a provisional
  /// `F-<first 6 of id>` label that the pull replaces.
  String get numberLabel => orderNo != null
      ? 'F-${orderNo!.toString().padLeft(5, '0')}'
      : 'F-${(id.length <= 6 ? id : id.substring(0, 6)).toUpperCase()}';

  BulkOrderTotals get totals => BulkOrderMath.totals(this);
  int get itemsTotal => totals.itemsTotal;
  int get workersTotal => totals.workersTotal;
  int get grandTotal => totals.grandTotal;
  int get itemsPaid => totals.itemsPaid;
  int get workersPaid => totals.workersPaid;
  int get itemsBalance => totals.itemsBalance;
  int get workersBalance => totals.workersBalance;

  /// `itemsBalance + workersBalance` — the unpaid part shown as credit.
  int get balance => totals.balance;

  Map<String, dynamic> toMap() => {
    'id': id,
    'order_no': orderNo,
    'customer_id': customerId,
    'store_id': storeId,
    'status': status,
    'note': note,
    'created_by': createdBy,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
    'checked_at': checkedAt?.toIso8601String(),
    'checked_by': checkedBy,
    'paid_step_at': paidStepAt?.toIso8601String(),
    'paid_step_by': paidStepBy,
    'released_at': releasedAt?.toIso8601String(),
    'released_by': releasedBy,
    'cancelled_at': cancelledAt?.toIso8601String(),
    'cancelled_by': cancelledBy,
    'front_balance_minor_units': frontBalance,
    'discount_on': discountOn ? 1 : 0,
    'archived_at': archivedAt?.toIso8601String(),
    'archived_by': archivedBy,
    'rest_moved_at': restMovedAt?.toIso8601String(),
    'rest_moved_by': restMovedBy,
  };

  factory BulkOrder.fromMap(Map<String, dynamic> map) => BulkOrder(
    id: map['id'] as String,
    orderNo: (map['order_no'] as num?)?.toInt(),
    customerId: map['customer_id'] as String,
    storeId: map['store_id'] as String,
    status: map['status'] as String? ?? 'OPEN',
    note: map['note'] as String?,
    createdBy: map['created_by'] as String,
    createdAt: DateTime.parse(map['created_at'] as String),
    updatedAt: DateTime.parse(map['updated_at'] as String),
    checkedAt: map['checked_at'] == null
        ? null
        : DateTime.parse(map['checked_at'] as String),
    checkedBy: map['checked_by'] as String?,
    paidStepAt: map['paid_step_at'] == null
        ? null
        : DateTime.parse(map['paid_step_at'] as String),
    paidStepBy: map['paid_step_by'] as String?,
    releasedAt: map['released_at'] == null
        ? null
        : DateTime.parse(map['released_at'] as String),
    releasedBy: map['released_by'] as String?,
    cancelledAt: map['cancelled_at'] == null
        ? null
        : DateTime.parse(map['cancelled_at'] as String),
    cancelledBy: map['cancelled_by'] as String?,
    frontBalance: (map['front_balance_minor_units'] as num?)?.toInt() ?? 0,
    discountOn: map['discount_on'] == true || map['discount_on'] == 1,
    archivedAt: DateTime.tryParse(map['archived_at'] as String? ?? ''),
    archivedBy: map['archived_by'] as String?,
    restMovedAt: DateTime.tryParse(map['rest_moved_at'] as String? ?? ''),
    restMovedBy: map['rest_moved_by'] as String?,
  );
}

/// One row of a bulk order. Quantities are billed-unit milliunits; prices
/// are minor units per billed unit. [unitCostMm] is the cost snapshot the
/// server stamps at CHECK (client values are ignored).
class BulkOrderLine {
  final String id;
  final String orderId;
  final int lineNo;
  final String productId;
  final String productNameSnapshot;

  /// e.g. 'carton'; null = base unit.
  final String? unitLabel;

  /// Same meaning as `sale_items.unit_factor_milliunits`.
  final int unitFactorMilliunits;
  final int quantityMilliunits;
  final int listPriceMinorUnits;
  final int unitPriceMinorUnits;

  /// Workers' price per billed unit; collected outside the app.
  final int workersPriceMinorUnits;
  final int? unitCostMm;
  final int cancelledMilliunits;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? deletedAt;

  const BulkOrderLine({
    required this.id,
    required this.orderId,
    required this.lineNo,
    required this.productId,
    required this.productNameSnapshot,
    this.unitLabel,
    this.unitFactorMilliunits = 1000,
    required this.quantityMilliunits,
    required this.listPriceMinorUnits,
    required this.unitPriceMinorUnits,
    this.workersPriceMinorUnits = 0,
    this.unitCostMm,
    this.cancelledMilliunits = 0,
    required this.createdAt,
    required this.updatedAt,
    this.deletedAt,
  });

  bool get isDeleted => deletedAt != null;

  Map<String, dynamic> toMap() => {
    'id': id,
    'order_id': orderId,
    'line_no': lineNo,
    'product_id': productId,
    'product_name_snapshot': productNameSnapshot,
    'unit_label': unitLabel,
    'unit_factor_milliunits': unitFactorMilliunits,
    'quantity_milliunits': quantityMilliunits,
    'list_price_minor_units': listPriceMinorUnits,
    'unit_price_minor_units': unitPriceMinorUnits,
    'workers_price_minor_units': workersPriceMinorUnits,
    'unit_cost_mm': unitCostMm,
    'cancelled_milliunits': cancelledMilliunits,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
    'deleted_at': deletedAt?.toIso8601String(),
  };

  factory BulkOrderLine.fromMap(Map<String, dynamic> map) => BulkOrderLine(
    id: map['id'] as String,
    orderId: map['order_id'] as String,
    lineNo: (map['line_no'] as num).toInt(),
    productId: map['product_id'] as String,
    productNameSnapshot: map['product_name_snapshot'] as String,
    unitLabel: map['unit_label'] as String?,
    unitFactorMilliunits:
        (map['unit_factor_milliunits'] as num?)?.toInt() ?? 1000,
    quantityMilliunits: (map['quantity_milliunits'] as num).toInt(),
    listPriceMinorUnits: (map['list_price_minor_units'] as num).toInt(),
    unitPriceMinorUnits: (map['unit_price_minor_units'] as num).toInt(),
    workersPriceMinorUnits:
        (map['workers_price_minor_units'] as num?)?.toInt() ?? 0,
    unitCostMm: (map['unit_cost_mm'] as num?)?.toInt(),
    cancelledMilliunits: (map['cancelled_milliunits'] as num?)?.toInt() ?? 0,
    createdAt: DateTime.parse(map['created_at'] as String),
    updatedAt: DateTime.parse(map['updated_at'] as String),
    deletedAt: map['deleted_at'] == null
        ? null
        : DateTime.parse(map['deleted_at'] as String),
  );
}

/// One append-only take/return row. Stock moves only through these.
class BulkOrderTake {
  final String id;
  final String orderId;
  final String lineId;

  /// TAKE (worker/customer took goods), RETURN (owner put them back) or
  /// LATER (customer takes the rest later; M9).
  final String kind;
  final int quantityMilliunits;
  final String? stockOperationId;
  final String createdBy;
  final String? createdByName;
  final DateTime createdAt;

  const BulkOrderTake({
    required this.id,
    required this.orderId,
    required this.lineId,
    required this.kind,
    required this.quantityMilliunits,
    this.stockOperationId,
    required this.createdBy,
    this.createdByName,
    required this.createdAt,
  });

  bool get isTake => kind == 'TAKE';
  bool get isReturn => kind == 'RETURN';
  bool get isLater => kind == 'LATER';

  Map<String, dynamic> toMap() => {
    'id': id,
    'order_id': orderId,
    'line_id': lineId,
    'kind': kind,
    'quantity_milliunits': quantityMilliunits,
    'stock_operation_id': stockOperationId,
    'created_by': createdBy,
    'created_at': createdAt.toIso8601String(),
  };

  factory BulkOrderTake.fromMap(Map<String, dynamic> map) => BulkOrderTake(
    id: map['id'] as String,
    orderId: map['order_id'] as String,
    lineId: map['line_id'] as String,
    kind: map['kind'] as String,
    quantityMilliunits: (map['quantity_milliunits'] as num).toInt(),
    stockOperationId: map['stock_operation_id'] as String?,
    createdBy: map['created_by'] as String,
    createdByName: map['created_by_name'] as String?,
    createdAt: DateTime.parse(map['created_at'] as String),
  );
}

/// One append-only payment or refund row. A split cash+bank payment is two
/// rows written in one transaction; `itemsPart + workersPart = amount`. A
/// refund may give back more than was marked as paid: its parts are then only
/// what comes off the paid money.
class BulkOrderPayment {
  final String id;
  final String orderId;

  /// PAYMENT, REFUND, or UNDO: a payment typed wrong, taken back. Its id is
  /// [undoId] of that payment and no money moves.
  final String kind;

  /// CASH or BANK.
  final String method;

  /// The bank it went into, or a refund came out of.
  final String? bankName;
  final int amountMinorUnits;
  final int itemsPartMinorUnits;
  final int workersPartMinorUnits;
  final String? groupId;
  final String createdBy;
  final DateTime createdAt;

  const BulkOrderPayment({
    required this.id,
    required this.orderId,
    required this.kind,
    required this.method,
    this.bankName,
    required this.amountMinorUnits,
    required this.itemsPartMinorUnits,
    required this.workersPartMinorUnits,
    this.groupId,
    required this.createdBy,
    required this.createdAt,
  });

  bool get isPayment => kind == 'PAYMENT';
  bool get isRefund => kind == 'REFUND';
  static String undoId(String paymentId) => 'undo:$paymentId';
  bool get isCash => method == 'CASH';

  /// What this row adds to the paid money; below zero for a refund
  /// and for a payment taken back.
  int get paidEffect =>
      (isPayment ? 1 : -1) * (itemsPartMinorUnits + workersPartMinorUnits);

  Map<String, dynamic> toMap() => {
    'id': id,
    'order_id': orderId,
    'kind': kind,
    'method': method,
    'bank_name': bankName,
    'amount_minor_units': amountMinorUnits,
    'items_part_minor_units': itemsPartMinorUnits,
    'workers_part_minor_units': workersPartMinorUnits,
    'group_id': groupId,
    'created_by': createdBy,
    'created_at': createdAt.toIso8601String(),
  };

  factory BulkOrderPayment.fromMap(Map<String, dynamic> map) =>
      BulkOrderPayment(
        id: map['id'] as String,
        orderId: map['order_id'] as String,
        kind: map['kind'] as String,
        method: map['method'] as String,
        bankName: map['bank_name'] as String?,
        amountMinorUnits: (map['amount_minor_units'] as num).toInt(),
        itemsPartMinorUnits: (map['items_part_minor_units'] as num).toInt(),
        workersPartMinorUnits: (map['workers_part_minor_units'] as num).toInt(),
        groupId: map['group_id'] as String?,
        createdBy: map['created_by'] as String,
        createdAt: DateTime.parse(map['created_at'] as String),
      );
}

/// One customer on the owner's bulk-order list, with the derived
/// figures the list screen shows: open orders and what the customer owes.
class BulkCustomer {
  final PosCustomer customer;
  final String? cityId;
  final int openOrders;

  /// New fakturs of this customer show the discount box.
  final bool discountOn;

  const BulkCustomer({
    required this.customer,
    this.cityId,
    this.openOrders = 0,
    this.discountOn = false,
  });
}

/// A city on the faktur list: like product categories, the
/// owner adds, renames and deletes them; each faktur customer belongs to one.
class FakturCity {
  final String id;
  final String name;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? deletedAt;

  const FakturCity({
    required this.id,
    required this.name,
    required this.createdAt,
    required this.updatedAt,
    this.deletedAt,
  });

  bool get isDeleted => deletedAt != null;

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
    'deleted_at': deletedAt?.toIso8601String(),
  };

  factory FakturCity.fromMap(Map<String, dynamic> map) => FakturCity(
    id: map['id'] as String,
    name: map['name'] as String,
    createdAt: DateTime.parse(map['created_at'] as String),
    updatedAt: DateTime.parse(map['updated_at'] as String),
    deletedAt: map['deleted_at'] == null
        ? null
        : DateTime.parse(map['deleted_at'] as String),
  );
}
