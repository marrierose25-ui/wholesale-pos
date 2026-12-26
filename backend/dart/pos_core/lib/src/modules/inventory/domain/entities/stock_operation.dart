/// A stock operation is the auditable header for a non-sale inventory
/// change: a manual adjustment, a store-to-store transfer, or a physical
/// stocktake. The operation itself never carries quantities — the immutable
/// [StockMovementEntry] rows it produced are the ledger, and the optional
/// [StockOperationLine] rows snapshot what a stocktake counted.
library;

enum StockOperationKind {
  /// Single-product signed quantity correction at one store.
  adjustment,

  /// Move stock from [StockOperation.storeId] to [StockOperation.toStoreId].
  transfer,

  /// Physical count; lines hold counted vs system quantities and confirm
  /// posts the differences as movements.
  stocktake,

  /// Goods received against a purchase order; movements are
  /// PURCHASE_RECEIPT additions at the destination store.
  purchase_receipt,
}

enum StockOperationStatus {
  /// Stocktake captured but not yet confirmed; posts nothing.
  draft,

  /// Confirmed/posted — its movements are (or will be) in the ledger.
  posted,

  /// Draft abandoned before posting.
  cancelled,
}

/// One counted line of a stocktake: what the shelf said vs what the system
/// believed at count time. The snapshot is what makes a stale count
/// detectable — confirm compares it against the live balance.
class StockOperationLine {
  final String productId;
  final int countedMilliunits;
  final int systemMilliunits;

  const StockOperationLine({
    required this.productId,
    required this.countedMilliunits,
    required this.systemMilliunits,
  });

  int get deltaMilliunits => countedMilliunits - systemMilliunits;
}

/// One immutable ledger row. [quantityMilliunits] is always positive; the
/// direction is encoded in [kind] (…_OUT / SALE_DEDUCTION subtract,
/// everything else adds). Sale-linked kinds keep their sale references;
/// operation kinds carry [operationId].
class StockMovementEntry {
  final String id;
  final String kind;
  final String? saleId;
  final String? saleItemId;
  final String? operationId;
  final String? sourceKind;
  final String storeId;
  final String productId;
  final int quantityMilliunits;
  final DateTime occurredAt;
  final DateTime createdAt;
  final String? createdBy;

  /// Read-time name of [createdBy].
  final String? createdByName;
  final int? cloudSeq;
  final String status;

  /// Display context hydrated at read time (never persisted on the movement
  /// row itself): who the counterparty was and what the linked sale line
  /// billed. Null for movements without a sale link or when the source row
  /// has been purged.
  final String? partnerName;
  final String? quantityText;
  final int? unitPriceMinorUnits;
  final int? lineTotalMinorUnits;

  /// Cost per smallest unit this movement moved at. Null when the reader may
  /// not see costs.
  final int? unitCostMm;

  const StockMovementEntry({
    required this.id,
    required this.kind,
    this.saleId,
    this.saleItemId,
    this.operationId,
    this.sourceKind,
    required this.storeId,
    required this.productId,
    required this.quantityMilliunits,
    required this.occurredAt,
    required this.createdAt,
    this.createdBy,
    this.createdByName,
    this.cloudSeq,
    this.status = 'PENDING',
    this.partnerName,
    this.quantityText,
    this.unitPriceMinorUnits,
    this.lineTotalMinorUnits,
    this.unitCostMm,
  });

  /// Signed effect on the store's on-hand balance.
  int get signedDeltaMilliunits => switch (kind) {
    'SALE_DEDUCTION' ||
    'ADJUSTMENT_OUT' ||
    'TRANSFER_OUT' ||
    'STOCKTAKE_OUT' =>
      -quantityMilliunits,
    _ => quantityMilliunits,
  };

  factory StockMovementEntry.fromMap(Map<String, dynamic> map) {
    return StockMovementEntry(
      id: map['id'] as String,
      kind: map['kind'] as String,
      saleId: map['sale_id'] as String?,
      saleItemId: map['sale_item_id'] as String?,
      operationId: map['operation_id'] as String?,
      sourceKind: map['source_kind'] as String?,
      storeId: map['store_id'] as String,
      productId: map['product_id'] as String,
      quantityMilliunits: (map['quantity_milliunits'] as num).toInt(),
      occurredAt: DateTime.parse(map['occurred_at'] as String),
      createdAt: DateTime.parse(map['created_at'] as String),
      createdBy: map['created_by'] as String?,
      createdByName: map['created_by_name'] as String?,
      cloudSeq: (map['cloud_seq'] as num?)?.toInt(),
      status: (map['status'] as String?) ?? 'PENDING',
      partnerName: map['partner_name'] as String?,
      quantityText: map['quantity_text'] as String?,
      unitPriceMinorUnits:
          (map['unit_price_minor_units'] as num?)?.toInt(),
      lineTotalMinorUnits:
          (map['line_total_minor_units'] as num?)?.toInt(),
      unitCostMm: (map['unit_cost_mm'] as num?)?.toInt(),
    );
  }

  StockMovementEntry copyWith({
    String? sourceKind,
    String? partnerName,
    String? quantityText,
    int? unitPriceMinorUnits,
    int? lineTotalMinorUnits,
  }) {
    return StockMovementEntry(
      id: id,
      kind: kind,
      saleId: saleId,
      saleItemId: saleItemId,
      operationId: operationId,
      sourceKind: sourceKind ?? this.sourceKind,
      storeId: storeId,
      productId: productId,
      quantityMilliunits: quantityMilliunits,
      occurredAt: occurredAt,
      createdAt: createdAt,
      createdBy: createdBy,
      createdByName: createdByName,
      cloudSeq: cloudSeq,
      status: status,
      partnerName: partnerName ?? this.partnerName,
      quantityText: quantityText ?? this.quantityText,
      unitPriceMinorUnits:
          unitPriceMinorUnits ?? this.unitPriceMinorUnits,
      lineTotalMinorUnits:
          lineTotalMinorUnits ?? this.lineTotalMinorUnits,
      unitCostMm: unitCostMm,
    );
  }
}

class StockOperation {
  final String id;
  final StockOperationKind kind;
  final StockOperationStatus status;

  /// The store the operation acts on: adjustment/stocktake target, transfer
  /// source.
  final String storeId;

  /// Transfer destination only.
  final String? toStoreId;
  final String? notes;
  final String createdBy;
  final DateTime createdAt;
  final DateTime? postedAt;
  final List<StockOperationLine> lines;
  final List<StockMovementEntry> movements;

  const StockOperation({
    required this.id,
    required this.kind,
    required this.status,
    required this.storeId,
    this.toStoreId,
    this.notes,
    required this.createdBy,
    required this.createdAt,
    this.postedAt,
    this.lines = const [],
    this.movements = const [],
  });
}
