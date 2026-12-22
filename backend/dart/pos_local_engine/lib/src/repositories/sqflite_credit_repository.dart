import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../sync/sync_outbox.dart';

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

  /// Loan amount one sale row contributes to its customer's debt. Sales
  /// with `sale_payments` rows use their LOAN tender; sales written before
  /// the table existed fall back to the header (a LOAN sale owed its full
  /// total, anything else owed nothing).
  static const _saleLoanSql =
      'COALESCE('
      '(SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
      "WHERE sp.sale_id = s.id AND sp.method = 'LOAN'), "
      "CASE WHEN s.payment_method = 'LOAN' "
      'THEN s.total_minor_units ELSE 0 END)';

  /// Money one repayment row has actually settled. A collection taken by the
  /// training account is practice money — it never pays down a real debt, the
  /// same way a demo sale never earns real revenue (see `notDemoOperator`).
  /// Rows written before the outbox guard existed are still on this till, so
  /// the exclusion has to be made here rather than assumed upstream.
  static const _repaidSql =
      'CASE WHEN created_by IN (SELECT id FROM users WHERE is_demo = 1) '
      'THEN 0 ELSE cash_minor_units + bank_minor_units END';

  /// LOAN collect-later cancellations credited against one customer's
  /// COMPLETED sales (F1 D-LOAN): a CANCEL row with refund_method 'LOAN'
  /// reduces the debt directly and writes no credit_repayments row.
  /// [customerExpr] is a SQL expression for the pos customer id — `?` for a
  /// single-customer query, `s.customer_id` inside a per-customer aggregate.
  static String _loanCancelSql(String customerExpr) =>
      'COALESCE((SELECT SUM(pk.refund_minor_units) FROM sale_pickups pk '
      'JOIN sales cs ON cs.id = pk.sale_id AND cs.customer_id = $customerExpr '
      "WHERE cs.status = 'COMPLETED' AND pk.kind = 'CANCEL' "
      "AND pk.refund_method = 'LOAN'), 0)";

  /// Net debt (loan tenders minus LOAN cancel credits) for one customer.
  /// Round 5 C10 (M5): faktur debt lives only in Faktur, never in Customers
  /// credit.
  static Future<int> _debtMinorUnits(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final rows = await txn.rawQuery(
      'SELECT COALESCE(SUM($_saleLoanSql), 0) - ${_loanCancelSql('?')} '
      "AS debt FROM sales s WHERE s.customer_id = ? AND s.status = 'COMPLETED'",
      [customerId, customerId],
    );
    return (rows.first['debt'] as num).toInt();
  }

  /// Outstanding = net debt - repaid (F1 D-LOAN), inside [txn].
  static Future<int> _outstandingMinorUnits(
    DatabaseExecutor txn,
    String customerId,
  ) async {
    final repaidRows = await txn.rawQuery(
      'SELECT COALESCE(SUM($_repaidSql), 0) AS repaid '
      'FROM credit_repayments WHERE customer_id = ?',
      [customerId],
    );
    return await _debtMinorUnits(txn, customerId) -
        (repaidRows.first['repaid'] as num).toInt();
  }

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
  Future<List<CustomerCredit>> listCustomerCredits() async {
    final customers = await listCustomers();
    if (customers.isEmpty) return const [];

    final debtRows = await _db.rawQuery('''
      SELECT s.customer_id AS customer_id,
             SUM($_saleLoanSql) - ${_loanCancelSql('s.customer_id')} AS debt
      FROM sales s
      WHERE s.customer_id IS NOT NULL AND s.status = 'COMPLETED'
      GROUP BY s.customer_id
    ''');
    final debtByCustomer = <String, int>{
      for (final r in debtRows)
        r['customer_id'] as String: (r['debt'] as num).toInt(),
    };

    final repaidRows = await _db.rawQuery('''
      SELECT customer_id, SUM($_repaidSql) AS repaid
      FROM credit_repayments
      GROUP BY customer_id
    ''');
    final repaidByCustomer = <String, int>{
      for (final r in repaidRows)
        r['customer_id'] as String: (r['repaid'] as num).toInt(),
    };

    final credits = [
      for (final c in customers)
        CustomerCredit(
          customer: c,
          outstandingMinorUnits:
              (debtByCustomer[c.id] ?? 0) - (repaidByCustomer[c.id] ?? 0),
        ),
    ]..sort((a, b) => b.outstandingMinorUnits.compareTo(
        a.outstandingMinorUnits,
      ));
    return credits;
  }

  @override
  Future<void> saveCustomer(PosCustomer customer) async {
    final name = customer.name.trim();
    if (name.isEmpty) throw Exception('Customer name is required.');
    final now = DateTime.now();
    final id = customer.id.isEmpty ? _uuid.v4() : customer.id;
    // Round 5 B1: Berari has a fixed name, no phone, and is never deleted.
    final isBerari = id == 'walk-in';
    if (isBerari && name != 'Berari') {
      throw Exception('Berari cannot be renamed.');
    }
    final phone = isBerari ? null : _blankToNull(customer.phone);
    await _db.transaction((txn) async {
      final existing = await txn.query(
        'pos_customers',
        columns: ['customer_no'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      var customerNo = customer.customerNo ??
          (existing.isEmpty ? null : existing.first['customer_no'] as int?);
      // Round 5 A10: a new customer gets the next local number when the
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
      await _enqueueCustomer(txn, row.id);
    });
  }

  @override
  Future<void> deleteCustomer(
    String customerId, {
    required String actorUserId,
  }) async {
    if (customerId == 'walk-in') {
      throw Exception('Berari cannot be removed.');
    }
    await _db.transaction((txn) async {
      // CR-04: removing a customer is an owner action. A cashier who could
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
      // A customer with an outstanding balance must stay in the directory;
      // soft-deleting them would strand the debt off the receivables list.
      final outstanding = await _outstandingMinorUnits(txn, customerId);
      if (outstanding != 0) {
        throw Exception(
          'This customer still owes money. Settle the balance first.',
        );
      }
      // Round 5 C10 (M5): faktur debt lives only in Faktur, so a customer
      // who owes on a faktur is refused here too.
      final fakturRows = await txn.rawQuery('''
        SELECT o.id,
               COALESCE((SELECT SUM(
                 ((l.quantity_milliunits - l.cancelled_milliunits)
                  * l.unit_price_minor_units + 500) / 1000)
                FROM bulk_order_lines l
                WHERE l.order_id = o.id AND l.deleted_at IS NULL), 0)
               + COALESCE((SELECT SUM(
                 ((l.quantity_milliunits - l.cancelled_milliunits)
                  * l.workers_price_minor_units + 500) / 1000)
                FROM bulk_order_lines l
                WHERE l.order_id = o.id AND l.deleted_at IS NULL), 0)
               - COALESCE((SELECT SUM(
                 CASE WHEN p.kind = 'PAYMENT' THEN p.amount_minor_units
                      ELSE -p.amount_minor_units END)
                FROM bulk_order_payments p WHERE p.order_id = o.id), 0)
               AS balance
        FROM bulk_orders o
        WHERE o.customer_id = ? AND o.status = 'OPEN' AND o.cancelled_at IS NULL
      ''', [customerId]);
      for (final row in fakturRows) {
        if ((row['balance'] as num).toInt() > 0) {
          throw Exception(
            'This customer still owes on faktur. Settle it first.',
          );
        }
      }
      final updated = await txn.update(
        'pos_customers',
        {'deleted_at': DateTime.now().toIso8601String()},
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [customerId],
      );
      if (updated == 0) throw Exception('Customer not found.');
      await _enqueueCustomer(txn, customerId);
    });
  }

  @override
  Future<int> customerDebtMinorUnits(String customerId) =>
      _debtMinorUnits(_db, customerId);

  @override
  Future<int> customerRepaidMinorUnits(String customerId) async {
    final rows = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM($_repaidSql), 0) AS repaid
      FROM credit_repayments WHERE customer_id = ?
      ''',
      [customerId],
    );
    return (rows.first['repaid'] as num).toInt();
  }

  @override
  Future<int> customerOutstandingMinorUnits(String customerId) =>
      _outstandingMinorUnits(_db, customerId);

  @override
  Future<Map<String, int>> loanCancelCredits(String customerId) async {
    final rows = await _db.rawQuery(
      'SELECT pk.sale_id AS sale_id, SUM(pk.refund_minor_units) AS credit '
      'FROM sale_pickups pk JOIN sales s ON s.id = pk.sale_id '
      'WHERE s.customer_id = ? AND pk.kind = \'CANCEL\' '
      "AND pk.refund_method = 'LOAN' GROUP BY pk.sale_id",
      [customerId],
    );
    return {
      for (final r in rows)
        r['sale_id'] as String: (r['credit'] as num).toInt(),
    };
  }

  @override
  Future<List<CreditRepayment>> listRepayments({String? customerId}) async {
    final rows = await _db.query(
      'credit_repayments',
      where: customerId == null ? null : 'customer_id = ?',
      whereArgs: customerId == null ? null : [customerId],
      orderBy: 'created_at DESC, rowid DESC',
    );
    return rows.map(CreditRepayment.fromMap).toList();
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
  }) async {
    if (cashMinorUnits < 0 ||
        bankMinorUnits < 0 ||
        cashMinorUnits + bankMinorUnits <= 0) {
      throw Exception('Enter a repayment amount greater than zero.');
    }
    await _db.transaction((txn) async {
      final customer = await txn.query(
        'pos_customers',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [customerId],
        limit: 1,
      );
      if (customer.isEmpty) throw Exception('Customer not found.');

      final outstanding = await _outstandingMinorUnits(txn, customerId);
      final amount = cashMinorUnits + bankMinorUnits;
      if (amount > outstanding) {
        throw Exception(
          'Repayment exceeds the outstanding balance of '
          '${MoneyUtils.formatBr(outstanding)}.',
        );
      }
      if (shiftId != null) {
        final shift = await txn.query(
          'shifts',
          columns: ['id'],
          where: 'id = ?',
          whereArgs: [shiftId],
          limit: 1,
        );
        if (shift.isEmpty) throw Exception('Shift not found.');
      }
      // CR-07: a cash collection is money physically entering a drawer, so it
      // belongs to a register that is open right now. The screen passes the
      // active shift, which can be null after a close; checking only that a
      // shift row exists let a collection land on a shift the cashier had
      // already counted and closed, so the cash was never in anyone's drawer.
      // A bank transfer moves no cash and needs no register at all.
      if (cashMinorUnits > 0) {
        final open = shiftId == null
            ? const <Map<String, Object?>>[]
            : await txn.query(
                'shifts',
                columns: ['id'],
                where: "id = ? AND status = 'OPEN'",
                whereArgs: [shiftId],
                limit: 1,
              );
        if (open.isEmpty) {
          throw Exception('Open the register before taking cash.');
        }
      }

      final repayment = CreditRepayment(
        id: id.isEmpty ? _uuid.v4() : id,
        customerId: customerId,
        cashMinorUnits: cashMinorUnits,
        bankMinorUnits: bankMinorUnits,
        note: _blankToNull(note),
        shiftId: shiftId,
        createdBy: createdBy,
        createdAt: createdAt,
      );
      await txn.insert('credit_repayments', repayment.toMap());
      await SyncOutbox.upsert(
        txn,
        entityType: SyncEntities.creditRepayment,
        entityId: repayment.id,
        payload: {'repayment': repayment.toMap()},
      );
      final customerRows = await txn.query(
        'pos_customers',
        columns: ['name'],
        where: 'id = ?',
        whereArgs: [customerId],
        limit: 1,
      );
      final customerName = customerRows.isEmpty
          ? customerId
          : (customerRows.first['name'] as String? ?? customerId);
      await txn.insert('audit_logs', {
        'id': _uuid.v4(),
        'user_id': createdBy,
        'action': 'CREDIT_REPAYMENT',
        'details':
            'Repayment from $customerName: '
            '${MoneyUtils.formatBr(amount)}.',
        'created_at': DateTime.now().toIso8601String(),
      });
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
