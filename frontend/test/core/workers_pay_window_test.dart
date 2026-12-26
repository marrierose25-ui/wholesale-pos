import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/register.dart';

WorkersPayEntry entry(String id, String kind, String source, int amount, int day) =>
    WorkersPayEntry(id: id, kind: kind, sourceId: source, amountMinorUnits: amount,
      createdBy: 'owner', createdAt: DateTime(2026, 1, day));

void main() {
  final line = <String, dynamic>{'id':'l1','purchase_id':'p1','product_name':'Sugar',
    'unit':'carton','quantity_milliunits':1000,'workers_price_minor_units':10000};
  final rev = <String, dynamic>{'id':'r1','purchase_id':'p1'};
  List<WorkersPayEntry> rows(List<WorkersPayEntry> e) => workersPayRows(e,
    purchaseLines: [line], revisions: [rev], takes: []);
  test('old unpaid purchase is included and totals match', () {
    final raw = [entry('p','PURCHASE','p1',10000,1)];
    final result = rows(workersPayWindow(raw, 10000));
    expect(result.single.amountMinorUnits, 10000);
    expect(result.single.createdAt, raw.single.createdAt);
  });
  test('edit after a paid purchase shows only the difference', () {
    final raw = [entry('e','PURCHASE_EDIT','r1',5000,3),
      entry('pay','PAYOUT','pay',-10000,2), entry('p','PURCHASE','p1',10000,1)];
    final result = rows(workersPayWindow(raw, 5000));
    expect(result.single.description, 'Purchase edit');
    expect(result.single.amountMinorUnits, 5000);
  });
  test('full payment keeps the paid round and stops before older paid rounds', () {
    final raw = [entry('pay','PAYOUT','pay',-10000,5), entry('p','PURCHASE','p1',10000,4), entry('old-pay','PAYOUT','old',-8000,3), entry('old-p','PURCHASE','p1',8000,2)];
    final window = workersPayWindow(raw, 0);
    expect(window.map((e) => e.id), ['pay', 'p']);
    final result = rows(window);
    expect(result.length, 2);
    expect(result.fold<int>(0, (sum, e) => sum + e.amountMinorUnits), 0);
  });
  test('a payment holds what was earned since the payment before it', () {
    final raw = [
      entry('late', 'PURCHASE', 'p9', 700, 9),
      entry('wp:pay:b', 'PAYOUT', 'b', -9000, 8),
      entry('p3', 'PURCHASE', 'p3', 3000, 7),
      entry('wp:payvoid:x', 'PAYOUT_VOID', 'x', 1000, 6),
      entry('wp:pay:x', 'PAYOUT', 'x', -1000, 5),
      entry('p2', 'BULK_LOAD', 't2', 5000, 4),
      entry('wp:pay:a', 'PAYOUT', 'a', -8000, 3),
      entry('p1', 'PURCHASE', 'p1', 10000, 2),
    ];
    final b = workersPayPayment(raw, 'b')!;
    expect(b.earned.map((e) => e.id), ['p3', 'p2']);
    expect(b.before, 2000);
    expect(b.paid, 9000);
    final a = workersPayPayment(raw, 'a')!;
    expect(a.earned.map((e) => e.id), ['p1']);
    expect(a.before, 0);
    expect(workersPayPayment(raw, 'x')!.earned.map((e) => e.id), ['p2']);
    expect(workersPayPayment(raw, 'nothing'), isNull);
  });
  test('purchase and edit rows add up to the balance', () {
    final raw = [entry('e','PURCHASE_EDIT','r1',5000,3),
      entry('p','PURCHASE','p1',10000,1)];
    final result = rows(workersPayWindow(raw, 15000));
    expect(result.map((e) => e.amountMinorUnits).reduce((a,b) => a+b), 15000);
    expect(result.firstWhere((e) => e.description == 'Purchase edit').createdAt, raw.first.createdAt);
  });
}
