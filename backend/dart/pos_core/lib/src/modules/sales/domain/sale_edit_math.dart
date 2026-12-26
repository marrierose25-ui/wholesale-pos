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

  const SaleEdit({
    required this.saleId,
    required this.expectedRevision,
    required this.newLines,
    required this.newPayments,
    required this.kind,
    this.note,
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
}
