/// One Addis calendar day of the perpetual register. Every figure is for
/// that day only except [drawerStart]/[drawerEnd], which are the all-time
/// drawer balances at 00:00 and 23:59:59.999 of the day.
class RegisterDay {
  final DateTime day;
  final int drawerStart;
  final int cashSales;
  final int bankSales;
  final int creditRepaymentsCash;
  final int creditsIn;
  final int debitsOut;

  /// Cash given back for ቀሪ እቃ and fakturs (positive).
  final int cashRefunds;
  final int cashPaymentChanges;
  final int drawerEnd;
  final int salesCount;
  final int creditsCount;
  final int debitsCount;
  final int voidedCount;

  /// Cash given back for voided sales and returned items (positive).
  final int voidRefundsCash;

  /// Refunds sent by bank (positive). Never in the drawer, only shown.
  final int bankRefunds;

  /// Workers' pay paid out from the drawer (non-voided WORKERS_PAY rows).
  final int workersPaid;

  /// Cash paid on Salesman sales, less what went back for cancelled ones.
  final int salesmanCash;

  /// The day of the sale edited or voided on this day, e.g. "Dec 21".
  final String? editedSaleFrom;

  const RegisterDay({
    required this.day,
    required this.drawerStart,
    required this.cashSales,
    required this.bankSales,
    required this.creditRepaymentsCash,
    required this.creditsIn,
    required this.debitsOut,
    required this.cashRefunds,
    required this.cashPaymentChanges,
    required this.drawerEnd,
    required this.salesCount,
    required this.creditsCount,
    required this.debitsCount,
    required this.voidedCount,
    this.voidRefundsCash = 0,
    this.bankRefunds = 0,
    this.workersPaid = 0,
    this.salesmanCash = 0,
    this.editedSaleFrom,
  });

  /// Cash that came in on this day (for the one-line drawer check).
  int get sumIn =>
      cashSales +
      creditRepaymentsCash +
      creditsIn +
      (salesmanCash > 0 ? salesmanCash : 0) +
      (cashPaymentChanges > 0 ? cashPaymentChanges : 0);

  /// Cash that went out on this day (for the one-line drawer check).
  int get sumOut =>
      debitsOut +
      workersPaid +
      voidRefundsCash +
      cashRefunds +
      (salesmanCash < 0 ? -salesmanCash : 0) +
      (cashPaymentChanges < 0 ? -cashPaymentChanges : 0);

  bool get hasActivity =>
      sumIn != 0 ||
      sumOut != 0 ||
      bankSales != 0 ||
      bankRefunds != 0 ||
      salesCount + creditsCount + debitsCount + voidedCount > 0;

  bool get reconciles => drawerStart + sumIn - sumOut == drawerEnd;

  Map<String, dynamic> toMap() => {
    'day': day.toIso8601String(),
    'drawer_start': drawerStart,
    'cash_sales': cashSales,
    'bank_sales': bankSales,
    'credit_repayments_cash': creditRepaymentsCash,
    'credits_in': creditsIn,
    'debits_out': debitsOut,
    'cash_refunds': cashRefunds,
    'cash_payment_changes': cashPaymentChanges,
    'drawer_end': drawerEnd,
    'sales_count': salesCount,
    'credits_count': creditsCount,
    'debits_count': debitsCount,
    'voided_count': voidedCount,
    'void_refunds_cash': voidRefundsCash,
    'bank_refunds': bankRefunds,
    'workers_paid': workersPaid,
    'salesman_cash': salesmanCash,
    'edited_sale_from': editedSaleFrom,
  };

  factory RegisterDay.fromMap(Map<String, dynamic> map) => RegisterDay(
    day: DateTime.parse(map['day'] as String),
    drawerStart: (map['drawer_start'] as num?)?.toInt() ?? 0,
    cashSales: (map['cash_sales'] as num?)?.toInt() ?? 0,
    bankSales: (map['bank_sales'] as num?)?.toInt() ?? 0,
    creditRepaymentsCash: (map['credit_repayments_cash'] as num?)?.toInt() ?? 0,
    creditsIn: (map['credits_in'] as num?)?.toInt() ?? 0,
    debitsOut: (map['debits_out'] as num?)?.toInt() ?? 0,
    cashRefunds: (map['cash_refunds'] as num?)?.toInt() ?? 0,
    cashPaymentChanges: (map['cash_payment_changes'] as num?)?.toInt() ?? 0,
    drawerEnd: (map['drawer_end'] as num?)?.toInt() ?? 0,
    salesCount: (map['sales_count'] as num?)?.toInt() ?? 0,
    creditsCount: (map['credits_count'] as num?)?.toInt() ?? 0,
    debitsCount: (map['debits_count'] as num?)?.toInt() ?? 0,
    voidedCount: (map['voided_count'] as num?)?.toInt() ?? 0,
    voidRefundsCash: (map['void_refunds_cash'] as num?)?.toInt() ?? 0,
    bankRefunds: (map['bank_refunds'] as num?)?.toInt() ?? 0,
    workersPaid: (map['workers_paid'] as num?)?.toInt() ?? 0,
    salesmanCash: (map['salesman_cash'] as num?)?.toInt() ?? 0,
    editedSaleFrom: map['edited_sale_from'] as String?,
  );
}
