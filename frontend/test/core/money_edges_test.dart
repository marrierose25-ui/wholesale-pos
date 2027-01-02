import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';

/// Rounding rules nobody sees until a birr is missing. Each case was a change
/// on purpose in the money code that no test noticed (Dec 2026).
void main() {
  /// Each share is the exact part rounded down or up, the biggest rests get the
  /// extra cent, and on a tie the earlier line does. Counted here in a slow and
  /// simple way, on its own.
  List<int> split(List<(int top, int bottom)> parts, int total) {
    bool bigger(int i, int j) =>
        BigInt.from(parts[i].$1 % parts[i].$2) * BigInt.from(parts[j].$2) >
        BigInt.from(parts[j].$1 % parts[j].$2) * BigInt.from(parts[i].$2);
    final shares = [for (final (top, bottom) in parts) top ~/ bottom];
    final left = {for (var i = 0; i < parts.length; i++) i};
    var open = total - shares.reduce((a, b) => a + b);
    while (open-- > 0) {
      var best = left.first;
      for (final i in left) {
        if (bigger(i, best)) best = i;
      }
      left.remove(best);
      shares[best]++;
    }
    return shares;
  }

  test('a discount is shared to the last cent', () {
    final random = Random(1);
    for (var i = 0; i < 2000; i++) {
      final lines = List.generate(1 + random.nextInt(5), (_) {
        return 1 + random.nextInt(i.isEven ? 12 : 100000);
      });
      final sum = lines.reduce((a, b) => a + b);
      final discount = 1 + random.nextInt(sum);
      expect(
        DiscountAllocation.share(
          lineTotalsMinor: lines,
          discountMinor: discount,
        ),
        split([for (final l in lines) (l * discount, sum)], discount),
        reason: '$lines, discount $discount',
      );
    }
    expect(
      DiscountAllocation.share(lineTotalsMinor: [5, 5, 5], discountMinor: 1),
      [1, 0, 0],
    );
    expect(
      DiscountAllocation.share(lineTotalsMinor: [5, 5], discountMinor: 0),
      [0, 0],
    );
  });

  test('money back for cancelled goods makes the whole, in any steps', () {
    final random = Random(2);
    for (var i = 0; i < 2000; i++) {
      final ordered = 1 + random.nextInt(i.isEven ? 12 : 200000);
      final revenue = random.nextInt(i.isEven ? 20 : 100000);
      var cancelled = 0;
      var back = 0;
      while (cancelled < ordered) {
        final quantity = 1 + random.nextInt(ordered - cancelled);
        final part = CollectLaterMath.cancelRefund(
          revenueMinor: revenue,
          orderedMilliunits: ordered,
          cancelledMilliunits: cancelled,
          qtyMilliunits: quantity,
        );
        expect((part - revenue * quantity / ordered).abs(), lessThan(1.001));
        cancelled += quantity;
        back += part;
        // What came back is never more than a cent from its exact worth.
        expect((back - revenue * cancelled / ordered).abs(), lessThan(0.501));
      }
      expect(back, revenue, reason: '$revenue for $ordered');
    }
  });

  test('the web reads a faktur as the device wrote it', () {
    final row = <String, dynamic>{
      'id': 'f',
      'order_no': 7,
      'customer_id': 'c',
      'store_id': 's',
      'status': 'OPEN',
      'note': 'n',
      'created_by': 'a',
      'checked_by': 'b',
      'paid_step_by': 'c',
      'released_by': 'd',
      'cancelled_by': 'e',
      'archived_by': 'g',
      'rest_moved_by': 'h',
      'front_balance_minor_units': 500,
      'discount_on': 1,
      for (final (i, at) in const [
        'created_at',
        'updated_at',
        'checked_at',
        'paid_step_at',
        'released_at',
        'cancelled_at',
        'archived_at',
        'rest_moved_at',
      ].indexed)
        at: DateTime(2026, 12, i + 1).toIso8601String(),
    };
    expect(BulkOrder.fromMap(row).toMap(), row);
    final bare = {
      for (final MapEntry(:key, :value) in row.entries)
        key: const {
          'id', 'customer_id', 'store_id', 'status', 'created_by', //
          'created_at', 'updated_at',
        }.contains(key)
            ? value
            : null,
    };
    expect(BulkOrder.fromMap(bare).toMap(), {
      ...bare,
      'front_balance_minor_units': 0,
      'discount_on': 0,
    });
  });

  test('a salesman sale can be changed until the goods are given', () {
    bool canEdit([String? done]) => SalesmanSale.fromMap({
      'id': 's',
      'item_id': 'i',
      'customer_id': 'c',
      'created_at': '2026-12-26T09:00:00.000',
      ?done: '2026-12-26T10:00:00.000',
    }).canEdit;
    expect(canEdit(), isTrue);
    expect(canEdit('released_at'), isTrue);
    for (final done in const ['given_at', 'cancelled_at']) {
      expect(canEdit(done), isFalse, reason: done);
    }
  });

  test('cash, bank and loan add up, and an edit says what changed', () {
    const now = SalePaymentSplit(cash: 1, bank: 20, loan: 300);
    expect(now.total, 321);
    expect(
      SaleEditMath.paymentDeltas(
        const SalePaymentSplit(cash: 5, bank: 50, loan: 500),
        now,
      ),
      (cash: -4, bank: -30, loan: -200),
    );
  });
}
