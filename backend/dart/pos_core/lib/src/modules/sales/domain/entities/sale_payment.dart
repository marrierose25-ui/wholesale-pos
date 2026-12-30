/// One tender against a sale: cash collected at the till, a bank transfer, or
/// the portion left outstanding as customer credit (loan).
///
/// A sale's [payments] rows always sum to its `total_minor_units`. They are
/// the authoritative allocation of the bill; the `sales.payment_method`
/// header is only a derived summary (`CASH`, `BANK`, `LOAN` or `MIXED`).
/// Sales written before mixed payments existed have no rows — readers must
/// fall back to the header fields for them.
class SalePayment {
  final String id;
  final String saleId;

  /// `CASH`, `BANK` or `LOAN`. LOAN is money owed, not money collected.
  final String method;
  final int amountMinorUnits;

  /// The bank it went into; null for cash, for loan and when nobody said.
  final String? bankName;
  final DateTime createdAt;

  const SalePayment({
    required this.id,
    required this.saleId,
    required this.method,
    required this.amountMinorUnits,
    this.bankName,
    required this.createdAt,
  });

  Map<String, dynamic> toMap() => {
    'id': id,
    'sale_id': saleId,
    'method': method,
    'amount_minor_units': amountMinorUnits,
    'bank_name': bankName,
    'created_at': createdAt.toIso8601String(),
  };

  factory SalePayment.fromMap(Map<String, dynamic> map) => SalePayment(
    id: map['id'] as String,
    saleId: map['sale_id'] as String,
    method: map['method'] as String,
    amountMinorUnits: (map['amount_minor_units'] as num).toInt(),
    bankName: map['bank_name'] as String?,
    createdAt: DateTime.parse(map['created_at'] as String),
  );
}

/// Derives the `sales.payment_method` header for a payment split.
///
///   * nothing collected            -> `LOAN`
///   * a single CASH tender         -> `CASH`
///   * only BANK, in any banks      -> `BANK`
///   * anything else                -> `MIXED`
///
/// Callers must validate the split first (positive amounts, cash and
/// loan once, each bank once, sum == sale total); this only classifies it.
String deriveSalePaymentMethod(Iterable<SalePayment> payments) {
  var cash = 0;
  var bank = 0;
  final methods = <String>{};
  for (final payment in payments) {
    methods.add(payment.method);
    if (payment.method == 'CASH') {
      cash += payment.amountMinorUnits;
    } else if (payment.method == 'BANK') {
      bank += payment.amountMinorUnits;
    }
  }
  if (cash + bank == 0) return 'LOAN';
  if (methods.length == 1) return methods.first;
  return 'MIXED';
}
