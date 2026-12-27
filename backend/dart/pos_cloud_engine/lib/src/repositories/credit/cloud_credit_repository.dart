import 'package:pos_cloud_engine/src/api/cloud_api_client.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

/// Cloud [CreditRepository]: the receivables directory and repayment ledger
/// served by `pos-api`. Balances are computed server-side from the same
/// loan-tender-minus-repayment rule the local engine uses, so both engines
/// agree on what a customer owes.
class CloudCreditRepository implements CreditRepository {
  final CloudApiClient _api;

  CloudCreditRepository(this._api);

  static PosCustomer _customerFromJson(Map<String, dynamic> row) =>
      PosCustomer(
        id: row['id'] as String,
        name: row['name'] as String,
        phone: row['phone'] as String?,
        notes: row['notes'] as String?,
        customerNo: (row['customer_no'] as num?)?.toInt(),
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: row['updated_at'] == null
            ? null
            : DateTime.parse(row['updated_at'] as String),
        deletedAt: row['deleted_at'] == null
            ? null
            : DateTime.parse(row['deleted_at'] as String),
      );

  @override
  Future<List<PosCustomer>> listCustomers() async {
    final res = await _api.call('list_credit_customers');
    final rows = res['customers'];
    if (rows is! List) return const [];
    return rows
        .whereType<Map<String, dynamic>>()
        .map(_customerFromJson)
        .toList();
  }

  @override
  Future<void> saveCustomer(PosCustomer customer) =>
      _api.call('save_credit_customer', {
        'customer': customer.toMap(),
      }).then((_) {});

  @override
  Future<void> deleteCustomer(
    String customerId, {
    required String actorUserId,
  }) => _api.call('delete_credit_customer', {
    'id': customerId,
    'actor_user_id': actorUserId,
  }).then((_) {});

}
