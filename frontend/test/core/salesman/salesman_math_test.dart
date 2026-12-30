import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/salesman.dart';

void main() {
  test('returns require given goods, a reason and remaining quantity', () {
    final now = DateTime(2026, 12, 30);
    SalesmanSale sale({bool given = true}) => SalesmanSale(
      id: 's', saleNo: 1, itemId: 'i', itemName: 'Sugar', unit: 'Piece',
      customerId: 'c', customerName: 'Customer', quantityMilliunits: 10000,
      unitPriceMinorUnits: 10000, createdAt: now, givenAt: given ? now : null,
      returns: [SalesmanReturn(id: 'r', saleId: 's', quantityMilliunits: 5000,
        cashMinorUnits: 0, bankMinorUnits: 0, reason: 'Return', createdBy: 'u', createdAt: now)],
    );
    expect(() => sale(given: false).checkReturn(1000, 'Reason'), throwsException);
    expect(() => sale().checkReturn(0, 'Reason'), throwsException);
    expect(() => sale().checkReturn(1000, ' '), throwsException);
    expect(() => sale().checkReturn(6000, 'Reason'), throwsA(
      predicate((e) => e.toString().contains('5 Piece'))));
    sale().checkReturn(5000, 'Reason');
  });

  test('book rows attach returns to their own sales', () {
    final now = DateTime(2026, 12, 30).toIso8601String();
    final book = SalesmanBook.fromRows({
      'sales': [
        for (final id in ['s1', 's2'])
          {'id': id, 'item_id': 'i', 'customer_id': 'c', 'sale_no': 1,
           'quantity_milliunits': 10000, 'unit_price_minor_units': 10000, 'created_at': now},
      ],
      'returns': [
        {'id': 'r', 'sale_id': 's2', 'quantity_milliunits': 3000,
         'cash_minor_units': 30000, 'bank_minor_units': 0, 'reason': 'Return',
         'created_by': 'u', 'created_at': now},
      ],
    });
    expect(book.sale('s1').returnedMilliunits, 0);
    expect(book.sale('s2').returnedMilliunits, 3000);
    expect(book.sale('s2').remaining, 100000);
  });

  test('undone payments do not count or wait for approval', () {
    final now = DateTime(2026, 12, 30);
    for (final status in ['APPROVED', 'PENDING', 'REJECTED']) {
      final payment = SalesmanPayment(saleId: 's', method: 'CASH',
        amountMinorUnits: 60000, createdAt: now, status: status, undoneAt: now);
      expect(payment.counts, isFalse);
      expect(payment.isWaiting, isFalse);
    }
  });

  test('received totals deduct refunds by payment method', () {
    final now = DateTime(2026, 12, 30);
    final book = SalesmanBook(sales: [
      SalesmanSale(id: 's', saleNo: 1, itemId: 'i', itemName: 'Sugar',
        unit: 'Piece', customerId: 'c', customerName: 'Customer',
        quantityMilliunits: 10000, unitPriceMinorUnits: 10000, createdAt: now,
        refundCashMinorUnits: 1000, refundBankMinorUnits: 2000,
        payments: [
          SalesmanPayment(id: 'p1', saleId: 's', method: 'CASH', amountMinorUnits: 60000, createdAt: now),
          SalesmanPayment(id: 'p2', saleId: 's', method: 'BANK', amountMinorUnits: 40000, createdAt: now),
        ],
        returns: [SalesmanReturn(id: 'r', saleId: 's', quantityMilliunits: 1000,
          cashMinorUnits: 3000, bankMinorUnits: 4000, reason: 'Return',
          createdBy: 'u', createdAt: now)]),
    ]);
    expect(book.received('CASH'), 56000);
    expect(book.received('BANK'), 34000);
  });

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
