import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

void main() {
  test('allocateCredit pays the oldest debt first', () {
    final remaining = allocateCredit(
      debts: [
        CreditDebt(
          id: 'sale-1',
          kind: 'SALE',
          at: DateTime(2026, 12, 1),
          amount: 100,
        ),
        CreditDebt(
          id: 'bulk-1',
          kind: 'BULK',
          at: DateTime(2026, 12, 2),
          amount: 200,
        ),
      ],
      pooled: [CreditPayment(at: DateTime(2026, 12, 3), amount: 150)],
    );
    expect(remaining['sale-1'], 0);
    expect(remaining['bulk-1'], 150);
  });

  test('buildCreditRounds closes a round and opens the next', () {
    final rounds = buildCreditRounds([
      CreditEvent(at: DateTime(2026, 12, 1), borrowed: 100),
      CreditEvent(at: DateTime(2026, 12, 2), repaid: 100),
      CreditEvent(at: DateTime(2026, 12, 3), borrowed: 50),
    ]);
    expect(rounds.length, 2);
    expect(rounds[0].isOpen, isFalse);
    expect(rounds[0].borrowed, 100);
    expect(rounds[0].repaid, 100);
    expect(rounds[1].isOpen, isTrue);
    expect(rounds[1].borrowed, 50);
  });

  test('a void refund stays in the round as refunded (Round 5 A6)', () {
    final rounds = buildCreditRounds([
      CreditEvent(at: DateTime(2026, 12, 1), borrowed: 100),
      CreditEvent(at: DateTime(2026, 12, 2), repaid: 100),
      CreditEvent(at: DateTime(2026, 12, 3), refunded: 30),
    ]);
    expect(rounds.length, 1);
    expect(rounds.single.isOpen, isTrue);
    expect(rounds.single.borrowed, 100);
    expect(rounds.single.repaid, 100);
    expect(rounds.single.refunded, 30);
  });
}
