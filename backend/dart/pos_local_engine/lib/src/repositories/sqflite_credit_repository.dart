import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../sync/sync_outbox.dart';
import 'audit_changes.dart';

/// SQLite [CreditRepository]: the receivables directory and repayment
/// ledger. Balances are always derived — loan tenders on completed sales,
/// minus the debt LOAN collect-later cancellations already credited, minus
/// recorded repayments — never stored, so a voided sale, a cancel or a
/// synced repayment corrects the figure everywhere at once.
class SqfliteCreditRepository implements CreditRepository {
  final Database _db;
  static const _uuid = Uuid();

  SqfliteCreditRepository(this._db);

  static const _customerColumns =
      'id, name, phone, notes, customer_no, created_at, updated_at, deleted_at';

  @override
  Future<List<PosCustomer>> listCustomers() async {
    final rows = await _db.query(
      'pos_customers',
      columns: _customerColumns.split(', '),
      where: 'deleted_at IS NULL',
      orderBy: 'name COLLATE NOCASE ASC, id COLLATE BINARY ASC',
    );
    return rows.map(PosCustomer.fromMap).toList();
  }

  @override
  Future<void> saveCustomer(PosCustomer customer) async {
    final name = customer.name.trim();
    if (name.isEmpty) throw Exception('Customer name is required.');
    final now = DateTime.now();
    final id = customer.id.isEmpty ? _uuid.v4() : customer.id;
    // Berari has a fixed name, no phone, and is never deleted.
    final isBerari = id == 'walk-in' || id == 'giveaway';
    if (isBerari && name != (id == 'walk-in' ? 'Berari' : 'Home/Giveaway')) {
      throw Exception(
        id == 'walk-in'
            ? 'Berari cannot be renamed.'
            : 'Home/Giveaway cannot be renamed.',
      );
    }
    final phone = isBerari ? null : _blankToNull(customer.phone);
    await _db.transaction((txn) async {
      final existing = await txn.query(
        'pos_customers',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      var customerNo = customer.customerNo ??
          (existing.isEmpty ? null : existing.first['customer_no'] as int?);
      // A new customer gets the next local number when the
      // caller did not supply one.
      if (customerNo == null && existing.isEmpty) {
        final rows = await txn.rawQuery(
          'SELECT COALESCE(MAX(customer_no), 0) + 1 AS next '
          'FROM pos_customers',
        );
        customerNo = (rows.first['next'] as num).toInt();
      }
      final row = PosCustomer(
        id: id,
        name: name,
        phone: phone,
        notes: _blankToNull(customer.notes),
        customerNo: customerNo,
        createdAt: customer.createdAt,
        updatedAt: now,
        deletedAt: isBerari ? null : customer.deletedAt,
      );
      await txn.insert(
        'pos_customers',
        row.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await AuditChanges.customer(txn, existing.firstOrNull, row.toMap());
      await _enqueueCustomer(txn, row.id);
    });
  }

  @override
  Future<void> deleteCustomer(
    String customerId, {
    required String actorUserId,
  }) async {
    if (customerId == 'walk-in' || customerId == 'giveaway') {
      throw Exception(
        customerId == 'walk-in'
            ? 'Berari cannot be removed.'
            : 'Home/Giveaway cannot be removed.',
      );
    }
    await _db.transaction((txn) async {
      // Removing a customer is an owner action. A cashier who could
      // delete would hide the debtor whose money the owner is chasing.
      final actors = await txn.query(
        'users',
        columns: ['role', 'is_active'],
        where: 'id = ?',
        whereArgs: [actorUserId],
        limit: 1,
      );
      if (actors.isEmpty ||
          actors.first['role'] != 'OWNER' ||
          actors.first['is_active'] != 1) {
        throw Exception('Only an active owner can remove a customer.');
      }
      final open = await txn.rawQuery(
        "SELECT 1 FROM bulk_orders WHERE customer_id = ? AND archived_at IS NULL AND cancelled_at IS NULL LIMIT 1",
        [customerId],
      );
      if (open.isNotEmpty) throw Exception('This customer still has an open faktur.');
      final updated = await txn.update(
        'pos_customers',
        {'deleted_at': DateTime.now().toIso8601String()},
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [customerId],
      );
      if (updated == 0) throw Exception('Customer not found.');
      final gone = (await txn.query(
        'pos_customers',
        where: 'id = ?',
        whereArgs: [customerId],
      )).single;
      await AuditChanges.customer(
        txn,
        {...gone, 'deleted_at': null},
        gone,
        userId: actorUserId,
      );
      await _enqueueCustomer(txn, customerId);
    });
  }

  Future<void> _enqueueCustomer(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final rows = await txn.query(
      'pos_customers',
      where: 'id = ?',
      whereArgs: [customerId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.posCustomer,
      entityId: customerId,
      payload: {'customer': rows.first},
    );
  }

  static String? _blankToNull(String? v) {
    final t = v?.trim();
    return (t == null || t.isEmpty) ? null : t;
  }
}
