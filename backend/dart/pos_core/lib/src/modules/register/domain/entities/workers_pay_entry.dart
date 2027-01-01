/// The workers' pay ledger. Workers unload every purchase into
/// every store and load bulk-order goods; each product carries a workers'
/// price and the ledger adds up what they have earned. Earned = positive,
/// paid = negative; the balance is the SUM of [amountMinorUnits].
///
/// Workers' pay is NOT a P&L expense — the buying price the owner enters
/// already includes it — and never appears in the Expenses report.
///
/// Entry ids are DETERMINISTIC so a device row and its server copy are the
/// same row: PURCHASE `wp:purchase:<purchaseId>`, PURCHASE_EDIT
/// `wp:pedit:<revisionId>`, BULK_LOAD and BULK_RETURN
/// `wp:faktur:<lineId>:<n>` (the full workers' price when the faktur is
/// finished, and what a refund before taking deducts; rows from before that
/// rule are `wp:load:<takeId>` and `wp:return:<takeId>`), PAYOUT `wp:pay:<cashMovementId>`, PAYOUT_VOID
/// `wp:payvoid:<cashMovementId>`.
class WorkersPayEntry {
  final String id;
  final String kind;
  final String? sourceId;
  final int amountMinorUnits;
  final String? note;
  final String createdBy;

  /// Display name of [createdBy] when the directory knows it; hydrated
  /// for the register dialog only, never persisted.
  final String? actorName;
  final DateTime createdAt;
  final String? item;
  final int? quantityMilliunits;
  final String? unit;
  final int? rateMinorUnits;
  final String? description;

  /// Faktur rows only: whose goods the workers loaded.
  final String? customerId;
  final String? customerName;

  const WorkersPayEntry({
    required this.id,
    required this.kind,
    this.sourceId,
    required this.amountMinorUnits,
    this.note,
    required this.createdBy,
    this.actorName,
    required this.createdAt,
    this.item,
    this.quantityMilliunits,
    this.unit,
    this.rateMinorUnits,
    this.description,
    this.customerId,
    this.customerName,
  });

  /// Earned rows are positive (PURCHASE, PURCHASE_EDIT, BULK_LOAD);
  /// PAYOUT/PAYOUT_VOID and BULK_RETURN are negative.
  bool get isEarning => amountMinorUnits >= 0;

  factory WorkersPayEntry.fromMap(Map<String, dynamic> map) =>
      WorkersPayEntry(
        id: map['id'] as String,
        kind: map['kind'] as String,
        sourceId: map['source_id'] as String?,
        amountMinorUnits: (map['amount_minor_units'] as num?)?.toInt() ?? 0,
        note: map['note'] as String?,
        createdBy: map['created_by'] as String,
        actorName: map['actor_name'] as String?,
        createdAt: DateTime.parse(map['created_at'] as String),
      );

  WorkersPayEntry displayRow({
    required String suffix,
    required int amount,
    String? item,
    int? quantity,
    String? unit,
    int? rate,
    String? description,
    String? customerId,
    String? customerName,
  }) => WorkersPayEntry(
    id: '$id:$suffix',
    kind: kind,
    sourceId: sourceId,
    amountMinorUnits: amount,
    note: note,
    createdBy: createdBy,
    actorName: actorName,
    createdAt: createdAt,
    item: item,
    quantityMilliunits: quantity,
    unit: unit,
    rateMinorUnits: rate,
    description: description,
    customerId: customerId,
    customerName: customerName,
  );

  Map<String, dynamic> toMap() => {
        'id': id,
        'kind': kind,
        'source_id': sourceId,
        'amount_minor_units': amountMinorUnits,
        'note': note,
        'created_by': createdBy,
        'created_at': createdAt.toIso8601String(),
      };
}
