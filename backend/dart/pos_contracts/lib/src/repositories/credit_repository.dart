import 'package:pos_core/pos_core.dart';

/// One customer's credit standing: who they are plus what they owe.
class CustomerCredit {
  final PosCustomer customer;

  /// Outstanding loan balance in minor units: loan tenders on completed
  /// sales minus LOAN collect-later cancel credits minus recorded
  /// repayments. Negative means the shop owes the customer a
  /// refund/credit.
  final int outstandingMinorUnits;

  const CustomerCredit({
    required this.customer,
    required this.outstandingMinorUnits,
  });
}

/// Customer credit / receivables: the POS-side directory of parties who owe
/// money on loan sales, plus the repayment ledger that collects it.
///
/// A customer's balance is derived, never stored: it is always
/// `SUM(LOAN sale_payments on COMPLETED sales) - SUM(LOAN collect-later
/// cancel credits on COMPLETED sales) - SUM(credit_repayments)
/// + SUM(itemsBalance of the customer's CHECKED bulk orders)`.
/// Voided sales and their CANCEL rows drop out of the first two terms
/// automatically; append-only repayments keep the third auditable; a bulk
/// order's workers' price is never part of the debt.
abstract class CreditRepository {
  /// Active (non-deleted) customers, alphabetical.
  Future<List<PosCustomer>> listCustomers();

  /// Every customer with their outstanding balance, highest debt first.
  /// Includes zero-balance customers so the directory stays complete.
  Future<List<CustomerCredit>> listCustomerCredits();

  /// Creates or updates a customer. Names must be non-empty; [id] null
  /// creates.
  Future<void> saveCustomer(PosCustomer customer);

  /// Soft-deletes a customer. Their sales and repayments are preserved —
  /// the debt history must survive the directory entry.
  ///
  /// Only an active owner may remove a customer, and only once the
  /// outstanding balance is zero: deleting a debtor would hide the person
  /// who owes the shop money while leaving the debt unreachable in the
  /// directory. [actorUserId] is the operator performing the removal.
  Future<void> deleteCustomer(
    String customerId, {
    required String actorUserId,
  });

  /// Net loan debt booked against [customerId] on completed sales — loan
  /// tenders minus LOAN collect-later cancel credits — in minor units.
  Future<int> customerDebtMinorUnits(String customerId);

  /// Total repaid by [customerId], in minor units.
  Future<int> customerRepaidMinorUnits(String customerId);

  /// Outstanding = debt - repaid. Negative means overpaid.
  Future<int> customerOutstandingMinorUnits(String customerId);

  /// LOAN collect-later cancel credits per credit sale for [customerId]:
  /// sale id -> sum of refund_minor_units of its CANCEL rows with
  /// refund_method 'LOAN'.
  Future<Map<String, int>> loanCancelCredits(String customerId);

  /// Repayment history for [customerId], newest first. Null lists every
  /// customer's repayments.
  Future<List<CreditRepayment>> listRepayments({String? customerId});

  /// Records one repayment inside a single transaction: validates the
  /// customer exists, the split is positive, and the amount does not exceed
  /// the outstanding balance, then writes the row and enqueues sync.
  ///
  /// [shiftId] attributes any cash portion to that shift's drawer; pass the
  /// active shift when one is open.
  Future<void> recordRepayment({
    required String id,
    required String customerId,
    required int cashMinorUnits,
    required int bankMinorUnits,
    String? note,
    String? shiftId,
    required String createdBy,
    required DateTime createdAt,
  });
}
