import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/register.dart';

import '../sync/sync_outbox.dart';
import 'sql_time.dart';
import 'sqflite_shift_repository.dart';

/// SQLite [WorkersPayRepository] (Round 4 H1).
///
/// The balance is `SUM(amount_minor_units)` over the whole ledger; the
/// [payWorkers] payout mirrors the server `pos_pay_workers` core exactly:
/// owner only, one transaction inserting the purpose-tagged WITHDRAWAL
/// cash movement and the negative PAYOUT entry, refused when the amount
/// exceeds the workers' balance or the cash in the drawer.
class SqfliteWorkersPayRepository implements WorkersPayRepository {
  final Database _db;
  final SqfliteShiftRepository _shifts;

  SqfliteWorkersPayRepository(this._db) : _shifts = SqfliteShiftRepository(_db);

  @override
  Future<int> balance() async {
    final rows = await _db.rawQuery(
      'SELECT COALESCE(SUM(amount_minor_units), 0) AS v '
      'FROM workers_pay_entries',
    );
    return (rows.first['v'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<List<WorkersPayEntry>> entries({DateTime? from, DateTime? to, bool window = false}) async {
    final raw = await _raw(from: from, to: to);
    return _rows(window ? workersPayWindow(raw, await balance()) : raw);
  }

  @override
  Future<WorkersPayPayment?> payment(String movementId) async {
    final found = workersPayPayment(await _raw(), movementId);
    if (found == null) return null;
    return (
      earned: await _rows(found.earned),
      before: found.before,
      paid: found.paid,
    );
  }

  Future<List<WorkersPayEntry>> _raw({DateTime? from, DateTime? to}) async {
    final clauses = <String>[];
    final args = <Object?>[];
    if (from != null) {
      clauses.add('${localTimeSql('e.created_at')} >= ?');
      args.add(localTimeFrom(from));
    }
    if (to != null) {
      clauses.add('${localTimeSql('e.created_at')} < ?');
      args.add(to.toLocal().toIso8601String());
    }
    final where = clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}';
    final rows = await _db.rawQuery(
      'SELECT e.*, users.username AS actor_name '
      'FROM workers_pay_entries e '
      'LEFT JOIN users ON e.created_by = users.id '
      '$where ORDER BY ${localTimeSql('e.created_at')} DESC, e.rowid DESC',
      args,
    );
    return [for (final row in rows) WorkersPayEntry.fromMap(row)];
  }

  Future<List<WorkersPayEntry>> _rows(List<WorkersPayEntry> entries) async {
    Set<String> ids(Set<String> kinds) => {
      for (final e in entries)
        if (kinds.contains(e.kind) && e.sourceId != null) e.sourceId!,
    };
    Future<List<Map<String, Object?>>> selectIds(
      String sql, Set<String> ids,
    ) async {
      final result = <Map<String, Object?>>[];
      final all = ids.toList();
      for (var i = 0; i < all.length; i += 100) {
        final group = all.skip(i).take(100).toList();
        result.addAll(await _db.rawQuery(
          '$sql (${List.filled(group.length, '?').join(',')})', group,
        ));
      }
      return result;
    }
    final revisions = await selectIds(
      'SELECT id, purchase_id FROM purchase_revisions WHERE id IN',
      ids({'PURCHASE_EDIT'}),
    );
    final lines = await selectIds(
      'SELECT id, purchase_id, product_name, unit, quantity_milliunits, '
      'workers_price_minor_units FROM direct_purchase_lines WHERE purchase_id IN',
      {...ids({'PURCHASE'}), for (final r in revisions) r['purchase_id'] as String},
    );
    final takes = await selectIds(
      'SELECT t.id, t.quantity_milliunits, l.product_name_snapshot, '
      'l.unit_label, l.workers_price_minor_units, o.order_no, '
      'o.customer_id AS buyer_id, c.name AS buyer_name FROM bulk_order_takes t '
      'JOIN bulk_order_lines l ON l.id = t.line_id '
      'JOIN bulk_orders o ON o.id = t.order_id '
      'LEFT JOIN pos_customers c ON c.id = o.customer_id WHERE t.id IN',
      ids({'BULK_LOAD', 'BULK_RETURN'}),
    );
    return workersPayRows(entries,
      purchaseLines: lines, revisions: revisions, takes: takes);
  }

  @override
  Future<String> payWorkers({
    required int amountMinor,
    required String userId,
    String? note,
  }) async {
    final reason = (note == null || note.trim().isEmpty)
        ? "Workers' pay"
        : note.trim();
    final movementId = const Uuid().v4();
    await _db.transaction((txn) async {
      // Owner only — the server core refuses anybody else (H2 keeps the
      // pill visible for register-tick users, but paying is the owner's).
      final users = await txn.query(
        'users',
        columns: ['role', 'is_active'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [userId],
        limit: 1,
      );
      if (users.isEmpty ||
          users.first['is_active'] != 1 ||
          users.first['role'] != 'OWNER') {
        throw Exception('Only the owner can pay workers.');
      }
      if (amountMinor <= 0) {
        throw Exception('Amount must be positive.');
      }
      final balanceRows = await txn.rawQuery(
        'SELECT COALESCE(SUM(amount_minor_units), 0) AS v '
        'FROM workers_pay_entries',
      );
      final ledgerBalance =
          (balanceRows.first['v'] as num?)?.toInt() ?? 0;
      if (amountMinor > ledgerBalance) {
        throw Exception('Amount is more than the workers have earned.');
      }

      // The caller's open shift, ensured like the server's pos_ensure_shift:
      // a perpetual shift with opening cash 0 when none is open.
      final openShifts = await txn.query(
        'shifts',
        where: "status = 'OPEN'",
        limit: 1,
      );
      String shiftId;
      if (openShifts.isNotEmpty) {
        shiftId = openShifts.first['id'] as String;
      } else {
        final shift = Shift(
          id: const Uuid().v4(),
          cashierId: userId,
          openingCashMinorUnits: 0,
          status: 'OPEN',
          openedAt: DateTime.now(),
        );
        await txn.insert('shifts', shift.toMap());
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.shift,
          entityId: shift.id,
          payload: {'shift': shift.toMap()},
        );
        shiftId = shift.id;
      }

      // The drawer must hold the cash: every withdrawal (including this
      // one) leaves it. Read INSIDE the transaction for a consistent view.
      // Local time, matching how the register stores created_at.
      final drawer =
          await _shifts.drawerBalanceAt(DateTime.now(), shiftId, txn);
      if (amountMinor > drawer) {
        throw Exception('Not enough cash in the drawer.');
      }

      final nowIso = DateTime.now().toIso8601String();
      await txn.insert('cash_movements', {
        'id': movementId,
        'shift_id': shiftId,
        'user_id': userId,
        'type': 'WITHDRAWAL',
        'amount_minor_units': amountMinor,
        'reason': reason,
        'purpose': 'WORKERS_PAY',
        'created_at': nowIso,
      });

      final payEntry = {
        'id': 'wp:pay:$movementId',
        'kind': 'PAYOUT',
        'source_id': movementId,
        'amount_minor_units': -amountMinor,
        'note': reason,
        'created_by': userId,
        'created_at': nowIso,
      };
      await txn.insert('workers_pay_entries', payEntry);
      await SyncOutbox.upsert(
        txn,
        entityType: SyncEntities.workersPayEntry,
        entityId: payEntry['id'] as String,
        payload: {'workers_pay_entry': payEntry},
      );
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'WORKERS_PAID',
        'details': 'Paid workers ${MoneyUtils.formatBr(amountMinor)}.',
        'created_at': nowIso,
      });

      // Outbox: the cash movement (with its photo slot, always empty here)
      // and the ledger entry travel together.
      final movement = await txn.query(
        'cash_movements',
        where: 'id = ?',
        whereArgs: [movementId],
        limit: 1,
      );
      if (movement.isNotEmpty) {
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.cashMovement,
          entityId: movementId,
          payload: {'cash_movement': movement.first},
        );
      }
    });
    return movementId;
  }
}
