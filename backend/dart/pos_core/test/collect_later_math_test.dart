import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  group('CollectLaterMath', () {
    test('lineOutMilliunits converts the billed line into smallest units', () {
      expect(
        CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits: 2000,
          unitFactorMilliunits: 12000,
        ),
        24000,
      );
      expect(
        CollectLaterMath.lineOutMilliunits(
          billingQuantityMilliunits: 1500,
          unitFactorMilliunits: null,
        ),
        1500,
      );
    });

    test('takeNowMilliunits converts take-now with round-half-up', () {
      expect(
        CollectLaterMath.takeNowMilliunits(
          takeNowBillingMilliunits: 500,
          unitFactorMilliunits: 12000,
        ),
        6000,
      );
      expect(
        CollectLaterMath.takeNowMilliunits(
          takeNowBillingMilliunits: 1,
          unitFactorMilliunits: 1500,
        ),
        2,
      );
    });

    test('waiting never goes negative', () {
      expect(
        CollectLaterMath.waitingMilliunits(
          lineOutMilliunits: 100,
          collectedMilliunits: 70,
          cancelledMilliunits: 20,
        ),
        10,
      );
      expect(
        CollectLaterMath.waitingMilliunits(
          lineOutMilliunits: 100,
          collectedMilliunits: 90,
          cancelledMilliunits: 30,
        ),
        0,
      );
    });
  });
}
