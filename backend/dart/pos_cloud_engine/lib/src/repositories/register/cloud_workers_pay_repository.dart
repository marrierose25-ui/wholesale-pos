import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/register.dart';
import 'package:uuid/uuid.dart';

import '../../api/cloud_api_client.dart';

/// Web/PWA [WorkersPayRepository] over the `pos-api` Edge Function (H1).
///
/// `get_workers_pay` reads the balance + ledger (plain scoped selects);
/// `pay_workers` forwards to `pos_pay_workers`, which is owner-only inside
/// the SQL core and enforces the balance and drawer checks server-side.
/// The payout id is generated on the device so the local and cloud rows
/// share the same deterministic `wp:pay:<movementId>` key.
class CloudWorkersPayRepository implements WorkersPayRepository {
  final CloudApiClient _api;
  final Uuid _uuid;

  CloudWorkersPayRepository(this._api) : _uuid = const Uuid();

  @override
  Future<int> balance() async {
    final json = await _api.call('get_workers_pay');
    return (json['balance'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<List<WorkersPayEntry>> entries({DateTime? from, DateTime? to, bool window = false}) async {
    final json = await _api.call('get_workers_pay', {
      if (from != null) 'period_start': from.toUtc().toIso8601String(),
      if (to != null) 'period_end': to.toUtc().toIso8601String(),
    });
    final entries = _raw(json);
    return _rows(json, window ? workersPayWindow(entries, (json['balance'] as num?)?.toInt() ?? 0) : entries);
  }

  @override
  Future<WorkersPayPayment?> payment(String movementId) async {
    final json = await _api.call('get_workers_pay');
    final found = workersPayPayment(_raw(json), movementId);
    if (found == null) return null;
    return (
      earned: _rows(json, found.earned),
      before: found.before,
      paid: found.paid,
    );
  }

  List<WorkersPayEntry> _raw(Map<String, dynamic> json) {
    final rows = json['entries'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map((row) {
      final map = Map<String, dynamic>.from(row)
        ..remove('customer_id');
      return WorkersPayEntry.fromMap(map);
    }).toList();
  }

  List<WorkersPayEntry> _rows(
    Map<String, dynamic> json,
    List<WorkersPayEntry> entries,
  ) {
    List<Map<String, dynamic>> source(String key) =>
        (json[key] as List? ?? const []).whereType<Map<String, dynamic>>().toList();
    return workersPayRows(entries, purchaseLines: source('purchase_lines'),
      revisions: source('revisions'), takes: source('takes'));
  }

  @override
  Future<String> payWorkers({
    required int amountMinor,
    required String userId,
    String? note,
  }) async {
    final json = await _api.call('pay_workers', {
      'amount_minor_units': amountMinor,
      'note': ?note,
      // The deterministic PAYOUT key: the server core inserts
      // 'wp:pay:<movementId>' with exactly this id.
      'movement_id': _uuid.v4(),
    });
    return (json['id'] as String?) ?? '';
  }
}
