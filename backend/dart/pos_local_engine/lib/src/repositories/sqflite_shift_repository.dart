import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/register.dart';

class SqfliteShiftRepository implements ShiftRepository {
  final Database _db;

  SqfliteShiftRepository(this._db);

  /// True when [start] is today's local midnight or later.
  static bool _startsToday(DateTime start) {
    final now = DateTime.now();
    return !start.isBefore(DateTime(now.year, now.month, now.day));
  }

  /// Owner always passes; staff must hold [feature] (or one of [aliases]).
  static Future<void> _requireFeature(
    DatabaseExecutor executor,
    String? userId, {
    required String feature,
    List<String> aliases = const [],
  }) async {
    // No user identified (e.g. tests that predate this gate): skip the check.
    if (userId == null || userId.isEmpty) return;
    final rows = await executor.query(
      'users',
      columns: ['role', 'permissions'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw Exception('User not found.');
    }
    if (rows.first['role'] == 'OWNER') return;
    final held = User.decodePermissions(rows.first['permissions']);
    final allowed = <String>{...held, ...aliases};
    if (!allowed.contains(feature)) {
      throw Exception('This account does not have access to $feature.');
    }
  }

  @override
  Future<Shift?> getActiveShift({String? userId}) async {
    await _requireFeature(_db, userId, feature: 'register');
    final maps = await _db.query(
      'shifts',
      where: 'status = ?',
      whereArgs: ['OPEN'],
      limit: 1,
    );
    if (maps.isEmpty) return null;
    return Shift.fromMap(maps.first);
  }

  @override
  Future<Shift> ensureActiveShift(String cashierId, {String? userId}) async {
    await _requireFeature(_db, userId, feature: 'register');
    final existing = await getActiveShift(userId: userId);
    if (existing != null) return existing;
    final shift = Shift(
      id: const Uuid().v4(),
      cashierId: cashierId,
      openingCashMinorUnits: 0,
      status: 'OPEN',
      openedAt: DateTime.now(),
    );
    await _db.transaction((txn) async {
      // Re-check inside the transaction so a concurrent opener wins exactly
      // once and the one-open-shift trigger is never tripped.
      final active = await txn.query(
        'shifts',
        where: "status = 'OPEN'",
        limit: 1,
      );
      if (active.isNotEmpty) return;
      await txn.insert('shifts', shift.toMap());
      await _enqueueShift(txn, shift.id);
    });
    final after = await getActiveShift();
    return after ?? shift;
  }

  /// Past and present register sessions, newest first, each carrying the
  /// cashier username for display. Filter by the day the shift was *opened*
  /// ([period], a half-open local range) and/or [status] (`OPEN`/`CLOSED`).
  /// Closed shifts keep their stored expected/counted figures even if sales are
  /// later voided, so the historical reconciliation is never rewritten.
  @override
  Future<List<Shift>> getShiftHistory({
    String? userId,
    DateRange? period,
    String? status,
  }) async {
    await _requireFeature(_db, userId, feature: 'register_history');
    // A training account's register sessions are not the shop's history, and its
    // money never entered the drawer, so it is left out of the balance sums
    // below too: a till that trained all day still closes on real cash.
    final clauses = <String>[notDemoOperator('shifts.cashier_id')];
    final args = <Object?>[];
    if (period != null) {
      clauses.add('shifts.opened_at >= ? AND shifts.opened_at < ?');
      args
        ..add(period.start.toIso8601String())
        ..add(period.end.toIso8601String());
    }
    if (status != null) {
      clauses.add('shifts.status = ?');
      args.add(status);
    }
    final where = clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}';
    final maps = await _db.rawQuery('''
      SELECT shifts.*, users.username AS cashier_name
      FROM shifts
      LEFT JOIN users ON shifts.cashier_id = users.id
      $where
      ORDER BY shifts.opened_at DESC
    ''', args);
    return maps.map(Shift.fromMap).toList();
  }

