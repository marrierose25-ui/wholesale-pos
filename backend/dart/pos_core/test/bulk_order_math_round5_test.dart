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

  test('previous balance, statement and cancelled older faktur', () {
    // F-A 439,600 with 400,000 paid before F-B exists.
    final faEarly = payment(faktur('FA', 439600, tA), 400000, tA.add(const Duration(minutes: 1)));
    // F-B 937,600 created later.
    final fb = faktur('FB', 937600, tB);
    // Then 39,600 to F-A and 860,400 to F-B.
    final fa = payment(faEarly, 39600, tPay);
    final fbPaid = payment(fb, 860400, tPay);

    final customerOrders = [fa, fbPaid];

    expect(BulkOrderMath.previousBalance(fbPaid, customerOrders), 39600);
    expect(BulkOrderMath.paidTowardPrevious(fbPaid, customerOrders), 39600);
    expect(
      BulkOrderMath.previousWithBalance(fbPaid, customerOrders).map((o) => o.id),
      ['FA'],
    );

    final stmt = BulkOrderMath.statement(fbPaid, customerOrders);
    expect(stmt.grand, 977200);
    expect(stmt.paid, 900000);
    expect(stmt.remaining, 77200);
    expect(stmt.remaining, fbPaid.balance + fa.balance);

    // A cancelled older faktur is ignored.
    final cancelled = faktur('FC', 500000, tA.subtract(const Duration(days: 1)),
        status: 'CANCELLED');
    final withCancelled = [cancelled, fa, fbPaid];
    expect(BulkOrderMath.previousBalance(fbPaid, withCancelled), 39600);
    expect(
      BulkOrderMath.previousWithBalance(fbPaid, withCancelled).map((o) => o.id),
      ['FA'],
    );
  });
}
