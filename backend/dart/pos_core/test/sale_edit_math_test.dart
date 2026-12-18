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
}
