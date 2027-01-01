/// One line of a Warehouse Picklist: a product the warehouse is asked to pull
/// for a [Picklist]. `takenQty` rises from zero toward `requestedQty` as the
/// worker ticks items off, so the row is mutable and carries `updatedAt` — the
/// stamp the sync compares newest-wins.
///
/// Deliberately stores `productName` rather than a product foreign key: a
/// picklist is a fulfillment instruction, not a priced sale, and must survive
/// even if the saved-name row changes or is removed later.
///
/// The pricing fields (schema 21) are display-only value carried alongside the
/// instruction — `unit`, `unitPriceMinorUnits` and the computed
/// `lineTotalMinorUnits`. They never feed Sales or the drawer; a picklist line
/// is not a sale, it is a request with an optional price hint.
class PicklistItem {
  final String id;
  final String picklistId;
  final String productName;
  final int requestedQty;
  final int takenQty;

  /// [takenQty] as it was before [copyWith] changed it — never stored. Two
  /// people may give from one list at once, so a save adds the difference.
  final int? takenWas;
  final int qtyScale;

  /// Free-form unit of measure ("kg", "bag", "bottle"). Nullable so pre-21
  /// rows and quantity-only lines stay valid.
  final String? unit;

  /// Unit price in minor units (1/100 Birr). 0 when no price was entered.
  final int unitPriceMinorUnits;

  /// `unitPriceMinorUnits * requestedQty`, computed on the create form and
  /// stored so the directory / detail can show a line value without recomputing.
  final int lineTotalMinorUnits;

  /// Exact smallest-unit milliunits this line represents for a collect-later
  /// pickup. Null for ordinary warehouse lists.
  final int? pickupMilliunits;

  /// Warehouse store the collect-later goods are sent to (for the stock
  /// transfer on tick when the sale was from a counter store).
  final String? pickupStoreId;
  final DateTime updatedAt;

  PicklistItem({
    required this.id,
    required this.picklistId,
    required this.productName,
    required this.requestedQty,
    required this.takenQty,
    this.takenWas,
    this.qtyScale = 1,
    required this.updatedAt,
    this.unit,
    this.unitPriceMinorUnits = 0,
    this.lineTotalMinorUnits = 0,
    this.pickupMilliunits,
    this.pickupStoreId,
  });

  /// True once the worker has taken everything the line asked for.
  bool get isFulfilled => takenQty >= requestedQty;

  int get requestedMilliunits => requestedQty * (1000 ~/ qtyScale);
  int get takenMilliunits => takenQty * (1000 ~/ qtyScale);
  int get leftMilliunits => requestedMilliunits - takenMilliunits;

  String formatQty(int qty) {
    if (qtyScale == 1) return '$qty';
    final whole = qty ~/ 1000;
    final fraction = (qty % 1000).toString().padLeft(3, '0').replaceFirst(RegExp(r'0+$'), '');
    return fraction.isEmpty ? '$whole' : '$whole.$fraction';
  }

  /// Returns a copy with the fulfillment progress updated. Used by the
  /// Warehouse screen when a worker ticks an item off.
  ///
  /// The edit dialog also uses it to correct the line itself (name, requested
  /// quantity, unit and price); `lineTotalMinorUnits` is normally left null so
  /// the caller can pass the recomputed value explicitly.
  PicklistItem copyWith({
    String? productName,
    int? requestedQty,
    int? takenQty,
    int? qtyScale,
    String? unit,
    int? unitPriceMinorUnits,
    int? lineTotalMinorUnits,
    int? pickupMilliunits,
    String? pickupStoreId,
    DateTime? updatedAt,
  }) {
    return PicklistItem(
      id: id,
      picklistId: picklistId,
      productName: productName ?? this.productName,
      requestedQty: requestedQty ?? this.requestedQty,
      takenQty: takenQty ?? this.takenQty,
      takenWas: takenWas ?? this.takenQty,
      qtyScale: qtyScale ?? this.qtyScale,
      updatedAt: updatedAt ?? this.updatedAt,
      unit: unit ?? this.unit,
      unitPriceMinorUnits: unitPriceMinorUnits ?? this.unitPriceMinorUnits,
      lineTotalMinorUnits: lineTotalMinorUnits ?? this.lineTotalMinorUnits,
      pickupMilliunits: pickupMilliunits ?? this.pickupMilliunits,
      pickupStoreId: pickupStoreId ?? this.pickupStoreId,
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'picklist_id': picklistId,
      'product_name': productName,
      'requested_qty': requestedQty,
      'taken_qty': takenQty,
      'qty_scale': qtyScale,
      'unit': unit,
      'unit_price_minor_units': unitPriceMinorUnits,
      'line_total_minor_units': lineTotalMinorUnits,
      'pickup_milliunits': pickupMilliunits,
      'pickup_store_id': pickupStoreId,
      'updated_at': updatedAt.toIso8601String(),
    };
  }

  factory PicklistItem.fromMap(Map<String, dynamic> map) {
    return PicklistItem(
      id: map['id'] as String,
      picklistId: map['picklist_id'] as String,
      productName: map['product_name'] as String,
      requestedQty: (map['requested_qty'] as num?)?.toInt() ?? 0,
      takenQty: (map['taken_qty'] as num?)?.toInt() ?? 0,
      qtyScale: (map['qty_scale'] as num?)?.toInt() ?? 1,
      unit: map['unit'] as String?,
      unitPriceMinorUnits:
          (map['unit_price_minor_units'] as num?)?.toInt() ?? 0,
      lineTotalMinorUnits:
          (map['line_total_minor_units'] as num?)?.toInt() ?? 0,
      pickupMilliunits: (map['pickup_milliunits'] as num?)?.toInt(),
      pickupStoreId: map['pickup_store_id'] as String?,
      updatedAt: DateTime.parse(map['updated_at'] as String),
    );
  }
}
