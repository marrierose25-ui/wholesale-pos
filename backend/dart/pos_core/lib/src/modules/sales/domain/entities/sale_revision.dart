import 'dart:convert';

/// One immutable edit of a sale (kind ITEMS, PAYMENTS or RETURN).
/// [beforeJson]/[afterJson] hold `{lines, payments, totals}` snapshots so
/// the Changes tab can show the old and new version side by side.
class SaleRevision {
  final String id;
  final String saleId;
  final int revisionNo;
  final String editedBy;
  final String? editedByName;
  final DateTime editedAt;
  final String kind;
  final String beforeJson;
  final String afterJson;
  final String? note;

  /// Money given back with a RETURN, and the bank of the bank part.
  final int refundCashMinorUnits;
  final int refundBankMinorUnits;
  final String? refundBankName;

  const SaleRevision({
    required this.id,
    required this.saleId,
    required this.revisionNo,
    required this.editedBy,
    this.editedByName,
    required this.editedAt,
    required this.kind,
    required this.beforeJson,
    required this.afterJson,
    this.note,
    this.refundCashMinorUnits = 0,
    this.refundBankMinorUnits = 0,
    this.refundBankName,
  });

  factory SaleRevision.fromMap(Map<String, Object?> map) {
    String text(Object? value) =>
        value is String ? value : (value == null ? '{}' : jsonEncode(value));
    return SaleRevision(
      id: map['id'] as String,
      saleId: map['sale_id'] as String,
      revisionNo: (map['revision_no'] as num?)?.toInt() ?? 0,
      editedBy: map['edited_by'] as String? ?? '',
      editedByName: map['edited_by_name'] as String?,
      editedAt: DateTime.parse(map['edited_at'] as String),
      kind: map['kind'] as String? ?? 'ITEMS',
      beforeJson: text(map['before_json']),
      afterJson: text(map['after_json']),
      note: map['note'] as String?,
      refundCashMinorUnits: (map['refund_cash_minor_units'] as num?)?.toInt() ?? 0,
      refundBankMinorUnits: (map['refund_bank_minor_units'] as num?)?.toInt() ?? 0,
      refundBankName: map['refund_bank_name'] as String?,
    );
  }

  /// The snapshot before this edit.
  SaleSnapshot get before => SaleSnapshot.parse(beforeJson);

  /// The snapshot after this edit.
  SaleSnapshot get after => SaleSnapshot.parse(afterJson);
}

/// One line of a [SaleSnapshot].
class SaleSnapshotLine {
  final String productId;
  final String name;
  final String quantityText;
  final int quantityMilliunits;
  final int unitPriceMinorUnits;
  final int lineTotalMinorUnits;

  const SaleSnapshotLine({
    required this.productId,
    required this.name,
    required this.quantityText,
    required this.quantityMilliunits,
    required this.unitPriceMinorUnits,
    required this.lineTotalMinorUnits,
  });
}

/// The decoded `{lines, payments, totals}` snapshot of a revision. Unknown
/// or missing keys decode to empty values, never throw.
class SaleSnapshot {
  final List<SaleSnapshotLine> lines;
  final int cashMinorUnits;
  final int bankMinorUnits;
  final int loanMinorUnits;
  final int totalMinorUnits;

  const SaleSnapshot({
    required this.lines,
    required this.cashMinorUnits,
    required this.bankMinorUnits,
    required this.loanMinorUnits,
    required this.totalMinorUnits,
  });

  static int _int(Object? value) => (value as num?)?.toInt() ?? 0;

  factory SaleSnapshot.parse(String json) {
    Object? decoded;
    try {
      decoded = jsonDecode(json);
    } on FormatException {
      decoded = null;
    }
    final map = decoded is Map ? decoded : const {};
    final lines = <SaleSnapshotLine>[];
    final rawLines = map['lines'];
    if (rawLines is List) {
      for (final raw in rawLines.whereType<Map>()) {
        lines.add(
          SaleSnapshotLine(
            productId: raw['product_id'] as String? ?? '',
            name: raw['product_name_snapshot'] as String? ?? '',
            quantityText: raw['quantity_text'] as String? ?? '',
            quantityMilliunits: _int(raw['billing_quantity_milliunits']),
            unitPriceMinorUnits: _int(raw['unit_price_snapshot_minor_units']),
            lineTotalMinorUnits: _int(raw['line_total_minor_units']),
          ),
        );
      }
    }
    var cash = 0, bank = 0, loan = 0;
    final rawPayments = map['payments'];
    if (rawPayments is List) {
      for (final raw in rawPayments.whereType<Map>()) {
        final amount = _int(raw['amount_minor_units']);
        switch (raw['method']) {
          case 'CASH':
            cash += amount;
          case 'BANK':
            bank += amount;
          case 'LOAN':
            loan += amount;
        }
      }
    }
    final totals = map['totals'];
    final total = totals is Map
        ? _int(totals['total'])
        : lines.fold<int>(0, (sum, l) => sum + l.lineTotalMinorUnits);
    return SaleSnapshot(
      lines: lines,
      cashMinorUnits: cash,
      bankMinorUnits: bank,
      loanMinorUnits: loan,
      totalMinorUnits: total,
    );
  }
}
