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

  static CreditRepayment _repaymentFromJson(Map<String, dynamic> row) =>
      CreditRepayment(
        id: row['id'] as String,
        customerId: row['customer_id'] as String,
        cashMinorUnits: (row['cash_minor_units'] as num).toInt(),
        bankMinorUnits: (row['bank_minor_units'] as num).toInt(),
        note: row['note'] as String?,
        shiftId: row['shift_id'] as String?,
        createdBy: row['created_by'] as String,
        createdAt: DateTime.parse(row['created_at'] as String),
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
  Future<List<CustomerCredit>> listCustomerCredits() async {
    final res = await _api.call('list_credit_customer_credits');
    final rows = res['credits'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map((row) {
      final customer = _customerFromJson(
        Map<String, dynamic>.from(row['customer'] as Map),
      );
      return CustomerCredit(
        customer: customer,
        outstandingMinorUnits:
            (row['outstanding_minor_units'] as num).toInt(),
      );
    }).toList();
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

  @override
  Future<int> customerDebtMinorUnits(String customerId) async {
    final res = await _api.call('credit_customer_balance', {
      'customer_id': customerId,
    });
    return ((res['debt_minor_units'] as num?) ?? 0).toInt();
  }

  @override
  Future<int> customerRepaidMinorUnits(String customerId) async {
    final res = await _api.call('credit_customer_balance', {
      'customer_id': customerId,
    });
    return ((res['repaid_minor_units'] as num?) ?? 0).toInt();
  }

  @override
  Future<int> customerOutstandingMinorUnits(String customerId) async {
    final res = await _api.call('credit_customer_balance', {
      'customer_id': customerId,
    });
    return ((res['outstanding_minor_units'] as num?) ?? 0).toInt();
  }

  @override
  Future<Map<String, int>> loanCancelCredits(String customerId) async {
    final res = await _api.call('loan_cancel_credits', {
      'customer_id': customerId,
    });
    final raw = res['credits'];
    if (raw is! Map) return const {};
    return {
      for (final e in raw.entries)
        e.key.toString(): (e.value as num).toInt(),
    };
  }

  @override
  Future<List<CreditRepayment>> listRepayments({String? customerId}) async {
    final res = await _api.call('list_credit_repayments', {
      if (customerId != null) 'customer_id': customerId,
    });
    final rows = res['repayments'];
    if (rows is! List) return const [];
    return rows
        .whereType<Map<String, dynamic>>()
        .map(_repaymentFromJson)
        .toList();
  }

  @override
  Future<void> recordRepayment({
    required String id,
    required String customerId,
    required int cashMinorUnits,
    required int bankMinorUnits,
    String? note,
    String? shiftId,
    required String createdBy,
    required DateTime createdAt,
  }) =>
      _api.call('record_credit_repayment', {
        'repayment': {
          'id': id,
          'customer_id': customerId,
          'cash_minor_units': cashMinorUnits,
          'bank_minor_units': bankMinorUnits,
          'note': note,
          'shift_id': shiftId,
          'created_by': createdBy,
          'created_at': createdAt.toIso8601String(),
        },
      }).then((_) {});
}
