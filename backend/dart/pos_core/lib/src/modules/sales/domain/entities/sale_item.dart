class SaleItem {
  final String id;
  final String saleId;
  final String productId;

  /// Store whose stock backs this line. Null for manual and historical rows.
  final String? stockStoreId;

  final String productNameSnapshot;
  final int unitPriceSnapshotMinorUnits;

  /// The quantity exactly as the cashier typed it, e.g. "2 boxes and 1 piece".
  /// Stored verbatim so history always shows what was actually entered.
  final String quantityText;

  /// The numeric quantity used for billing, in milliunits (1500 = 1.5).
  /// Null when the cashier entered the line amount manually because the
  /// quantity could not be interpreted as a number.
  ///
  /// The milliunit is counted in the unit the price is quoted per — the
  /// product's biggest [Product.unit] or one of its smaller pack units.
  /// Stock always moves in the smallest unit, so [unitFactorMilliunits]
  /// carries the conversion.
  final int? billingQuantityMilliunits;

  /// Smallest-unit milliunits contained in 1000 billed milliunits (a
  /// carton of 12 pieces billed as cartons = 12000). Null means the line
  /// was billed in the product's smallest unit (factor 1000). Stock
  /// deduction and restoration multiply [billingQuantityMilliunits] by
  /// this factor to get stock milliunits.
  final int? unitFactorMilliunits;

  /// F1 checkout: quantity the customer takes now, in the line's BILLED unit
  /// (milliunits). Null means the full line; 0 means collect everything later.
  /// This is a checkout instruction, not a persisted sale_items column — the
  /// durable record is the `sale_pickups` row.
  final int? takeNowBillingMilliunits;

  final int cancelledQuantityMilliunits;
  final int refundMinorUnits;

  final int lineDiscountMinorUnits;
  final int lineTotalMinorUnits;
  final String? notes;

  /// The product's average cost per smallest unit (CostMath cost_mm scale)
  /// at the moment the sale was saved — the cost basis a later void
  /// restoration returns stock at. NULL on rows written before the cost
  /// foundation or for products with no known cost.
  final int? unitCostMm;

  SaleItem({
    required this.id,
    required this.saleId,
    required this.productId,
    this.stockStoreId,
    required this.productNameSnapshot,
    required this.unitPriceSnapshotMinorUnits,
    required this.quantityText,
    this.billingQuantityMilliunits,
    this.unitFactorMilliunits,
    this.takeNowBillingMilliunits,
    this.cancelledQuantityMilliunits = 0,
    this.refundMinorUnits = 0,
    this.lineDiscountMinorUnits = 0,
    required this.lineTotalMinorUnits,
    this.notes,
    this.unitCostMm,
  });

  bool get hasManualLineTotal => billingQuantityMilliunits == null;

  /// The quantity this line removes from stock, in base-unit milliunits.
  /// Null when the line has no numeric billing quantity (manual total).
  /// Rounds half up, matching every deduction path.
  int? get stockQuantityMilliunits {
    final billed = billingQuantityMilliunits;
    if (billed == null) return null;
    final factor = unitFactorMilliunits ?? 1000;
    if (factor <= 0 || factor == 1000) return billed;
    return (billed * factor + 500) ~/ 1000;
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'sale_id': saleId,
      'product_id': productId,
      'stock_store_id': stockStoreId,
      'product_name_snapshot': productNameSnapshot,
      'unit_price_snapshot_minor_units': unitPriceSnapshotMinorUnits,
      'quantity_text': quantityText,
      'billing_quantity_milliunits': billingQuantityMilliunits,
      'unit_factor_milliunits': unitFactorMilliunits,
      'line_discount_minor_units': lineDiscountMinorUnits,
      'line_total_minor_units': lineTotalMinorUnits,
      'notes': notes,
      'unit_cost_mm': unitCostMm,
    };
  }

  factory SaleItem.fromMap(Map<String, dynamic> map) {
    // Money/quantity columns are integer-typed on both SQLite and Postgres, but
    // the web JSON decoder can surface a whole number as a `double`. Read every
    // numeric through `num` so a hydrated cloud row never throws the
    // "double is not a subtype of int" cast that a bare `as int` would.
    return SaleItem(
      id: map['id'] as String,
      saleId: map['sale_id'] as String,
      productId: map['product_id'] as String,
      stockStoreId: map['stock_store_id'] as String?,
      productNameSnapshot: map['product_name_snapshot'] as String,
      unitPriceSnapshotMinorUnits:
          (map['unit_price_snapshot_minor_units'] as num?)?.toInt() ?? 0,
      quantityText: map['quantity_text'] as String,
      billingQuantityMilliunits: (map['billing_quantity_milliunits'] as num?)
          ?.toInt(),
      unitFactorMilliunits: (map['unit_factor_milliunits'] as num?)?.toInt(),
      cancelledQuantityMilliunits: (map['cancelled_quantity_milliunits'] as num?)?.toInt() ?? 0,
      refundMinorUnits: (map['refund_minor_units'] as num?)?.toInt() ?? 0,
      lineDiscountMinorUnits:
          (map['line_discount_minor_units'] as num?)?.toInt() ?? 0,
      lineTotalMinorUnits:
          (map['line_total_minor_units'] as num?)?.toInt() ?? 0,
      notes: map['notes'] as String?,
      unitCostMm: (map['unit_cost_mm'] as num?)?.toInt(),
    );
  }
}
