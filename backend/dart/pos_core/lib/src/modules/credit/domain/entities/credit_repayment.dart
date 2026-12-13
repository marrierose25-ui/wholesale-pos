/// One debt collection against a [PosCustomer]'s outstanding credit.
///
/// A repayment is split exactly like a sale tender: [cashMinorUnits] lands
/// in the register drawer, [bankMinorUnits] is a transfer. The two must sum
/// to more than zero; there is no loan portion — a repayment only ever
/// collects money already owed. Append-only: corrections are new rows, never
/// edits, so the debt history stays auditable.
class CreditRepayment {
  final String id;
  final String customerId;
  final int cashMinorUnits;
  final int bankMinorUnits;
  final String? note;
  final String? shiftId;
  final String createdBy;
  final DateTime createdAt;

  const CreditRepayment({
    required this.id,
    required this.customerId,
    required this.cashMinorUnits,
    required this.bankMinorUnits,
    this.note,
    this.shiftId,
    required this.createdBy,
    required this.createdAt,
  });

  int get totalMinorUnits => cashMinorUnits + bankMinorUnits;

  Map<String, dynamic> toMap() => {
    'id': id,
    'customer_id': customerId,
    'cash_minor_units': cashMinorUnits,
    'bank_minor_units': bankMinorUnits,
    'note': note,
    'shift_id': shiftId,
    'created_by': createdBy,
    'created_at': createdAt.toIso8601String(),
  };

  factory CreditRepayment.fromMap(Map<String, dynamic> map) =>
      CreditRepayment(
        id: map['id'] as String,
        customerId: map['customer_id'] as String,
        cashMinorUnits: (map['cash_minor_units'] as num).toInt(),
        bankMinorUnits: (map['bank_minor_units'] as num).toInt(),
        note: map['note'] as String?,
        shiftId: map['shift_id'] as String?,
        createdBy: map['created_by'] as String,
        createdAt: DateTime.parse(map['created_at'] as String),
      );
}
