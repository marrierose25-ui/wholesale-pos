import 'package:material_ui/material_ui.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../customers/customers_screen.dart';

/// Credit — the receivables desk (Round 3, E1/E2): the customer list with
/// the "Owes money" pill selected. Tapping a customer opens their credit
/// page (`CustomerCreditScreen`), where repayments are recorded and the
/// statement is printed. Balances are always derived by [CreditRepository];
/// nothing here stores a running total.
class CreditScreen extends StatelessWidget {
  final CreditRepository creditRepository;

  /// Optional: attributes cash repayments to the open drawer.
  final ShiftRepository? shiftRepository;
  final User currentUser;
  final VoidCallback? onDataChanged;

  /// The customer's checked bulk orders appear on the credit page.
  final BulkOrderRepository? bulkOrders;

  /// The customer's credit sales appear on the credit page.
  final SaleRepository? saleRepository;

  const CreditScreen({
    super.key,
    required this.creditRepository,
    this.shiftRepository,
    required this.currentUser,
    this.onDataChanged,
    this.bulkOrders,
    this.saleRepository,
  });

  @override
  Widget build(BuildContext context) {
    return CustomersScreen(
      creditRepository: creditRepository,
      currentUser: currentUser,
      onDataChanged: onDataChanged,
      shiftRepository: shiftRepository,
      bulkOrders: bulkOrders,
      saleRepository: saleRepository,
      owesOnly: true,
    );
  }
}
