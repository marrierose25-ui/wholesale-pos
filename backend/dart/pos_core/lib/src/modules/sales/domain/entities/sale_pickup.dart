/// One append-only row in the collect-later ledger.
///
/// A PICKUP records stock the customer actually took; a CANCEL records stock
/// the shop took back and (optionally) refunded. Neither row is ever edited or
/// deleted — a mistake is corrected by another PICKUP/CANCEL row.
class SalePickup {
  final String id;
  final String saleId;
  final String saleItemId;
  final String kind;
  final int quantityMilliunits;
  final int refundMinorUnits;
  final String? refundMethod;

  /// The bank a BANK refund came out of.
  final String? bankName;
  final String? shiftId;
  final String createdBy;
  final DateTime createdAt;
  final String? note;

  const SalePickup({
    required this.id,
    required this.saleId,
    required this.saleItemId,
    required this.kind,
    required this.quantityMilliunits,
    this.refundMinorUnits = 0,
    this.refundMethod,
    this.bankName,
    this.shiftId,
    required this.createdBy,
    required this.createdAt,
    this.note,
  });

  bool get isPickup => kind == 'PICKUP';
  bool get isUndo => kind == 'UNDO_PICKUP';
  bool get isCancel => kind == 'CANCEL';

  Map<String, dynamic> toMap() => {
    'id': id,
    'sale_id': saleId,
    'sale_item_id': saleItemId,
    'kind': kind,
    'quantity_milliunits': quantityMilliunits,
    'refund_minor_units': refundMinorUnits,
    'refund_method': refundMethod,
    'bank_name': bankName,
    'shift_id': shiftId,
    'created_by': createdBy,
    'created_at': createdAt.toIso8601String(),
    'note': note,
  };

  factory SalePickup.fromMap(Map<String, dynamic> map) => SalePickup(
    id: map['id'] as String,
    saleId: map['sale_id'] as String,
    saleItemId: map['sale_item_id'] as String,
    kind: map['kind'] as String,
    quantityMilliunits: (map['quantity_milliunits'] as num).toInt(),
    refundMinorUnits: (map['refund_minor_units'] as num?)?.toInt() ?? 0,
    refundMethod: map['refund_method'] as String?,
    bankName: map['bank_name'] as String?,
    shiftId: map['shift_id'] as String?,
    createdBy: map['created_by'] as String,
    createdAt: DateTime.parse(map['created_at'] as String),
    note: map['note'] as String?,
  );
}
