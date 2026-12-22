import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  final t0 = DateTime.utc(2026, 12, 17, 8);

  BulkOrderLine line() => BulkOrderLine(
    id: 'L1',
    orderId: 'O1',
    lineNo: 1,
    productId: 'P1',
    productNameSnapshot: 'Sugar',
    quantityMilliunits: 2000,
    listPriceMinorUnits: 10000,
    unitPriceMinorUnits: 10000,
    createdAt: t0,
    updatedAt: t0,
  );

  BulkOrderTake take() => BulkOrderTake(
    id: 'T1',
    orderId: 'O1',
    lineId: 'L1',
    kind: 'TAKE',
    quantityMilliunits: 2000,
    stockOperationId: 'S1',
    createdBy: 'u1',
    createdAt: t0,
  );

  BulkOrder order({
    String status = 'OPEN',
    DateTime? checkedAt,
    DateTime? paidStepAt,
    DateTime? releasedAt,
    List<BulkOrderLine> lines = const [],
    List<BulkOrderTake> takes = const [],
  }) => BulkOrder(
    id: 'O1',
    customerId: 'C1',
    storeId: 'S1',
    status: status,
    createdBy: 'u1',
    createdAt: t0,
    updatedAt: t0,
    checkedAt: checkedAt,
    paidStepAt: paidStepAt,
    releasedAt: releasedAt,
    lines: lines,
    takes: takes,
  );

  test('step follows Created → Check → Paid → Release → Finished', () {
    expect(order().step, BulkOrderStep.created);
    expect(order(checkedAt: t0).step, BulkOrderStep.checked);
    expect(order(checkedAt: t0, paidStepAt: t0).step, BulkOrderStep.paid);
    expect(
      order(checkedAt: t0, paidStepAt: t0, releasedAt: t0).step,
      BulkOrderStep.released,
    );
    expect(
      order(
        checkedAt: t0,
        paidStepAt: t0,
        releasedAt: t0,
        lines: [line()],
        takes: [take()],
      ).step,
      BulkOrderStep.finished,
    );
  });

  test('cancelled overrides the other steps', () {
    expect(
      order(status: 'CANCELLED', checkedAt: t0, paidStepAt: t0).step,
      BulkOrderStep.cancelled,
    );
  });
}
