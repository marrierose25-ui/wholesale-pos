import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

/// Derives what each of a customer's documents (credit sales and checked bulk
/// orders) still owes after their pooled repayments, using the same
/// oldest-first allocation on both backends.
class CustomerBalances {
  final CreditRepository credit;
  final BulkOrderRepository? bulkOrders;
  final SaleRepository? sales;
  final String? userId;

  const CustomerBalances({
    required this.credit,
    this.bulkOrders,
    this.sales,
    this.userId,
  });

  /// Remaining amount per document id (sale id or bulk order id).
  Future<Map<String, int>> remainingByDocument(String customerId) async {
    final repayments = await credit.listRepayments(customerId: customerId);
    final debts = <CreditDebt>[];

    final saleRepo = sales;
    if (saleRepo != null) {
      try {
        final list = await saleRepo.getSales(
          userId: userId,
          status: 'COMPLETED',
        );
        for (final s in list) {
          if (s.customerId != customerId) continue;
          final loan = s.loanMinorUnits;
          if (loan <= 0) continue;
          debts.add(
            CreditDebt(
              id: s.id,
              kind: 'SALE',
              at: s.createdAt,
              amount: loan,
            ),
          );
        }
      } catch (_) {
        // A failed sale read leaves the bulk side intact.
      }
    }

    final bulkRepo = bulkOrders;
    if (bulkRepo != null) {
      try {
        final orders = await bulkRepo.list();
        for (final o in orders) {
          if (o.customerId != customerId ||
              o.checkedAt == null ||
              o.isCancelled) {
            continue;
          }
          final totals = o.totals;
          final amount = totals.itemsBalance + totals.workersBalance;
          if (amount <= 0) continue;
          debts.add(
            CreditDebt(
              id: o.id,
              kind: 'BULK',
              at: o.checkedAt!,
              amount: amount,
            ),
          );
        }
      } catch (_) {
        // A failed bulk read leaves the sale side intact.
      }
    }

    final pooled = [
      for (final r in repayments)
        CreditPayment(at: r.createdAt, amount: r.totalMinorUnits),
    ];
    return allocateCredit(debts: debts, pooled: pooled);
  }
}
