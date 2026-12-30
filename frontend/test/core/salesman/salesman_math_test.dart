import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/salesman.dart';

void main() {
  test('returned goods restore stock and reduce sales and profit', () {
    final now = DateTime(2026, 12, 30);
    final book = SalesmanBook(
      items: [SalesmanItem(id: 'i', baseName: 'Sugar', batchNo: 1,
        name: 'Sugar', unit: 'Piece', sellingPriceMinorUnits: 10000,
        quantityMilliunits: 10000, cameAt: now)],
      costs: {'i': 5000},
      sales: [SalesmanSale(id: 's', saleNo: 1, itemId: 'i', itemName: 'Sugar',
        unit: 'Piece', customerId: 'c', customerName: 'Customer',
        quantityMilliunits: 10000, unitPriceMinorUnits: 10000, createdAt: now,
        returns: [SalesmanReturn(id: 'r', saleId: 's', quantityMilliunits: 3000,
          cashMinorUnits: 30000, bankMinorUnits: 0, reason: 'Return',
          createdBy: 'u', createdAt: now)])],
    );
    final totals = book.totalsOf(book.items.single);
    expect(totals.leftMilliunits, 3000);
    expect(totals.salesMinor, 70000);
    expect(totals.profitMinor, 35000);
  });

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
