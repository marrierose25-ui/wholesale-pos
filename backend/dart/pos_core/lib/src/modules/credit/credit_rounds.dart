/// Credit rounds and pooled repayment allocation.
///
/// A customer's unpaid balance is the sum of their documents (credit sales and
/// checked bulk orders) minus their pooled repayments. These pure helpers
/// derive how much of each document is still owed and how the debt history
/// splits into rounds (a round opens when the balance goes above zero and
/// closes when it returns to zero or below).
library;

/// One unpaid document: a credit sale or a checked bulk order.
class CreditDebt {
  final String id;

  /// 'SALE' or 'BULK'.
  final String kind;

  /// Document date: the sale's created_at or the bulk order's checked_at.
  final DateTime at;

  /// Still owed after that document's OWN payments.
  final int amount;

  const CreditDebt({
    required this.id,
    required this.kind,
    required this.at,
    required this.amount,
  });
}

/// One pooled repayment row (credit_repayments, 'refund:' rows negative).
class CreditPayment {
  final DateTime at;
  final int amount;

  const CreditPayment({required this.at, required this.amount});
}

/// Spreads [pooled] repayments across [debts], oldest debt first. Returns the
/// remaining amount per debt id.
Map<String, int> allocateCredit({
  required List<CreditDebt> debts,
  required List<CreditPayment> pooled,
}) {
  final sorted = [...debts]
    ..sort((a, b) {
      final byTime = a.at.compareTo(b.at);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
  var pool = 0;
  for (final p in pooled) {
    pool += p.amount;
  }
  final remaining = <String, int>{};
  for (final debt in sorted) {
    final take = pool > 0
        ? (pool < debt.amount ? pool : debt.amount)
        : 0;
    remaining[debt.id] = debt.amount - take;
    pool -= take;
  }
  return remaining;
}

/// One debt/payment event on the credit timeline.
class CreditEvent {
  final DateTime at;

  /// Amount added to the debt (a credit sale or a checked bulk order).
  final int borrowed;

  /// Amount taken off the debt (a repayment or a refund).
  final int repaid;

  /// Money given back for a voided sale (Round 5 A6): raises the debt back
  /// and is reported separately from [repaid].
  final int refunded;

  const CreditEvent({
    required this.at,
    this.borrowed = 0,
    this.repaid = 0,
    this.refunded = 0,
  });
}

/// One credit round: opens when the running balance first goes above zero and
/// closes when it returns to zero or below.
class CreditRound {
  final DateTime start;
  final DateTime? closedAt;
  final int borrowed;
  final int repaid;
  final int refunded;
  final List<CreditEvent> events;

  const CreditRound({
    required this.start,
    this.closedAt,
    required this.borrowed,
    required this.repaid,
    this.refunded = 0,
    required this.events,
  });

  bool get isOpen => closedAt == null;
}

/// Splits [events] into credit rounds, oldest first.
List<CreditRound> buildCreditRounds(List<CreditEvent> events) {
  final sorted = [...events]
    ..sort((a, b) => a.at.compareTo(b.at));
  final rounds = <CreditRound>[];
  var running = 0;
  DateTime? start;
  DateTime? closedAt;
  var borrowed = 0;
  var repaid = 0;
  var refunded = 0;
  var current = <CreditEvent>[];
  DateTime? pendingCloseAt;

  void closeRound() {
    if (start == null) return;
    rounds.add(
      CreditRound(
        start: start!,
        closedAt: closedAt,
        borrowed: borrowed,
        repaid: repaid,
        refunded: refunded,
        events: current,
      ),
    );
    start = null;
    closedAt = null;
    pendingCloseAt = null;
    borrowed = 0;
    repaid = 0;
    refunded = 0;
    current = <CreditEvent>[];
  }

  for (final event in sorted) {
    final next = running + event.borrowed - event.repaid + event.refunded;
    if (running <= 0 && next <= 0) {
      // Nothing owed before or after: this event opens no round.
      continue;
    }
    if (running <= 0) {
      // A refund that raises the balance back right after it reached zero
      // belongs to the same round; any other rise opens a new round.
      final continuesRound =
          start != null &&
          running == 0 &&
          event.refunded > 0 &&
          event.borrowed == 0;
      if (!continuesRound) {
        if (start != null) {
          closedAt = pendingCloseAt ?? event.at;
          closeRound();
        }
        // The balance crosses above zero: start a new round here.
        start = event.at;
        closedAt = null;
        pendingCloseAt = null;
        borrowed = 0;
        repaid = 0;
        refunded = 0;
        current = <CreditEvent>[];
      } else {
        pendingCloseAt = null;
      }
    }
    current.add(event);
    borrowed += event.borrowed;
    repaid += event.repaid;
    refunded += event.refunded;
    running = next;
    if (running <= 0) {
      pendingCloseAt = event.at;
      running = 0;
    }
  }
  if (start != null) {
    if (pendingCloseAt != null) closedAt = pendingCloseAt;
    closeRound();
  }
  return rounds;
}
