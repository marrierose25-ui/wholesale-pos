/// One line in the cash-register ledger: money physically entering (DEPOSIT)
/// or leaving (WITHDRAWAL / EXPENSE) the drawer, on top of sales. Read-only —
/// rows are created by the register screen and the money "mark taken" flow.
class CashMovement {
  final String id;
  final String shiftId;
  final String type; // DEPOSIT, WITHDRAWAL, EXPENSE
  final int amountMinorUnits;
  final String reason;
  final DateTime createdAt;

  /// Optional proof photo (compressed JPEG as base64), attached when the
  /// movement was recorded. Mostly used on debits as withdrawal evidence.
  final String? photo;

  /// Round 4 H1: what the movement is FOR. Null on every normal movement;
  /// 'WORKERS_PAY' marks a workers' pay payout so the register day's
  /// figures and the Expenses report can treat it separately (it is not a
  /// P&L expense — the buying price already includes it).
  final String? purpose;

  /// Name of the user who recorded the movement, hydrated from the users
  /// table for the ledger view only; never persisted on the movement row.
  final String? userName;

  /// Round 3 owner-approved void state. PENDING rows still move cash until
  /// approved; APPROVED rows are excluded from every balance.
  final String? voidStatus;
  final String? voidReason;
  final String? voidRequestedBy;
  final DateTime? voidRequestedAt;
  final String? voidedBy;
  final DateTime? voidedAt;

  const CashMovement({
    required this.id,
    required this.shiftId,
    required this.type,
    required this.amountMinorUnits,
    required this.reason,
    required this.createdAt,
    this.photo,
    this.purpose,
    this.userName,
    this.voidStatus,
    this.voidReason,
    this.voidRequestedBy,
    this.voidRequestedAt,
    this.voidedBy,
    this.voidedAt,
  });

  /// True when the movement adds cash to the drawer.
  bool get isDeposit => type == 'DEPOSIT';

  bool get isVoidApproved => voidStatus == 'APPROVED';
  bool get isVoidPending => voidStatus == 'PENDING';

  factory CashMovement.fromMap(Map<String, dynamic> map) {
    return CashMovement(
      id: map['id'] as String,
      shiftId: map['shift_id'] as String,
      type: map['type'] as String,
      amountMinorUnits: (map['amount_minor_units'] as num?)?.toInt() ?? 0,
      reason: (map['reason'] as String?) ?? '',
      createdAt: DateTime.parse(map['created_at'] as String),
      photo: map['photo'] as String?,
      purpose: map['purpose'] as String?,
      userName: map['user_name'] as String?,
      voidStatus: map['void_status'] as String?,
      voidReason: map['void_reason'] as String?,
      voidRequestedBy: map['void_requested_by'] as String?,
      voidRequestedAt: map['void_requested_at'] == null
          ? null
          : DateTime.parse(map['void_requested_at'] as String),
      voidedBy: map['voided_by'] as String?,
      voidedAt: map['voided_at'] == null
          ? null
          : DateTime.parse(map['voided_at'] as String),
    );
  }
}
