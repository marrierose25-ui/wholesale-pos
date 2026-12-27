import 'dart:math';

import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  test('nothing paid leaves every line free', () {
    final lines = GiveawayMath.spread(0, [
      (quantityMilliunits: 3000, normalMinor: 90000),
    ]);
    expect(lines.single, (unitPrice: 0, discount: 0, total: 0));
  });

  test('the money follows the normal value of the items', () {
    final lines = GiveawayMath.spread(10000, [
      (quantityMilliunits: 1000, normalMinor: 30000),
      (quantityMilliunits: 2000, normalMinor: 10000),
    ]);
    expect([for (final l in lines) l.total], [7500, 2500]);
  });

  test('any amount adds up and matches price, quantity and discount', () {
    final random = Random(7);
    for (var i = 0; i < 5000; i++) {
      final paid = random.nextInt(1 << 32) * (1 + random.nextInt(200));
      final input = [
        for (var n = 1 + random.nextInt(6); n > 0; n--)
          (
            quantityMilliunits: 1 + random.nextInt(900000),
            normalMinor: random.nextBool() ? 0 : random.nextInt(1 << 32),
          ),
      ];
      final lines = GiveawayMath.spread(paid, input);
      expect(lines.fold(0, (sum, l) => sum + l.total), paid);
      for (var n = 0; n < lines.length; n++) {
        final l = lines[n];
        final base =
            (l.unitPrice * input[n].quantityMilliunits + 500) ~/ 1000;
        expect(l.discount, inInclusiveRange(0, base));
        expect(l.total, base - l.discount);
      }
    }
  });
}
