import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

/// Every amount a person can sell, not a few chosen ones: each thousandth from
/// 0.001 to 20 of a unit. The server's functions go through the same numbers
/// in every_amount_test.sql and every_amount_test.ts, and CI runs this file in
/// a browser too, where whole numbers are kept in another way.
void main() {
  // How many thousandths of the smallest unit the sold unit holds.
  const sizes = [
    1000, 333, 1500, 2000, 6000, 7000, 12000, 24000, 25000, 48000, 50000, //
    84000, 100000, 144000, 999999,
  ];
  const prices = [0, 1, 99, 100, 333, 12345, 100000, 7654321, 99999999];
  int halfUp(int a, int b) =>
      ((BigInt.from(a) * BigInt.from(b) * BigInt.two + BigInt.from(1000)) ~/
              BigInt.from(2000))
          .toInt();

  test('what leaves the stock and what Warehouse gives are the same', () {
    for (final size in sizes) {
      for (var sold = 1; sold <= 20000; sold++) {
        final out = CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits: sold,
          unitFactorMilliunits: size,
        );
        final asked = WarehouseQuantity.forSale(
          billedMilliunits: sold,
          unitFactorMilliunits: size,
          billedUnitAvailable: true,
        );
        final given = asked.billedUnit
            ? halfUp(asked.milliunits, size)
            : asked.milliunits;
        if (out != halfUp(sold, size) || given != out) {
          fail('$sold of $size: out $out, asked ${asked.milliunits}');
        }
      }
    }
  });

  test('every amount costs price times quantity, to the nearest cent', () {
    for (final price in prices) {
      for (var sold = 1; sold <= 20000; sold++) {
        final total = MoneyUtils.tryLineTotalMinorUnits(price, sold);
        if (total != halfUp(price, sold)) fail('$sold at $price: $total');
      }
    }
  });

  test('what is shown is what is read, for every amount and every price', () {
    for (var n = 0; n <= 1000000; n++) {
      final quantity = MoneyUtils.milliunitsToString(n);
      final money = MoneyUtils.minorUnitsToString(n);
      if (MoneyUtils.stringToMilliunits(quantity) != n ||
          MoneyUtils.stringToMinorUnits(money) != n) {
        fail('$n is shown as $quantity and $money');
      }
    }
  });

  test('an amount that is still being typed is read, a strange one is not', () {
    expect(MoneyUtils.stringToMilliunits('2.'), 2000);
    for (final text in ['.5', '1.2345', '2,5,1', '1/2', '-1', '1e3', '٢']) {
      expect(MoneyUtils.stringToMilliunits(text), isNull, reason: text);
    }
  });
}
