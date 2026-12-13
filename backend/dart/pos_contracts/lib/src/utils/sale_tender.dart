import 'money_utils.dart';

/// How a sale's tenders are described in lists and detail views.
///
/// A sale stores one header `payment_method` and, from schema v35, the split
/// that produced it in `sale_payments`. The header is enough for a single
/// tender, but a MIXED sale collects cash and bank at the till and leaves a
/// remainder on credit — describing that as "Cash" tells the owner the drawer
/// took money it never received, and hides the debt entirely. Both the ledger
/// row and the sale-details sheet call this so the two surfaces can never
/// disagree.
class SaleTender {
  /// The header label for a sale, used when there is no split to show.
  ///
  /// `BANK` reads "Bank Transfer" in the detail sheet, so callers that need a
  /// short list label pass [short] and get "Bank".
  static String headerLabel(String paymentMethod, {bool short = false}) {
    switch (paymentMethod) {
      case 'LOAN':
        return 'Loan';
      case 'BANK':
        return short ? 'Bank' : 'Bank Transfer';
      case 'MIXED':
        return 'Mixed';
      default:
        return 'Cash';
    }
  }

  /// Describes a sale's tenders, e.g. `Cash 1,000.00 Br + Bank 500.00 Br`.
  ///
  /// Falls back to [headerLabel] when the sale carries no split (rows written
  /// before `sale_payments` existed, or a header whose tenders were never
  /// stored), so the text degrades to exactly what it said before.
  static String describe(
    String paymentMethod,
    List<({String method, int amountMinorUnits})> payments, {
    bool short = false,
  }) {
    if (payments.isEmpty) return headerLabel(paymentMethod, short: short);
    final parts = [
      for (final p in payments)
        '${headerLabel(p.method, short: true)} '
            '${MoneyUtils.formatBr(p.amountMinorUnits)}',
    ];
    return parts.join(' + ');
  }
}
