import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

/// Round 5 C8 (M7): previous balance and statement helpers.
void main() {
  final tA = DateTime.utc(2026, 12, 17, 9);
  final tB = DateTime.utc(2026, 12, 18, 10);
  final tPay = DateTime.utc(2026, 12, 19, 11);

  BulkOrder payment(BulkOrder order, int amount, DateTime at) => BulkOrder(
        id: order.id,
        customerId: order.customerId,
        storeId: order.storeId,
        createdBy: order.createdBy,
        createdAt: order.createdAt,
        updatedAt: at,
        lines: order.lines,
        payments: [
          ...order.payments,
          BulkOrderPayment(
            id: 'P-${order.id}-$amount-${at.microsecondsSinceEpoch}',
            orderId: order.id,
            kind: 'PAYMENT',
            method: 'CASH',
            amountMinorUnits: amount,
            itemsPartMinorUnits: amount,
            workersPartMinorUnits: 0,
            createdBy: 'owner',
            createdAt: at,
          ),
        ],
      );

  BulkOrder faktur(String id, int total, DateTime createdAt,
          {String status = 'OPEN'}) =>
      BulkOrder(
        id: id,
        customerId: 'C1',
        storeId: 'S1',
        status: status,
        createdBy: 'owner',
        createdAt: createdAt,
        updatedAt: createdAt,
        lines: [
          BulkOrderLine(
            id: 'L-$id',
            orderId: id,
            lineNo: 1,
            productId: 'P1',
            productNameSnapshot: 'Widget',
            quantityMilliunits: 1000,
            listPriceMinorUnits: total,
            unitPriceMinorUnits: total,
            createdAt: createdAt,
            updatedAt: createdAt,
          ),
        ],
      );


  test('payments on another faktur do not change this balance', () {
    final first = payment(faktur('FA', 439600, tA), 400000, tPay);
    final second = payment(faktur('FB', 937600, tB), 860400, tPay);
    expect(first.balance, 39600);
    expect(second.balance, 77200);
    expect(BulkOrderMath.totals(second).paid, 860400);
  });
}
