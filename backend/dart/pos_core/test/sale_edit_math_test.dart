import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  test('stock deltas are new minus old per product', () {
    final oldLines = [
      const SaleEditLineQty(
        productId: 'sugar',
        quantityMilliunits: 2000,
        unitCostMm: 1000,
      ),
      const SaleEditLineQty(
        productId: 'flour',
        quantityMilliunits: 1000,
        unitCostMm: 500,
      ),
    ];
    final newLines = [
      const SaleEditLineQty(
        productId: 'sugar',
        quantityMilliunits: 3000,
        unitCostMm: 1000,
      ),
    ];

    final deltas = SaleEditMath.stockDeltas(
      oldLines: oldLines,
      newLines: newLines,
    );

    expect(deltas, {'sugar': 1000, 'flour': -1000});
  });

  test('payment deltas are signed per method', () {
    const oldSplit = SalePaymentSplit(cash: 10000, bank: 2000, loan: 0);
    const newSplit = SalePaymentSplit(cash: 12000, bank: 0, loan: 3000);

    final deltas = SaleEditMath.paymentDeltas(oldSplit, newSplit);

    expect(deltas.cash, 2000);
    expect(deltas.bank, -2000);
    expect(deltas.loan, 3000);
  });

  test('a refund comes off its own kind, then the other, then is owed', () {
    for (final (old, amount, way, left, given, owed) in [
      ((500, 300, 0), 200, RefundWay.cash, (300, 300, 0), (200, 0), 0),
      ((100, 300, 0), 200, RefundWay.cash, (0, 200, 0), (200, 0), 0),
      ((500, 0, 0), 200, const RefundWay('BANK'), (300, 0, 0), (0, 200), 0),
      ((0, 0, 900), 200, RefundWay.cash, (0, 0, 700), (200, 0), 200),
      ((0, 0, 900), 200, RefundWay.offLoan, (0, 0, 700), (0, 0), 0),
      (
        (50, 60, 390),
        200,
        const RefundWay('BOTH', cashMinor: 120),
        (0, 0, 300),
        (120, 80),
        90,
      ),
      // A cash part above the refund is only the refund.
      (
        (500, 0, 0),
        200,
        const RefundWay('BOTH', cashMinor: 900),
        (300, 0, 0),
        (200, 0),
        0,
      ),
    ]) {
      final r = SaleEditMath.afterRefund(
        SalePaymentSplit(cash: old.$1, bank: old.$2, loan: old.$3),
        amount,
        way,
      );
      expect((r.left.cash, r.left.bank, r.left.loan), left);
      expect((r.cash, r.bank), given);
      expect(r.owedAgain, owed);
      expect(r.left.total, old.$1 + old.$2 + old.$3 - amount);
    }
    expect(
      () => SaleEditMath.afterRefund(
        const SalePaymentSplit(cash: 900, bank: 0, loan: 100),
        200,
        RefundWay.offLoan,
      ),
      throwsException,
    );
  });

  test('two banks after a change of the total', () {
    const two = [(name: 'Awash', amount: 300), (name: 'CBE', amount: 700)];
    expect(SaleEditMath.banksFor(two, 1000), two);
    expect(SaleEditMath.banksFor(two, 1200).first.amount, 500);
    // Less comes off the last name first, or off the bank it went back from.
    expect(SaleEditMath.banksFor(two, 900), [two[0], (name: 'CBE', amount: 600)]);
    expect(SaleEditMath.banksFor(two, 200), [(name: 'Awash', amount: 200)]);
    expect(SaleEditMath.banksFor(two, 600, from: 'Awash'), [
      (name: 'CBE', amount: 600),
    ]);
    expect(SaleEditMath.banksFor(two, 0), isEmpty);
    expect(SaleEditMath.banksFor(const [], 5), [(name: null, amount: 5)]);
  });
}