  @override
  Future<void> openShift(String cashierId, int openingCash) async {
    if (openingCash < 0) throw Exception('Opening cash cannot be negative.');
    final shift = Shift(
      id: const Uuid().v4(),
      cashierId: cashierId,
      openingCashMinorUnits: openingCash,
      status: 'OPEN',
      openedAt: DateTime.now(),
    );
    await _db.transaction((txn) async {
      final active = await txn.query(
        'shifts',
        where: "status = 'OPEN'",
        limit: 1,
      );
      if (active.isNotEmpty) throw Exception('A shift is already open');
      await txn.insert('shifts', shift.toMap());
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': cashierId,
        'action': 'SHIFT_OPENED',
        'details': 'Shift $shift.id opened with cash $openingCash minor units.',
        'created_at': DateTime.now().toIso8601String(),
      });
      await _enqueueShift(txn, shift.id);
    });
  }

  @override
  Future<void> addCashMovement(
    String shiftId,
    String type,
    int amount,
    String reason, {
    required String userId,
    String? photo,
  }) async {
    if (amount <= 0) throw Exception('Movement amount must be positive.');
    if (!{'WITHDRAWAL', 'DEPOSIT', 'EXPENSE'}.contains(type)) {
      throw Exception('Invalid cash movement type.');
    }
    if (reason.trim().isEmpty) throw Exception('A reason is required.');
    // Cap proof photo base64 size (~150 KB JPEG after decode).
    if (photo != null && photo.length > 200 * 1024) {
      throw Exception('Proof photo is too large (limit ~150 KB).');
    }
    await _db.transaction((txn) async {
      final shifts = await txn.query(
        'shifts',
        where: "id = ? AND status = 'OPEN'",
        whereArgs: [shiftId],
        limit: 1,
      );
      if (shifts.isEmpty) {
        throw Exception('Cash movement requires an open shift.');
      }
      final users = await txn.query(
        'users',
        columns: ['is_active'],
        where: 'id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (users.isEmpty || users.first['is_active'] != 1) {
        throw Exception('An active user is required.');
      }
      final movementId = const Uuid().v4();
      final createdAt = DateTime.now().toIso8601String();
      await txn.insert('cash_movements', {
        'id': movementId,
        'shift_id': shiftId,
        'user_id': userId,
        'type': type,
        'amount_minor_units': amount,
        'reason': reason.trim(),
        'created_at': createdAt,
        // The legacy TEXT column stays empty (schema 16): the JPEG lives as a
        // BLOB in cash_movement_photos so ledger reads and backups stop
        // carrying a base64 copy of every proof.
      });
      if (photo != null && photo.isNotEmpty) {
        await txn.insert('cash_movement_photos', {
          'movement_id': movementId,
          'jpeg_bytes': base64Decode(photo),
          'created_at': createdAt,
        });
      }
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'CASH_MOVEMENT_ADDED',
        'details': '$type $amount for shift $shiftId: ${reason.trim()}',
        'created_at': DateTime.now().toIso8601String(),
      });
      await _enqueueCashMovement(txn, movementId);
    });
  }

  @override
  Future<List<CashMovement>> getCashMovements({
    String? userId,
    String? shiftId,
    DateRange? period,
  }) async {
    // R3: the Register tab lists TODAY's credits/debits, so 'register' is
    // enough for a period that starts today; older days need history.
    await _requireFeature(
      _db,
      userId,
      feature: 'register_history',
      aliases: period != null && _startsToday(period.start)
          ? const ['register']
          : const [],
    );
    final clauses = <String>[notDemoOperator('cm.user_id')];
    final args = <Object?>[];
    if (shiftId != null) {
      clauses.add('cm.shift_id = ?');
      args.add(shiftId);
    }
    if (period != null) {
      clauses.add('cm.created_at >= ? AND cm.created_at < ?');
      args.addAll([
        period.start.toIso8601String(),
        period.end.toIso8601String(),
      ]);
    }
    final where = clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}';
    final maps = await _db.rawQuery('''
      SELECT cm.*, users.username AS user_name, cmp.jpeg_bytes AS photo_bytes
      FROM cash_movements cm
      LEFT JOIN users ON cm.user_id = users.id
      LEFT JOIN cash_movement_photos cmp ON cmp.movement_id = cm.id
      $where
      ORDER BY cm.created_at DESC
    ''', args);
    return maps.map((row) {
      final map = Map<String, dynamic>.from(row);
      final bytes = map.remove('photo_bytes');
      if (bytes is List<int> && bytes.isNotEmpty) {
        // Re-encoded at the boundary so CashMovement keeps its transport shape
        // (a base64 string the ledger view decodes for MemoryImage). A row that
        // an older backup restored into the legacy TEXT column still reads.
        map['photo'] = base64Encode(bytes);
      }
      return CashMovement.fromMap(map);
    }).toList();
  }

  Future<void> _requireOwner(DatabaseExecutor executor, String? userId) async {
    if (userId == null || userId.isEmpty) return;
    final rows = await executor.query(
      'users',
      columns: ['role'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [userId],
      limit: 1,
    );
    if (rows.isEmpty || rows.first['role'] != 'OWNER') {
      throw Exception('Only the owner can do this.');
    }
  }

  Future<Map<String, Object?>> _movementRow(
    DatabaseExecutor executor,
    String movementId,
  ) async {
    final rows = await executor.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: [movementId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('That cash movement could not be found.');
    return rows.first;
  }

  @override
  Future<void> requestCashMovementVoid(
    String movementId,
    String reason, {
    required String userId,
  }) async {
    if (reason.trim().isEmpty) throw Exception('A reason is required.');
    await _requireFeature(_db, userId, feature: 'register');
    final ownerRows = await _db.query(
      'users',
      columns: ['role'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [userId],
      limit: 1,
    );
    final isOwner = ownerRows.isNotEmpty && ownerRows.first['role'] == 'OWNER';
    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      await _movementRow(txn, movementId);
      await txn.update(
        'cash_movements',
        {
          'void_status': isOwner ? 'APPROVED' : 'PENDING',
          'void_reason': reason.trim(),
          'void_requested_by': userId,
          'void_requested_at': now,
          if (isOwner) 'voided_by': userId,
          if (isOwner) 'voided_at': now,
        },
        where: 'id = ?',
        whereArgs: [movementId],
      );
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'VOID_CASH_REQUEST',
        'details': 'Cash movement $movementId: ${reason.trim()}',
        'created_at': now,
      });
      if (isOwner) {
        await txn.insert('audit_logs', {
          'id': const Uuid().v4(),
          'user_id': userId,
          'action': 'VOID_CASH_APPROVED',
          'details': 'Approved cash movement void $movementId.',
          'created_at': now,
        });
        // H1: an owner's request voids at once — apply the payout-void
        // bookkeeping in the same transaction, like approveCashMovementVoid.
        await _applyPayoutVoid(txn, movementId, userId, now);
      }
      await _enqueueCashMovement(txn, movementId);
    });
  }

  @override
  Future<void> approveCashMovementVoid(
    String movementId, {
    required String userId,
  }) async {
    await _requireOwner(_db, userId);
    final row = await _movementRow(_db, movementId);
    if (row['void_status'] != 'PENDING') {
      throw Exception('This void request is no longer pending.');
    }
    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      await txn.update(
        'cash_movements',
        {'void_status': 'APPROVED', 'voided_by': userId, 'voided_at': now},
        where: 'id = ?',
        whereArgs: [movementId],
      );
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'VOID_CASH_APPROVED',
        'details': 'Approved cash movement void $movementId.',
        'created_at': now,
      });

      // H1: voiding a workers' pay payout gives the money back to the
      // ledger (PAYOUT_VOID, positive) and writes the WORKERS_PAY_VOIDED
      // audit row, in the same transaction — mirroring the server core.
      await _applyPayoutVoid(txn, movementId, userId, now);

      await _enqueueCashMovement(txn, movementId);
    });
  }

  /// H1: when an APPROVED void lands on a workers'-pay payout, insert the
  /// positive PAYOUT_VOID ledger entry (deterministic
  /// 'wp:payvoid:<movementId>'), enqueue it and write the audit row.
  Future<void> _applyPayoutVoid(
    DatabaseExecutor txn,
    String movementId,
    String userId,
    String now,
  ) async {
    final payout = await _movementRow(txn, movementId);
    if (payout['purpose'] == 'WORKERS_PAY' &&
        payout['type'] == 'WITHDRAWAL') {
      final amount = (payout['amount_minor_units'] as num).toInt();
      final payEntry = {
        'id': 'wp:payvoid:$movementId',
        'kind': 'PAYOUT_VOID',
        'source_id': movementId,
        'amount_minor_units': amount,
        'note': payout['reason'] as String?,
        'created_by': userId,
        'created_at': now,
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
        'action': 'WORKERS_PAY_VOIDED',
        'details':
            "Workers' pay payout voided ${MoneyUtils.formatBr(amount)}.",
        'created_at': now,
      });
    }
  }

  @override
  Future<void> rejectCashMovementVoid(
    String movementId, {
    required String userId,
  }) async {
    await _requireOwner(_db, userId);
    final row = await _movementRow(_db, movementId);
    if (row['void_status'] != 'PENDING') {
      throw Exception('This void request is no longer pending.');
    }
    final now = DateTime.now().toIso8601String();
    await _db.transaction((txn) async {
      await txn.update(
        'cash_movements',
        {'void_status': 'REJECTED', 'voided_by': userId, 'voided_at': now},
        where: 'id = ?',
        whereArgs: [movementId],
      );
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId,
        'action': 'VOID_CASH_REJECTED',
        'details': 'Rejected cash movement void $movementId.',
        'created_at': now,
      });
      await _enqueueCashMovement(txn, movementId);
    });
  }

  @override
  Future<List<CashMovement>> getPendingCashMovementVoids({
    String? userId,
  }) async {
    final all = await getCashMovements(userId: userId);
    return [
      for (final movement in all)
        if (movement.isVoidPending) movement,
    ];
  }

  String _tenderSql(String method) =>
      'COALESCE((SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
      'WHERE sp.sale_id = sales.id AND sp.method = \'$method\'), '
      'CASE WHEN sales.payment_method = \'$method\' '
      'THEN sales.total_minor_units ELSE 0 END)';

  /// Local rows store created_at without a zone; cloud-pulled rows may carry
  /// a UTC suffix. Add the Addis offset only when the value is UTC.
  static String _dayExpr(String col) =>
      "CASE WHEN $col LIKE '%Z' OR $col LIKE '%+00:00' "
      "THEN date(datetime($col, '+3 hours')) ELSE substr($col, 1, 10) END";

  /// Round 4 H1: public so the workers' pay payout can check the drawer
  /// inside its own transaction; [executor] defaults to the repository
  /// database.
  Future<int> drawerBalanceAt(
    DateTime at,
    String shiftId, [
    DatabaseExecutor? executor,
  ]) async {
    final db = executor ?? _db;
    final atIso = at.toIso8601String();
    final shiftRows = await db.query(
      'shifts',
      columns: ['opening_cash_minor_units'],
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    if (shiftRows.isEmpty) return 0;
    final opening =
        (shiftRows.first['opening_cash_minor_units'] as num?)?.toInt() ?? 0;
    Future<int> scalar(String sql, List<Object?> args) async {
      final rows = await db.rawQuery(sql, args);
      return (rows.firstOrNull?['v'] as num?)?.toInt() ?? 0;
    }

    final cashSales = await scalar(
      'SELECT COALESCE(SUM(${_tenderSql('CASH')}), 0) AS v FROM sales '
      "WHERE status = 'COMPLETED' AND payment_method <> 'LOAN' "
      'AND ${notDemoOperator('cashier_id')} AND shift_id = ? AND created_at < ?',
      [shiftId, atIso],
    );
    final creditCash = await scalar(
      'SELECT COALESCE(SUM(cash_minor_units), 0) AS v FROM credit_repayments '
      'WHERE shift_id = ? AND created_at < ? AND ${notDemoOperator('created_by')}',
      [shiftId, atIso],
    );
    final bulkCash = await scalar(
      "SELECT COALESCE(SUM(CASE WHEN method = 'CASH' AND kind = 'PAYMENT' "
      "THEN amount_minor_units WHEN method = 'CASH' "
      'THEN -amount_minor_units ELSE 0 END), 0) AS v '
      'FROM bulk_order_payments WHERE shift_id = ? AND created_at < ?',
      [shiftId, atIso],
    );
    final paymentChanges = await scalar(
      "SELECT COALESCE(SUM(delta_minor_units), 0) AS v FROM sale_payment_changes "
      "WHERE method = 'CASH' AND created_at < ?",
      [atIso],
    );
    final pickupRefunds = await scalar(
      "SELECT COALESCE(SUM(pk.refund_minor_units), 0) AS v FROM sale_pickups pk "
      "JOIN sales cs ON cs.id = pk.sale_id WHERE pk.kind = 'CANCEL' "
      "AND pk.refund_method = 'CASH' AND pk.shift_id = ? AND pk.created_at < ? "
      "AND cs.status = 'COMPLETED'",
      [shiftId, atIso],
    );
    final voidRefunds = await _cashRefundsForShift(
      shiftId,
      until: atIso,
      executor: db,
    );
    final movements = await db.rawQuery(
      'SELECT COALESCE(SUM(CASE WHEN type = \'DEPOSIT\' THEN amount_minor_units '
      'ELSE 0 END), 0) AS deposits, COALESCE(SUM(CASE WHEN type IN '
      '(\'WITHDRAWAL\', \'EXPENSE\') THEN amount_minor_units ELSE 0 END), 0) '
      'AS withdrawals FROM cash_movements WHERE shift_id = ? AND created_at < ? '
      "AND (void_status IS NULL OR void_status <> 'APPROVED')",
      [shiftId, atIso],
    );
    final deposits = (movements.first['deposits'] as num?)?.toInt() ?? 0;
    final withdrawals = (movements.first['withdrawals'] as num?)?.toInt() ?? 0;
    return opening +
        cashSales +
        creditCash +
        bulkCash +
        paymentChanges -
        pickupRefunds -
        voidRefunds +
        deposits -
        withdrawals;
  }

  @override
  Future<RegisterDay> getRegisterDay(
    DateTime addisDay, {
    String? userId,
  }) async {
    final day = DateTime(addisDay.year, addisDay.month, addisDay.day);
    final days = await listRegisterDays(
      DateRange(start: day, end: day.add(const Duration(days: 1))),
      userId: userId,
    );
    return days.firstWhere(
      (d) => d.day == day,
      orElse: () => RegisterDay(
        day: day,
        drawerStart: 0,
        cashSales: 0,
        bankSales: 0,
        creditRepaymentsCash: 0,
        creditsIn: 0,
        debitsOut: 0,
        cashRefunds: 0,
        cashPaymentChanges: 0,
        drawerEnd: 0,
        salesCount: 0,
        creditsCount: 0,
        debitsCount: 0,
        voidedCount: 0,
      ),
    );
  }

  @override
  Future<List<RegisterDay>> listRegisterDays(
    DateRange range, {
    String? userId,
  }) async {
    // R3: today's drawer (Register tab) needs 'register'; older days need
    // 'register_history'.
    await _requireFeature(
      _db,
      userId,
      feature: 'register_history',
      aliases: _startsToday(range.start) ? const ['register'] : const [],
    );
    final shift = await getActiveShift(userId: userId);
    if (shift == null) return const [];
    final start = range.start.toIso8601String();
    final end = range.end.toIso8601String();

    Future<Map<String, Map<String, int>>> grouped(
      String sql,
      List<Object?> args,
    ) async {
      final rows = await _db.rawQuery(sql, args);
      return {
        for (final row in rows)
          row['day'] as String: {
            for (final entry in row.entries)
              if (entry.key != 'day')
                entry.key: (entry.value as num?)?.toInt() ?? 0,
          },
      };
    }

    final sales = await grouped(
      'SELECT ${_dayExpr('created_at')} AS day, '
      'COALESCE(SUM(${_tenderSql('CASH')}), 0) AS cash_sales, '
      'COALESCE(SUM(${_tenderSql('BANK')}), 0) AS bank_sales, '
      'COUNT(*) AS sales_count FROM sales '
      "WHERE status = 'COMPLETED' AND payment_method <> 'LOAN' "
      'AND ${notDemoOperator('cashier_id')} AND shift_id = ? '
      'AND created_at >= ? AND created_at < ? GROUP BY day',
      [shift.id, start, end],
    );
    final credits = await grouped(
      'SELECT ${_dayExpr('created_at')} AS day, '
      "COALESCE(SUM(CASE WHEN id NOT LIKE 'refund:%' THEN cash_minor_units ELSE 0 END), 0) AS credit_cash, "
      "COALESCE(SUM(CASE WHEN id LIKE 'refund:%' THEN -cash_minor_units ELSE 0 END), 0) AS void_refunds_cash, "
      'COUNT(*) AS credit_count '
      'FROM credit_repayments WHERE shift_id = ? AND created_at >= ? '
      'AND created_at < ? AND ${notDemoOperator('created_by')} GROUP BY day',
      [shift.id, start, end],
    );
    final bulkPayments = await grouped(
      'SELECT ${_dayExpr('created_at')} AS day, '
      "COALESCE(SUM(CASE WHEN method = 'CASH' AND kind = 'PAYMENT' "
      "THEN amount_minor_units WHEN method = 'CASH' "
      'THEN -amount_minor_units ELSE 0 END), 0) AS bulk_order_cash '
      'FROM bulk_order_payments WHERE shift_id = ? '
      'AND created_at >= ? AND created_at < ? GROUP BY day',
      [shift.id, start, end],
    );
    final movements = await grouped(
      'SELECT ${_dayExpr('created_at')} AS day, '
      "COALESCE(SUM(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END), 0) AS credits_in, "
      // H2: the register-day debits figures EXCLUDE workers'-pay payouts
      // (they are not an expense; the drawer total still subtracts every
      // withdrawal) and surface them separately as workers_paid.
      "COALESCE(SUM(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') AND "
      "(purpose IS NULL OR purpose <> 'WORKERS_PAY') THEN amount_minor_units "
      'ELSE 0 END), 0) AS debits_out, '
      "COALESCE(SUM(CASE WHEN type = 'WITHDRAWAL' AND purpose = 'WORKERS_PAY' "
      'THEN amount_minor_units ELSE 0 END), 0) AS workers_paid, '
      "SUM(CASE WHEN type = 'DEPOSIT' THEN 1 ELSE 0 END) AS credits_count, "
      "SUM(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') AND "
      "(purpose IS NULL OR purpose <> 'WORKERS_PAY') THEN 1 ELSE 0 END) "
      'AS debits_count '
      'FROM cash_movements WHERE shift_id = ? AND created_at >= ? AND created_at < ? '
      "AND ${notDemoOperator('user_id')} AND (void_status IS NULL OR void_status <> 'APPROVED') "
      'GROUP BY day',
      [shift.id, start, end],
    );
    final paymentChanges = await grouped(
      'SELECT ${_dayExpr('created_at')} AS day, '
      "COALESCE(SUM(delta_minor_units), 0) AS payment_changes "
      "FROM sale_payment_changes WHERE method = 'CASH' "
      'AND created_at >= ? AND created_at < ? GROUP BY day',
      [start, end],
    );
    final refunds = await grouped(
      'SELECT ${_dayExpr('pk.created_at')} AS day, '
      "COALESCE(SUM(pk.refund_minor_units), 0) AS cash_refunds "
      "FROM sale_pickups pk JOIN sales cs ON cs.id = pk.sale_id "
      "WHERE pk.kind = 'CANCEL' AND pk.refund_method = 'CASH' AND pk.shift_id = ? "
      "AND pk.created_at >= ? AND pk.created_at < ? AND cs.status = 'COMPLETED' "
      'GROUP BY day',
      [shift.id, start, end],
    );
    final voids = await grouped(
      'SELECT ${_dayExpr('voided_at')} AS day, COUNT(*) AS voided_count '
      "FROM sales WHERE status = 'VOIDED' AND voided_shift_id = ? "
      'AND voided_at >= ? AND voided_at < ? GROUP BY day',
      [shift.id, start, end],
    );

    final keySet = <String>{
      ...sales.keys,
      ...credits.keys,
      ...bulkPayments.keys,
      ...movements.keys,
      ...paymentChanges.keys,
      ...refunds.keys,
      ...voids.keys,
    };
    final keys = keySet.toList()..sort();
    final out = <RegisterDay>[];
    for (final key in keys) {
      final parts = key.split('-');
      final day = DateTime(
        int.parse(parts[0]),
        int.parse(parts[1]),
        int.parse(parts[2]),
      );
      int pick(Map<String, Map<String, int>> source, String field) =>
          source[key]?[field] ?? 0;
      out.add(
        RegisterDay(
          day: day,
          drawerStart: await drawerBalanceAt(day, shift.id),
          cashSales: pick(sales, 'cash_sales'),
          bankSales: pick(sales, 'bank_sales'),
          creditRepaymentsCash: pick(credits, 'credit_cash'),
          creditsIn: pick(movements, 'credits_in'),
          debitsOut: pick(movements, 'debits_out'),
          cashRefunds: pick(refunds, 'cash_refunds'),
          cashPaymentChanges: pick(paymentChanges, 'payment_changes'),
          drawerEnd: await drawerBalanceAt(
            day.add(const Duration(days: 1)),
            shift.id,
          ),
          salesCount: pick(sales, 'sales_count'),
          creditsCount: pick(movements, 'credits_count'),
          debitsCount: pick(movements, 'debits_count'),
          voidedCount: pick(voids, 'voided_count'),
          voidRefundsCash: pick(credits, 'void_refunds_cash'),
          bulkOrderCash: pick(bulkPayments, 'bulk_order_cash'),
          workersPaid: pick(movements, 'workers_paid'),
        ),
      );
    }
    return out;
  }

  @override
  Future<Map<String, int>> getShiftSummary(
    Shift shift, {
    String? userId,
  }) async {
    await _requireFeature(_db, userId, feature: 'register');
    // One OPEN shift is shared by every login on the device, so the practice
    // money a demo cashier rang up would otherwise sit in the real drawer's
    // expected cash. Excluded here and in every sum below, so the balance the
    // cashier counts against holds only money the shop actually took.
    final notDemoSale = notDemoOperator('cashier_id');
    final notDemoMovement = notDemoOperator('user_id');
    // Drawer takings are the tenders actually collected: a mixed sale adds
    // only its cash portion to the drawer and its bank portion to bank
    // takings; the loan portion is credit, never money received. Sales
    // without sale_payments rows (pre-v35) fall back to the header, where
    // CASH/BANK collected the full total.
    String tender(String method) =>
        'COALESCE('
        '(SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
        'WHERE sp.sale_id = sales.id AND sp.method = \'$method\'), '
        'CASE WHEN sales.payment_method = \'$method\' '
        'THEN sales.total_minor_units ELSE 0 END)';
    final cashSales = await _db.rawQuery(
      '''
      SELECT SUM(${tender('CASH')}) as total
      FROM sales
      WHERE status = 'COMPLETED' AND payment_method <> 'LOAN'
        AND $notDemoSale AND shift_id = ?
    ''',
      [shift.id],
    );

    final bankSales = await _db.rawQuery(
      '''
      SELECT SUM(${tender('BANK')}) as total
      FROM sales
      WHERE status = 'COMPLETED' AND payment_method <> 'LOAN'
        AND $notDemoSale AND shift_id = ?
    ''',
      [shift.id],
    );

    final voids = await _db.rawQuery(
      '''
      SELECT SUM(total_minor_units) as total
      FROM sales
      WHERE status = 'VOIDED' AND $notDemoSale
        AND (voided_shift_id = ? OR (voided_shift_id IS NULL AND shift_id = ?))
    ''',
      [shift.id, shift.id],
    );

    final cashMovements = await _db.rawQuery(
      '''
      SELECT
        SUM(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END) as deposits,
        SUM(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') THEN amount_minor_units ELSE 0 END) as withdrawals
      FROM cash_movements
      WHERE $notDemoMovement AND shift_id = ?
        AND (void_status IS NULL OR void_status <> 'APPROVED')
    ''',
      [shift.id],
    );

    // Debt collections taken at this till: the cash portion lands in the
    // drawer and the bank portion in bank takings, exactly like a tender. A
    // collection taken by the training account is practice money and stays
    // out, for the same reason a demo sale does.
    final creditCollections = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(cash_minor_units), 0) AS cash_total,
             COALESCE(SUM(bank_minor_units), 0) AS bank_total
      FROM credit_repayments WHERE shift_id = ?
        AND ${notDemoOperator('created_by')}
    ''',
      [shift.id],
    );

    // F1 collect-later cancellations: the CANCEL row's refund_minor_units is
    // the money that actually left (CASH out of this drawer, BANK out of the
    // account). Rows of a since-voided sale no longer subtract — the void
    // already took the whole tender back out (D-VOID).
    final pickupRefunds = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(CASE WHEN pk.refund_method = 'CASH'
                        THEN pk.refund_minor_units ELSE 0 END), 0) AS cash_total,
             COALESCE(SUM(CASE WHEN pk.refund_method = 'BANK'
                        THEN pk.refund_minor_units ELSE 0 END), 0) AS bank_total
      FROM sale_pickups pk
      JOIN sales cs ON cs.id = pk.sale_id
      WHERE pk.kind = 'CANCEL' AND pk.shift_id = ?
        AND cs.status = 'COMPLETED'
        AND ${notDemoOperator('pk.created_by')}
    ''',
      [shift.id],
    );

    // Round 4: H2 bulk-order CASH and BANK payments count IN FULL (items
    // part + workers part) in the takings and the drawer — the round-2
    // rule "the workers' price never touches expected cash" is gone.
    final bulkPayments = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(CASE
               WHEN method = 'CASH' AND kind = 'PAYMENT'
                 THEN amount_minor_units
               WHEN method = 'CASH' THEN -amount_minor_units
               ELSE 0 END), 0) AS cash_total,
             COALESCE(SUM(CASE
               WHEN method = 'BANK' AND kind = 'PAYMENT'
                 THEN amount_minor_units
               WHEN method = 'BANK' THEN -amount_minor_units
               ELSE 0 END), 0) AS bank_total
      FROM bulk_order_payments
      WHERE shift_id = ?
    ''',
      [shift.id],
    );

    final cashPaymentChanges = await _db.rawQuery(
      "SELECT COALESCE(SUM(delta_minor_units), 0) AS total "
      "FROM sale_payment_changes WHERE method = 'CASH'",
    );

    final cashTotal =
        ((cashSales.first['total'] as int?) ?? 0) +
        ((creditCollections.first['cash_total'] as num?)?.toInt() ?? 0) -
        ((pickupRefunds.first['cash_total'] as num?)?.toInt() ?? 0) +
        ((bulkPayments.first['cash_total'] as num?)?.toInt() ?? 0) +
        ((cashPaymentChanges.first['total'] as num?)?.toInt() ?? 0);
    final bankTotal =
        ((bankSales.first['total'] as int?) ?? 0) +
        ((creditCollections.first['bank_total'] as num?)?.toInt() ?? 0) -
        ((pickupRefunds.first['bank_total'] as num?)?.toInt() ?? 0) +
        ((bulkPayments.first['bank_total'] as num?)?.toInt() ?? 0);
    final voidTotal = (voids.first['total'] as int?) ?? 0;

    final deposits = (cashMovements.first['deposits'] as int?) ?? 0;
    final withdrawals = (cashMovements.first['withdrawals'] as int?) ?? 0;

    final cashRefunds = await _cashRefundsForShift(shift.id);
    final expectedCash =
        shift.openingCashMinorUnits +
        cashTotal +
        deposits -
        withdrawals -
        cashRefunds;

    return {
      'cash_sales': cashTotal,
      'bank_sales': bankTotal,
      'voids': voidTotal,
      'deposits': deposits,
      'withdrawals': withdrawals,
      'cash_refunds': cashRefunds,
      'expected_cash': expectedCash,
    };
  }

  @override
  Future<Map<String, int>> getRegisterSnapshot(
    DateRange day, {
    String? userId,
  }) async {
    await _requireFeature(_db, userId, feature: 'register');
    final shift = await getActiveShift(userId: userId);
    if (shift == null) {
      return {
        'balance': 0,
        'today_cash_sales': 0,
        'today_bank_sales': 0,
        'today_deposits': 0,
        'today_withdrawals': 0,
      };
    }
    // All-time drawer balance reuses the shift summary so the two agree.
    final summary = await getShiftSummary(shift);
    final start = day.start.toIso8601String();
    final end = day.end.toIso8601String();

    String tender(String method) =>
        'COALESCE('
        '(SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
        'WHERE sp.sale_id = sales.id AND sp.method = \'$method\'), '
        'CASE WHEN sales.payment_method = \'$method\' '
        'THEN sales.total_minor_units ELSE 0 END)';
    final sales = await _db.rawQuery(
      '''
      SELECT
        COALESCE(SUM(${tender('CASH')}), 0) AS cash_sales,
        COALESCE(SUM(${tender('BANK')}), 0) AS bank_sales
      FROM sales
      WHERE status = 'COMPLETED' AND ${notDemoOperator('cashier_id')}
        AND shift_id = ?
        AND created_at >= ? AND created_at < ?
    ''',
      [shift.id, start, end],
    );
    final credit = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(cash_minor_units), 0) AS cash_total,
             COALESCE(SUM(bank_minor_units), 0) AS bank_total
      FROM credit_repayments
      WHERE shift_id = ? AND created_at >= ? AND created_at < ?
        AND ${notDemoOperator('created_by')}
    ''',
      [shift.id, start, end],
    );
    final movements = await _db.rawQuery(
      '''
      SELECT
        COALESCE(SUM(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE 0 END), 0) AS deposits,
        COALESCE(SUM(CASE WHEN type IN ('WITHDRAWAL', 'EXPENSE') THEN amount_minor_units ELSE 0 END), 0) AS withdrawals
      FROM cash_movements
      WHERE ${notDemoOperator('user_id')} AND shift_id = ?
        AND created_at >= ? AND created_at < ?
        AND (void_status IS NULL OR void_status <> 'APPROVED')
    ''',
      [shift.id, start, end],
    );
    // F1: collect-later cancel refunds taken today come out of the same
    // takings the tenders went into (see getShiftSummary).
    final pickupRefunds = await _db.rawQuery(
      '''
      SELECT COALESCE(SUM(CASE WHEN pk.refund_method = 'CASH'
                        THEN pk.refund_minor_units ELSE 0 END), 0) AS cash_total,
             COALESCE(SUM(CASE WHEN pk.refund_method = 'BANK'
                        THEN pk.refund_minor_units ELSE 0 END), 0) AS bank_total
      FROM sale_pickups pk
      JOIN sales cs ON cs.id = pk.sale_id
      WHERE pk.kind = 'CANCEL' AND pk.shift_id = ?
        AND cs.status = 'COMPLETED'
        AND pk.created_at >= ? AND pk.created_at < ?
        AND ${notDemoOperator('pk.created_by')}
    ''',
      [shift.id, start, end],
    );

    final cashChanges = await _db.rawQuery(
      "SELECT COALESCE(SUM(delta_minor_units), 0) AS total "
      "FROM sale_payment_changes WHERE method = 'CASH' "
      'AND created_at >= ? AND created_at < ?',
      [start, end],
    );

    int asInt(Object? v) => (v as num?)?.toInt() ?? 0;
    return {
      'balance': summary['expected_cash'] ?? 0,
      'today_cash_sales':
          asInt(sales.first['cash_sales']) +
          asInt(credit.first['cash_total']) +
          asInt(cashChanges.first['total']) -
          asInt(pickupRefunds.first['cash_total']),
      'today_bank_sales':
          asInt(sales.first['bank_sales']) +
          asInt(credit.first['bank_total']) -
          asInt(pickupRefunds.first['bank_total']),
      'today_deposits': asInt(movements.first['deposits']),
      'today_withdrawals': asInt(movements.first['withdrawals']),
    };
  }

  /// Cash that genuinely leaves *this* drawer because of a void: a sale that
  /// was rung up in a different shift but refunded while this one was open.
  /// A sale rung up and voided in the same shift nets to zero (its incoming
  /// cash was never counted in `cash_sales`, so it must not be subtracted
  /// again), which is why `shift_id <> voided_shift_id` is required here.
  Future<int> _cashRefundsForShift(
    String shiftId, {
    String? until,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? _db;
    // Only the cash tender leaves the drawer; a voided mixed sale refunds
    // its cash portion here while the bank/loan portions were never cash.
    // F1 (D-VOID): a collect-later sale already refunded part of that cash
    // through its CANCEL rows, so the voiding shift only pays what is left —
    // the cash tender minus the CASH cancel credits, never below zero.
    final rows = await db.rawQuery(
      '''
      SELECT COALESCE(SUM(MAX(tender - cancels, 0)), 0) AS total FROM (
        SELECT
          COALESCE(
            (SELECT SUM(sp.amount_minor_units) FROM sale_payments sp
             WHERE sp.sale_id = sales.id AND sp.method = 'CASH'),
            CASE WHEN sales.payment_method = 'CASH'
                 THEN sales.total_minor_units ELSE 0 END) AS tender,
          COALESCE((
            SELECT SUM(pk.refund_minor_units) FROM sale_pickups pk
            WHERE pk.sale_id = sales.id AND pk.kind = 'CANCEL'
              AND pk.refund_method = 'CASH'), 0) AS cancels
        FROM sales
        WHERE status = 'VOIDED' AND payment_method <> 'LOAN'
          AND ${notDemoOperator('cashier_id')}
          AND voided_shift_id = ? AND shift_id <> ?
          ${until == null ? '' : 'AND voided_at <= ?'}
      ) x
    ''',
      [shiftId, shiftId, if (until != null) until],
    );
    return rows.first['total'] as int;
  }

  @override
  Future<void> closeShift(
    Shift shift,
    int closingCash, {
    String? userId,
  }) async {
    if (closingCash < 0) throw Exception('Closing cash cannot be negative.');
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'shifts',
        where: "id = ? AND status = 'OPEN'",
        whereArgs: [shift.id],
        limit: 1,
      );
      if (rows.isEmpty) throw Exception('Shift is no longer open.');
      final currentShift = Shift.fromMap(rows.first);
      final notDemoSale = notDemoOperator('cashier_id');
      final notDemoMovement = notDemoOperator('user_id');
      String tender(String method) =>
          'COALESCE('
          '(SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
          'WHERE sp.sale_id = sales.id AND sp.method = \'$method\'), '
          'CASE WHEN sales.payment_method = \'$method\' '
          'THEN sales.total_minor_units ELSE 0 END)';
      final cashSales = await txn.rawQuery(
        "SELECT COALESCE(SUM(${tender('CASH')}), 0) AS total FROM sales WHERE status = 'COMPLETED' AND payment_method <> 'LOAN' AND $notDemoSale AND shift_id = ?",
        [shift.id],
      );
      final movements = await txn.rawQuery(
        "SELECT COALESCE(SUM(CASE WHEN type = 'DEPOSIT' THEN amount_minor_units ELSE -amount_minor_units END), 0) AS total FROM cash_movements WHERE $notDemoMovement AND shift_id = ?",
        [shift.id],
      );
      // Only cross-shift cash refunds reduce this drawer; see
      // [_cashRefundsForShift] for the same-shift netting rule. F1 (D-VOID):
      // a collect-later sale's CASH cancel credits already left their own
      // drawers, so only the untendered remainder comes out of this one.
      final cashVoids = await txn.rawQuery(
        '''
        SELECT COALESCE(SUM(MAX(tender - cancels, 0)), 0) AS total FROM (
          SELECT
            COALESCE(
              (SELECT SUM(sp.amount_minor_units) FROM sale_payments sp
               WHERE sp.sale_id = sales.id AND sp.method = 'CASH'),
              CASE WHEN sales.payment_method = 'CASH'
                   THEN sales.total_minor_units ELSE 0 END) AS tender,
            COALESCE((
              SELECT SUM(pk.refund_minor_units) FROM sale_pickups pk
              WHERE pk.sale_id = sales.id AND pk.kind = 'CANCEL'
                AND pk.refund_method = 'CASH'), 0) AS cancels
          FROM sales
          WHERE status = 'VOIDED' AND payment_method <> 'LOAN'
            AND $notDemoSale
            AND voided_shift_id = ? AND shift_id <> ?
        ) x
        ''',
        [shift.id, shift.id],
      );
      final creditCash = await txn.rawQuery(
        'SELECT COALESCE(SUM(cash_minor_units), 0) AS total '
        'FROM credit_repayments WHERE shift_id = ? '
        'AND ${notDemoOperator('created_by')}',
        [shift.id],
      );
      // F1: the same pickup-refund netting getShiftSummary applies — a CASH
      // cancel refund already left this drawer, so the counted figure must
      // not expect it back (D-SWAP/D-VOID drawer parity).
      final pickupCash = await txn.rawQuery(
        '''
        SELECT COALESCE(SUM(pk.refund_minor_units), 0) AS total
        FROM sale_pickups pk
        JOIN sales cs ON cs.id = pk.sale_id
        WHERE pk.kind = 'CANCEL' AND pk.refund_method = 'CASH'
          AND pk.shift_id = ? AND cs.status = 'COMPLETED'
          AND ${notDemoOperator('pk.created_by')}
        ''',
        [shift.id],
      );
      final expected =
          currentShift.openingCashMinorUnits +
          (cashSales.first['total'] as int) +
          ((creditCash.first['total'] as num?)?.toInt() ?? 0) -
          ((pickupCash.first['total'] as num?)?.toInt() ?? 0) +
          (movements.first['total'] as int) -
          (cashVoids.first['total'] as int);
      await txn.update(
        'shifts',
        {
          'closing_cash_minor_units': closingCash,
          'expected_cash_minor_units': expected,
          'status': 'CLOSED',
          'closed_at': DateTime.now().toIso8601String(),
        },
        where: "id = ? AND status = 'OPEN'",
        whereArgs: [shift.id],
      );
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': userId ?? shift.cashierId,
        'action': 'SHIFT_CLOSED',
        'details':
            'Shift ${shift.id} closed. Expected: $expected, '
            'Counted: $closingCash, Difference: ${closingCash - expected}.',
        'created_at': DateTime.now().toIso8601String(),
      });
      await _enqueueShift(txn, shift.id);
    });
  }

  Future<void> _enqueueShift(Transaction txn, String shiftId) async {
    final rows = await txn.query(
      'shifts',
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.shift,
      entityId: shiftId,
      payload: {'shift': rows.first},
    );
  }

  Future<void> _enqueueCashMovement(Transaction txn, String movementId) async {
    final rows = await txn.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: [movementId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final movement = Map<String, Object?>.from(rows.first);
    // The legacy TEXT column is empty under schema 16 — the proof lives as a
    // BLOB in cash_movement_photos. Re-attach it here (base64, the shape the
    // cloud row and the PWA expect) so an app-captured proof reaches the
    // browser instead of being stranded on the till that recorded it.
    final photos = await txn.query(
      'cash_movement_photos',
      columns: ['jpeg_bytes'],
      where: 'movement_id = ?',
      whereArgs: [movementId],
      limit: 1,
    );
    final bytes = photos.isEmpty ? null : photos.first['jpeg_bytes'];
    if (bytes is List<int> && bytes.isNotEmpty) {
      movement['photo'] = base64Encode(bytes);
    } else {
      movement.remove('photo');
    }
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.cashMovement,
      entityId: movementId,
      payload: {'cash_movement': movement},
    );
  }
}
