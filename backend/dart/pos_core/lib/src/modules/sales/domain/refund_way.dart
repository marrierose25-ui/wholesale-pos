/// How money goes back to a customer: cash out of the Register, by bank, or
/// part of each. A sale on loan can also take it off the loan.
class RefundWay {
  static const cash = RefundWay('CASH');
  static const offLoan = RefundWay('LOAN');

  /// CASH, BANK, BOTH or LOAN.
  final String method;

  /// The cash part of BOTH; the rest goes by bank.
  final int cashMinor;

  /// The bank the money was sent from.
  final String? bankName;

  const RefundWay(this.method, {this.cashMinor = 0, this.bankName});

  /// The way that gives back exactly these two amounts.
  factory RefundWay.ofAmounts(int cash, int bank, String? bankName) => bank <= 0
      ? RefundWay.cash
      : cash <= 0
      ? RefundWay('BANK', bankName: bankName)
      : RefundWay('BOTH', cashMinor: cash, bankName: bankName);

  /// [total] in cash and by bank. The cash part never goes over [total].
  ({int cash, int bank}) split(int total) {
    final cash = switch (method) {
      'CASH' => total,
      'BOTH' => cashMinor.clamp(0, total),
      _ => 0,
    };
    return (cash: cash, bank: method == 'LOAN' ? 0 : total - cash);
  }

  /// Throws on a method nobody knows or a cash part below zero.
  void check() {
    if (!const {'CASH', 'BANK', 'BOTH', 'LOAN'}.contains(method) ||
        cashMinor < 0) {
      throw Exception('Choose how to give the money back.');
    }
  }

  Map<String, Object?> toJson() => {
    'method': method,
    'cash_minor_units': cashMinor,
    'bank_name': bankName,
  };
}
