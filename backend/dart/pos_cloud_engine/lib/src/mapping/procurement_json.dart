/// Shared parsing for the browser-build procurement repositories.
library;

import 'package:pos_core/inventory.dart';

/// pos-api returns timestamptz text in UTC (`...+00:00`). Native rows hold
/// local ISO text, and the shared entities keep whatever they parse, so the
/// timestamps are moved to local time here to show the same clock on both.
Map<String, dynamic> localTimes(Object? raw, List<String> keys) {
  final map = Map<String, dynamic>.from(raw! as Map);
  for (final k in keys) {
    final v = map[k];
    if (v is String && v.isNotEmpty) {
      map[k] = DateTime.parse(v).toLocal().toIso8601String();
    }
  }
  return map;
}

List<Map<String, dynamic>> rows(Object? raw) => [
      for (final r in (raw as List?) ?? const []) Map<String, dynamic>.from(r as Map),
    ];

Supplier supplierFrom(Object? raw) => Supplier.fromMap(
      localTimes(raw, const ['archived_at', 'created_at', 'updated_at']),
    );

PurchaseOrder orderFrom(Object? raw) {
  final map = localTimes(raw, const [
    'created_at',
    'updated_at',
    'submitted_at',
    'cancelled_at',
    'completed_at',
  ]);
  final header = PurchaseOrder.fromMap(map);
  return PurchaseOrder(
    id: header.id,
    supplierId: header.supplierId,
    storeId: header.storeId,
    status: header.status,
    notes: header.notes,
    createdBy: header.createdBy,
    createdAt: header.createdAt,
    updatedAt: header.updatedAt,
    submittedAt: header.submittedAt,
    cancelledAt: header.cancelledAt,
    completedAt: header.completedAt,
    lines: [
      for (final l in rows(map['lines'])) PurchaseOrderLine.fromMap(l),
    ]..sort((a, b) => a.lineNo.compareTo(b.lineNo)),
  );
}

PurchaseReceipt receiptFrom(Object? raw) {
  final map = localTimes(raw, const ['received_at']);
  final header = PurchaseReceipt.fromMap(map);
  return PurchaseReceipt(
    id: header.id,
    orderId: header.orderId,
    storeId: header.storeId,
    destinationOverrideReason: header.destinationOverrideReason,
    notes: header.notes,
    receivedBy: header.receivedBy,
    receivedAt: header.receivedAt,
    lines: [
      for (final l in rows(map['lines'])) PurchaseReceiptLine.fromMap(l),
    ],
  );
}

DirectPurchase purchaseFrom(Object? raw) {
  final map = localTimes(raw, const ['purchased_at', 'created_at']);
  final header = DirectPurchase.fromMap(map);
  return DirectPurchase(
    id: header.id,
    storeId: header.storeId,
    paymentMethod: header.paymentMethod,
    notes: header.notes,
    status: header.status,
    purchasedBy: header.purchasedBy,
    purchasedAt: header.purchasedAt,
    createdAt: header.createdAt,
    lines: [
      for (final l in rows(map['lines'])) DirectPurchaseLine.fromMap(l),
    ]..sort((a, b) => a.lineNo.compareTo(b.lineNo)),
  );
}
