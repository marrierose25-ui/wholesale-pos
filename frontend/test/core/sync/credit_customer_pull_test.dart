import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// CR-02: on the server, `sales.customer_id` is the TENANT id and the debtor of
/// a loan sale is `credit_customer_id`. The pull applier copied `customer_id`,
/// so every pulled loan sale named the shop as its debtor.

const _tenantId = 'tenant-uuid-0000';
const _customerId = 'c-1';

Map<String, Object?> _saleRow() => {
  'id': 'sale-1',
  'receipt_number': 'REC-1',
  'cashier_id': 'cashier-1',
  'device_id': 'device-1',
  'shift_id': 'shift-1',
  'customer_name': 'Abebe',
  'customer_id': _tenantId,
  'credit_customer_id': _customerId,
  'payment_method': 'LOAN',
  'subtotal_minor_units': 5000,
  'discount_minor_units': 0,
  'total_minor_units': 5000,
  'amount_paid_minor_units': 0,
  'change_minor_units': 0,
  'status': 'COMPLETED',
  'void_reason': null,
  'voided_at': null,
  'voided_by': null,
  'voided_shift_id': null,
  'created_at': '2026-12-01T00:00:00Z',
  'received_at': '2026-12-01T00:00:01Z',
};

class _SingleTableBackend implements SyncBackend {
  _SingleTableBackend(this.rows);

  final Map<String, List<Map<String, Object?>>> rows;

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome(acked: entries.map((e) => e.id).toSet());

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    final table = tables!.single;
    final all = rows[table] ?? const <Map<String, Object?>>[];
    if (cursor != null) return const SyncPullResult.empty();
    if (all.isEmpty) return const SyncPullResult.empty();
    return SyncPullResult(
      changes: {table: all},
      nextCursor: {
        'received_at': '${all.last['received_at']}',
        'id': '${all.last['id']}',
      },
      hasMore: false,
    );
  }
}

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'is_active': 1,
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'cashier-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    // The debtor must already exist locally for the pulled sale's foreign key.
    await db.insert('pos_customers', {
      'id': _customerId,
      'name': 'Abebe',
      'created_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  test('a pulled loan sale names the debtor, not the tenant', () async {
    final backend = _SingleTableBackend({'sales': [_saleRow()]});
    final puller = CloudSyncPuller(backend: backend, db: db);

    await puller.pullNow();

    final sales = await db.query('sales');
    expect(sales, hasLength(1));
    expect(sales.single['customer_id'], _customerId);
    expect(sales.single['customer_id'], isNot(_tenantId));
  });
}
