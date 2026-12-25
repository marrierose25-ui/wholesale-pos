import 'package:pos_contracts/pos_contracts.dart';
import 'package:test/test.dart';

void main() {
  test('Round 6: whole amounts omit cents and fractional amounts keep them', () {
    const cases = {
      0: ('0', '0 Br'),
      100: ('1', '1 Br'),
      3760050: ('37600.50', '37,600.50 Br'),
      -50: ('-0.50', '-0.50 Br'),
      -120000: ('-1200', '-1,200 Br'),
    };
    for (final entry in cases.entries) {
      expect(MoneyUtils.minorUnitsToString(entry.key), entry.value.$1);
      expect(MoneyUtils.formatBr(entry.key), entry.value.$2);
    }
  });
}
