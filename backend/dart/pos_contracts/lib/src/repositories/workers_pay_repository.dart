import 'package:pos_core/register.dart';

/// Round 4 H1: the workers' pay ledger. One ledger per shop: workers earn
/// when purchases land (PURCHASE / PURCHASE_EDIT) and when they load bulk
/// orders (BULK_LOAD / BULK_RETURN); the owner pays from the register
/// (PAYOUT), which brings the balance down. The balance is the SUM of the
/// entry amounts; payouts are negative.
abstract class WorkersPayRepository {
  /// The current balance: SUM(amount_minor_units) over every entry.
  Future<int> balance();

  /// Ledger entries, newest first, optionally in a created-at window.
  Future<List<WorkersPayEntry>> entries({DateTime? from, DateTime? to, bool window = false});

  /// What the payout with this cash movement id was for; null when the
  /// ledger does not hold it.
  Future<WorkersPayPayment?> payment(String movementId);

  /// Owner only (device and server): pays workers from the register. ONE
  /// transaction inserting a WITHDRAWAL cash movement with purpose
  /// 'WORKERS_PAY' and the negative PAYOUT entry. Refuses when
  /// [amountMinor] exceeds the balance or the cash in the drawer.
  /// Returns the payout's cash movement id.
  Future<String> payWorkers({
    required int amountMinor,
    required String userId,
    String? note,
  });
}
