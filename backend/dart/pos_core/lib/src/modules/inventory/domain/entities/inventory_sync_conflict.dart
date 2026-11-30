/// A server-recorded stock movement that could not safely be applied.
class InventorySyncConflict {
  final String id;
  final String saleId;
  final String saleItemId;
  final String kind;
  final String storeId;
  final String productId;
  final int requestedMilliunits;
  final int? availableMilliunits;
  final String reasonCode;
  final String details;
  final String status;
  final DateTime createdAt;
  final String receiptNumber;
  final String storeName;
  final String productName;
  final String productUnit;

  const InventorySyncConflict({
    required this.id,
    required this.saleId,
    required this.saleItemId,
    required this.kind,
    required this.storeId,
    required this.productId,
    required this.requestedMilliunits,
    required this.availableMilliunits,
    required this.reasonCode,
    required this.details,
    required this.status,
    required this.createdAt,
    required this.receiptNumber,
    required this.storeName,
    required this.productName,
    required this.productUnit,
  });

  factory InventorySyncConflict.fromMap(Map<String, dynamic> map) {
    int? asInt(Object? value) => (value as num?)?.toInt();
    return InventorySyncConflict(
      id: map['id'] as String,
      saleId: map['sale_id'] as String,
      saleItemId: map['sale_item_id'] as String,
      kind: map['kind'] as String,
      storeId: map['store_id'] as String,
      productId: map['product_id'] as String,
      requestedMilliunits: asInt(map['requested_milliunits']) ?? 0,
      availableMilliunits: asInt(map['available_milliunits']),
      reasonCode: map['reason_code'] as String? ?? '',
      details: map['details'] as String? ?? '',
      status: map['status'] as String? ?? 'OPEN',
      createdAt: DateTime.parse(map['created_at'] as String),
      receiptNumber: map['receipt_number'] as String? ?? '',
      storeName: map['store_name'] as String? ?? '',
      productName: map['product_name'] as String? ?? '',
      productUnit: map['product_unit'] as String? ?? '',
    );
  }
}
