import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 12, 16, 8);

  BulkOrderLine line({
    String id = 'L1',
    int qty = 2000, // 2 billed units
    int factor = 1000,
    int list = 100000,
    int price = 100000,
    int workers = 0,
    int cancelled = 0,
    int? costMm,
  }) => BulkOrderLine(
    id: id,
    orderId: 'O1',
    lineNo: 1,
    productId: 'P1',
    productNameSnapshot: 'Widget',
    unitFactorMilliunits: factor,
    quantityMilliunits: qty,
    listPriceMinorUnits: list,
    unitPriceMinorUnits: price,
    workersPriceMinorUnits: workers,
    unitCostMm: costMm,
    cancelledMilliunits: cancelled,
    createdAt: t0,
    updatedAt: t0,
  );

  BulkOrder orderOf(List<BulkOrderLine> lines) => BulkOrder(
    id: 'O1',
    customerId: 'C1',
    storeId: 'S1',
    createdBy: 'u1',
    createdAt: t0,
    updatedAt: t0,
    lines: lines,
  );

  BulkOrderTake take(String lineId, int qty, {String kind = 'TAKE'}) =>
      BulkOrderTake(
        id: 'T-$lineId-$qty-$kind',
        orderId: 'O1',
        lineId: lineId,
        kind: kind,
        quantityMilliunits: qty,
        stockOperationId: 'SO1',
        createdBy: 'u1',
        createdAt: t0,
      );

  test('Round 6 E1: paid parts are derived from this faktur', () {
    BulkOrder make(int paid, {bool moved = false, bool cancelled = false}) =>
        BulkOrder(
          id: 'O1', customerId: 'C1', storeId: 'S1', createdBy: 'u1',
          createdAt: t0, updatedAt: t0, frontBalance: 20600,
          status: cancelled ? 'CANCELLED' : 'OPEN',
          restMovedAt: moved ? t0 : null,
          lines: [line(qty: 1000, price: 910000, workers: 2600)],
          payments: [
            BulkOrderPayment(
              id: 'P1', orderId: 'O1', kind: 'PAYMENT', method: 'CASH',
              amountMinorUnits: paid, itemsPartMinorUnits: paid,
              workersPartMinorUnits: 0, createdBy: 'u1', createdAt: t0,
            ),
          ],
        );
    final first = make(900000).totals;
    expect(first.grandTotal, 933200);
    expect(first.itemsPaid, 900000);
    expect(first.workersPaid, 0);
    expect(first.frontPaid, 0);
    expect(first.balance, 33200);
    final second = make(920000).totals;
    expect(second.itemsPaid, 910000);
    expect(second.workersPaid, 2600);
    expect(second.frontPaid, 7400);
    expect(make(920000, moved: true).balance, 0);
    expect(make(0, cancelled: true).totals.frontTotal, 0);
  });

  test('multi-unit line: carton factor scales stock qty, totals stay billed', () {
    // 2 cartons (factor 12 pieces) at 100,000 minor per carton.
    final l = line(qty: 2000, factor: 12000, price: 100000);
    expect(BulkOrderMath.smallestQtyMilli(l, 2000), 24000);
    expect(BulkOrderMath.lineItemsTotal(l), 200000);
    expect(BulkOrderMath.activeQty(l), 2000);
  });

  test('discounted line uses final price; list price is display only', () {
    final l = line(list: 100000, price: 80000);
    expect(BulkOrderMath.lineItemsTotal(l), 160000);
    expect(l.listPriceMinorUnits, 100000);
  });

  test('partial cancel reduces totals and untaken', () {
    final l = line(qty: 2000, price: 100000, cancelled: 500);
    expect(BulkOrderMath.activeQty(l), 1500);
    expect(BulkOrderMath.lineItemsTotal(l), 150000);
    expect(BulkOrderMath.untaken(l, const []), 1500);
  });

  test('payment smaller than items balance lands fully on items', () {
    final o = orderOf([line()]);
    final totals = BulkOrderMath.totals(o); // items 200000, workers 0
    final a = BulkOrderMath.allocate(50000, totals);
    expect(a.itemsPart, 50000);
    expect(a.workersPart, 0);
  });

  test('payment covering items + part of workers splits', () {
    final o = orderOf([line(workers: 20000)]);
    // items 200000, workers 40000
    final totals = BulkOrderMath.totals(o);
    final a = BulkOrderMath.allocate(220000, totals);
    expect(a.itemsPart, 200000);
    expect(a.workersPart, 20000);
  });

  test('over-payment is refused', () {
    final o = orderOf([line(workers: 20000)]);
    final totals = BulkOrderMath.totals(o);
    expect(
      () => BulkOrderMath.allocate(300000, totals),
      throwsA(isA<StateError>()),
    );
  });

  test('refund needed after a price-lowering edit', () {
    // Paid 220000 (items 200000 + workers 20000); owner then halves workers.
    final paid = BulkOrder(
      id: 'O1',
      customerId: 'C1',
      storeId: 'S1',
      createdBy: 'u1',
      createdAt: t0,
      updatedAt: t0,
      lines: [line(workers: 10000)], // workers total now 20000 -> 10000? no:
      payments: const [],
    );
    // workers 2 * 10000 = 20000; simulate paid workers 20000 then edit to 0
    final edited = BulkOrder(
      id: 'O1',
      customerId: 'C1',
      storeId: 'S1',
      createdBy: 'u1',
      createdAt: t0,
      updatedAt: t0,
      lines: [line(workers: 0)],
      payments: [
        BulkOrderPayment(
          id: 'P1',
          orderId: 'O1',
          kind: 'PAYMENT',
          method: 'CASH',
          amountMinorUnits: 220000,
          itemsPartMinorUnits: 200000,
          workersPartMinorUnits: 20000,
          createdBy: 'u1',
          createdAt: t0,
        ),
      ],
    );
    expect(paid.id, 'O1');
    final totals = BulkOrderMath.totals(edited);
    final refund = BulkOrderMath.refundNeeded(totals);
    // Round 6: E1. Paid parts are derived from the current totals.
    expect(totals.overpaid, 20000);
    expect(refund, 20000);
  });

  test('refund needed after cancel of a paid line', () {
    final o = BulkOrder(
      id: 'O1',
      customerId: 'C1',
      storeId: 'S1',
      createdBy: 'u1',
      createdAt: t0,
      updatedAt: t0,
      lines: [line(qty: 2000, price: 100000, cancelled: 2000)],
      payments: [
        BulkOrderPayment(
          id: 'P1',
          orderId: 'O1',
          kind: 'PAYMENT',
          method: 'BANK',
          amountMinorUnits: 200000,
          itemsPartMinorUnits: 200000,
          workersPartMinorUnits: 0,
          createdBy: 'u1',
          createdAt: t0,
        ),
      ],
    );
    final totals = BulkOrderMath.totals(o);
    expect(totals.itemsTotal, 0);
    final refund = BulkOrderMath.refundNeeded(totals);
    expect(refund, 200000);
  });

  test('taken/untaken and fulfilment across partial takes', () {
    final l = line(qty: 2000);
    final takes = [take('L1', 1000), take('L1', 500, kind: 'RETURN')];
    expect(BulkOrderMath.taken(l, takes), 500);
    expect(BulkOrderMath.untaken(l, takes), 1500);
    expect(BulkOrderMath.fulfilment(orderOf([l])), 'PARTIAL');
    expect(
      BulkOrderMath.fulfilment(
        BulkOrder(
          id: 'O1',
          customerId: 'C1',
          storeId: 'S1',
          createdBy: 'u1',
          createdAt: t0,
          updatedAt: t0,
          lines: [l],
          takes: [take('L1', 2000)],
        ),
      ),
      'TAKEN',
    );
  });

  test('payment status and number label', () {
    final o = BulkOrder(
      id: 'abcdef123456',
      customerId: 'C1',
      storeId: 'S1',
      createdBy: 'u1',
      createdAt: t0,
      updatedAt: t0,
      lines: [line()],
    );
    expect(o.numberLabel, 'F-ABCDEF'); // Round 5: C1 M1
    expect(BulkOrderMath.paymentStatus(o.totals), 'UNPAID');
    final numbered = BulkOrder(
      id: 'x',
      orderNo: 12,
      customerId: 'C1',
      storeId: 'S1',
      createdBy: 'u1',
      createdAt: t0,
      updatedAt: t0,
    );
    expect(numbered.numberLabel, 'F-00012'); // Round 5: C1
  });

  test('lineCost uses smallest-unit qty at cost_mm', () {
    // 2 cartons factor 12 -> 24 smallest units; cost 500 minor/unit is
    // 500000 cost_mm (millionths of a minor unit per stock milliunit).
    final l = line(qty: 2000, factor: 12000, costMm: 500000);
    // smallest qty 24000 milli = 24 units * 500 = 12000 minor.
    expect(BulkOrderMath.lineCost(l), 12000);
    expect(BulkOrderMath.lineCost(line()), isNull);
  });

  test('itemsTender splits the goods into cash, bank and still owed', () {
    final at = DateTime.utc(2026, 12, 25);
    // Goods 1000, workers 100.
    BulkOrder faktur(List<(String kind, String method, int amount)> payments) =>
        BulkOrder(
          id: 'F',
          customerId: 'C',
          storeId: 'S',
          createdBy: 'o',
          createdAt: at,
          updatedAt: at,
          lines: [
            BulkOrderLine(
              id: 'L',
              orderId: 'F',
              lineNo: 1,
              productId: 'P',
              productNameSnapshot: 'sugar',
              quantityMilliunits: 1000,
              listPriceMinorUnits: 1000,
              unitPriceMinorUnits: 1000,
              workersPriceMinorUnits: 100,
              createdAt: at,
              updatedAt: at,
            ),
          ],
          payments: [
            for (final (i, (kind, method, amount)) in payments.indexed)
              BulkOrderPayment(
                id: '$i',
                orderId: 'F',
                kind: kind,
                method: method,
                amountMinorUnits: amount,
                itemsPartMinorUnits: amount,
                workersPartMinorUnits: 0,
                createdBy: 'o',
                createdAt: at,
              ),
          ],
        );
    expect(BulkOrderMath.itemsTender(faktur([])), (cash: 0, bank: 0, loan: 1000));
    expect(
      BulkOrderMath.itemsTender(
        faktur([('PAYMENT', 'CASH', 300), ('PAYMENT', 'BANK', 400), ('REFUND', 'CASH', 100)]),
      ),
      (cash: 200, bank: 400, loan: 400),
    );
    // Fully paid: the workers' 100 is not part of the goods.
    expect(
      BulkOrderMath.itemsTender(
        faktur([('PAYMENT', 'CASH', 550), ('PAYMENT', 'BANK', 550)]),
      ),
      (cash: 500, bank: 500, loan: 0),
    );
  });
}
