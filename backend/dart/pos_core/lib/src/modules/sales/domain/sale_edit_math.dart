import 'refund_way.dart';

/// One rewritten sale line. [quantityMilliunits] and [unitPriceMinorUnits]
/// are expressed in the chosen billed unit ([unitIndex] in the product's
/// biggest → smallest chain).
class SaleEditLine {
  final String productId;
  final int unitIndex;
  final int quantityMilliunits;
  final int unitPriceMinorUnits;

  const SaleEditLine({
    required this.productId,
    required this.unitIndex,
    required this.quantityMilliunits,
    required this.unitPriceMinorUnits,
  });
}

/// The whole sale rewrite. [newPayments] is the split for the *entire*
/// sale, not a delta. [kind] is ITEMS, PAYMENTS or RETURN.
class SaleEdit {
  final String saleId;
  final int expectedRevision;
  final List<SaleEditLine> newLines;
  final SalePaymentSplit newPayments;
  final String kind;
  final String? note;

  /// How the money of a RETURN goes back. [newPayments] is then worked out
  /// with [SaleEditMath.afterRefund] and what the caller gives is not used.
  final RefundWay? refund;

  const SaleEdit({
    required this.saleId,
    required this.expectedRevision,
    required this.newLines,
    required this.newPayments,
    required this.kind,
    this.note,
    this.refund,
  });
}

/// Pure math shared by the local sale-edit repository and the server core.
/// No SQLite, no client totals: every figure here is derived from the old
/// and new sale lines/payment split.
class SaleEditLineQty {
  final String productId;
  final int quantityMilliunits;
  final int? unitCostMm;

  const SaleEditLineQty({
    required this.productId,
    required this.quantityMilliunits,
    this.unitCostMm,
  });
}

/// Whole-sale payment split. [loan] is money left on the customer's credit.
class SalePaymentSplit {
  final int cash;
  final int bank;
  final int loan;

  /// The bank of [bank]; null keeps the one the sale already has.
  final String? bankName;

  const SalePaymentSplit({
    required this.cash,
    required this.bank,
    required this.loan,
    this.bankName,
  });

  int get total => cash + bank + loan;
}

abstract final class SaleEditMath {
  /// Smallest-unit stock movement per product: new quantity minus old
  /// quantity. Positive means stock goes OUT; negative means stock comes
  /// back IN. Products whose quantity did not change are omitted.
  static Map<String, int> stockDeltas({
    required List<SaleEditLineQty> oldLines,
    required List<SaleEditLineQty> newLines,
  }) {
    final deltas = <String, int>{};
    for (final line in oldLines) {
      deltas[line.productId] =
          (deltas[line.productId] ?? 0) - line.quantityMilliunits;
    }
    for (final line in newLines) {
      deltas[line.productId] =
          (deltas[line.productId] ?? 0) + line.quantityMilliunits;
    }
    deltas.removeWhere((_, delta) => delta == 0);
    return deltas;
  }

  /// Signed change per payment method: new minus old.
  static ({int cash, int bank, int loan}) paymentDeltas(
    SalePaymentSplit oldSplit,
    SalePaymentSplit newSplit,
  ) => (
    cash: newSplit.cash - oldSplit.cash,
    bank: newSplit.bank - oldSplit.bank,
    loan: newSplit.loan - oldSplit.loan,
  );

  /// What is left of a sale's payments after [amount] went back by [way].
  /// The money given comes off the payment of the same kind first, then off
  /// the other one. More than was paid comes off the loan: [owedAgain] is that
  /// part, which the customer owes again, for they have the money now.
  static ({SalePaymentSplit left, int cash, int bank, int owedAgain})
  afterRefund(SalePaymentSplit old, int amount, RefundWay way) {
    way.check();
    if (way.method == 'LOAN') {
      if (amount > old.loan) {
        throw Exception('Only the part on loan can come off the loan.');
      }
      return (
        left: SalePaymentSplit(
          cash: old.cash,
          bank: old.bank,
          loan: old.loan - amount,
        ),
        cash: 0,
        bank: 0,
        owedAgain: 0,
      );
    }
    final given = way.split(amount);
    final cashOver = given.cash > old.cash ? given.cash - old.cash : 0;
    final bankOver = given.bank > old.bank ? given.bank - old.bank : 0;
    final cashFree = old.cash - (given.cash - cashOver);
    final bankFree = old.bank - (given.bank - bankOver);
    final fromCash = bankOver < cashFree ? bankOver : cashFree;
    final fromBank = cashOver < bankFree ? cashOver : bankFree;
    final owedAgain = cashOver - fromBank + bankOver - fromCash;
    return (
      left: SalePaymentSplit(
        cash: cashFree - fromCash,
        bank: bankFree - fromBank,
        loan: old.loan - owedAgain,
      ),
      cash: given.cash,
      bank: given.bank,
      owedAgain: owedAgain,
    );
  }
}
