import 'package:pos_core/pos_core.dart';

/// Customer directory. Loan tenders remain on sales.
abstract class CreditRepository {
  Future<List<PosCustomer>> listCustomers();
  Future<void> saveCustomer(PosCustomer customer);
  Future<void> deleteCustomer(String customerId, {required String actorUserId});
}
