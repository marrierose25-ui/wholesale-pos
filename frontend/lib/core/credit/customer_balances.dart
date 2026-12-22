import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

/// Derives what each of a customer's credit sales still owes after their
/// pooled repayments, using the same oldest-first allocation on both backends.
/// Round 5 C10 (M5): faktur debt lives only in Faktur, never here.
class CustomerBalances {
  final CreditRepository credit;

  /// Kept for caller compatibility; faktur debt is no longer pooled here.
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
        Map<String, int> cancelCredits = const {};
        try {
          cancelCredits = await credit.loanCancelCredits(customerId);
        } catch (_) {
          cancelCredits = const {};
        }
        final list = await saleRepo.getSales(
          userId: userId,
          status: 'COMPLETED',
        );
        for (final s in list) {
          if (s.customerId != customerId) continue;
          final loan = s.loanMinorUnits - (cancelCredits[s.id] ?? 0);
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
        // A failed sale read leaves no debts to allocate.
      }
    }

    final pooled = [
      for (final r in repayments)
        CreditPayment(at: r.createdAt, amount: r.totalMinorUnits),
    ];
    return allocateCredit(debts: debts, pooled: pooled);
  }
}
