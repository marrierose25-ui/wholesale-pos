import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/salesman.dart';

void main() {
  test('return refunds only the money above the remaining sale value', () {
    final now = DateTime(2026, 12, 30);
    SalesmanSale sale(int paid) => SalesmanSale(
      id: 's',
      saleNo: 1,
      itemId: 'i',
      itemName: 'Sugar',
      unit: 'Piece',
      customerId: 'c',
      customerName: 'Customer',
      quantityMilliunits: 10000,
      unitPriceMinorUnits: 10000,
      createdAt: now,
      payments: [
        SalesmanPayment(
          id: 'p',
          saleId: 's',
          method: 'CASH',
          amountMinorUnits: paid,
          createdAt: now,
        ),
      ],
    );
    expect(sale(60000).refundForReturn(3000), 0);
    expect(sale(60000).refundForReturn(5000), 10000);
    expect(sale(100000).refundForReturn(3000), 30000);
  });
}
