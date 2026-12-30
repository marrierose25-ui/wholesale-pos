import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';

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

  @override
  Future<Shift?> getActiveShift({String? userId}) async {
    await requireFeature(_db, userId, feature: 'register', aliases: ['pos']);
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
    // Whoever may sell needs the drawer their sale goes into.
    await requireFeature(_db, userId, feature: 'register', aliases: ['pos']);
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
    await requireFeature(_db, userId, feature: 'register_history');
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
    await requireFeature(_db, userId, feature: 'register');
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
      await keepDrawer(txn, () async {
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
        // The TEXT column stays empty: the JPEG lives as a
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
    });
  }

  @override
  Future<List<CashMovement>> getCashMovements({
    String? userId,
    String? shiftId,
    DateRange? period,
  }) async {
    // The Register tab lists TODAY's credits/debits, so 'register' is
    // enough for a period that starts today; older days need history.
    await requireFeature(
      _db,
      userId,
      feature: 'register_history',
      aliases: period != null && _startsToday(period.start)
          ? const ['register', 'reports']
          : const ['reports'],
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
        // (a base64 string the ledger view decodes for MemoryImage).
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
    await requireFeature(_db, userId, feature: 'register');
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
      await keepDrawer(txn, () async {
      final row = await _movementRow(txn, movementId);
      if (const ['PENDING', 'APPROVED'].contains(row['void_status'])) {
        throw Exception('This movement is already voided or waiting.');
      }
      await txn.update(
        'cash_movements',
        {
          'void_status': isOwner ? 'APPROVED' : 'PENDING',
          'void_reason': reason.trim(),
          'void_requested_by': userId,
          'void_requested_at': now,
          'voided_by': isOwner ? userId : null,
          'voided_at': isOwner ? now : null,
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
        // An owner's request voids at once — apply the payout-void
        // bookkeeping in the same transaction, like approveCashMovementVoid.
        await _applyPayoutVoid(txn, movementId, userId, now);
      }
      await _enqueueCashVoid(txn, movementId, userId);
      });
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
      await keepDrawer(txn, () async {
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

      // Voiding a workers' pay payout gives the money back to the
      // ledger (PAYOUT_VOID, positive) and writes the WORKERS_PAY_VOIDED
      // audit row, in the same transaction — mirroring the server core.
      await _applyPayoutVoid(txn, movementId, userId, now);

      await _enqueueCashVoid(txn, movementId, userId);
      });
    });
  }

  /// When an APPROVED void lands on a workers'-pay payout, insert the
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
      await _enqueueCashVoid(txn, movementId, userId);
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

  /// UTC Julian day of [col], taking the Addis offset into account when the
  /// local row has no zone suffix. Used to place a move in the shift that was
  /// open at that moment.
  static String _utcExpr(String col) =>
      "julianday(CASE WHEN $col LIKE '%Z' OR $col LIKE '%+00:00' "
      "THEN datetime($col) ELSE datetime($col, '-3 hours') END)";

  /// Local rows store created_at without a zone; cloud-pulled rows may carry
  /// a UTC suffix. Add the Addis offset only when the value is UTC.
  static String _dayExpr(String col) =>
      "CASE WHEN $col LIKE '%Z' OR $col LIKE '%+00:00' "
      "THEN date(datetime($col, '+3 hours')) ELSE substr($col, 1, 10) END";

  /// The shift open at [at] (latest opened_at <= at), else [fallback].
  static String _shiftAt(String at, String fallback) =>
      "COALESCE((SELECT sh.id FROM shifts sh WHERE "
      "${_utcExpr('sh.opened_at')} <= ${_utcExpr(at)} "
      "ORDER BY ${_utcExpr('sh.opened_at')} DESC, sh.id DESC LIMIT 1), $fallback)";

  /// Every movement of money, one row each: the shift, the time, the kind and
  /// the signed amounts in cash (the drawer) and by bank (only written down).
  /// All register figures are sums over this list, so they always agree. The
  /// server has the same list as the view `pos_drawer_moves`.
  ///
  /// A sale stays on its own day with all the money it brought. A return or a
  /// void is a row of its own on the day it went back, and an edit of an older
  /// day is an EDIT row on that day, so a closed day keeps its numbers.
  static final String _movesSql = () {
    String tender(String method) =>
        'COALESCE((SELECT SUM(sp.amount_minor_units) FROM sale_payments sp '
        "WHERE sp.sale_id = s.id AND sp.method = '$method'), "
        "CASE WHEN s.payment_method = '$method' "
        'THEN s.total_minor_units ELSE 0 END) '
        '- COALESCE((SELECT SUM(c.delta_minor_units) '
        'FROM sale_payment_changes c JOIN sale_revisions r '
        "ON r.id = c.revision_id AND (r.kind = 'RETURN' OR "
        "${_dayExpr('r.edited_at')} > ${_dayExpr('s.created_at')}) "
        "WHERE c.sale_id = s.id AND c.method = '$method'), 0)";
    String editSum(String method) =>
        "COALESCE((SELECT SUM(c.delta_minor_units) "
        "FROM sale_payment_changes c WHERE c.sale_id = s.id "
        "AND c.revision_id = r.id AND c.method = '$method'), 0)";
    final realSale = notDemoOperator('s.cashier_id');
    return '''
      SELECT s.shift_id AS shift_id, s.created_at AS at, 'SALE' AS kind,
             ${tender('CASH')} AS cash, ${tender('BANK')} AS bank
      FROM sales s
      WHERE s.status IN ('COMPLETED', 'VOIDED') AND $realSale
      UNION ALL
      SELECT ${_shiftAt('r.edited_at', 's.shift_id')}, r.edited_at, 'EDIT',
             ${editSum('CASH')}, ${editSum('BANK')}
      FROM sale_revisions r JOIN sales s ON s.id = r.sale_id
      WHERE r.kind <> 'RETURN' AND s.status IN ('COMPLETED', 'VOIDED')
        AND ${_dayExpr('r.edited_at')} > ${_dayExpr('s.created_at')} AND $realSale
      UNION ALL
      SELECT COALESCE(s.voided_shift_id, s.shift_id), s.voided_at, 'VOID',
             -s.refund_cash_minor_units, -s.refund_bank_minor_units
      FROM sales s WHERE s.status = 'VOIDED' AND $realSale
      UNION ALL
      SELECT COALESCE(r.refund_shift_id, s.shift_id), r.edited_at, 'RETURN',
             -r.refund_cash_minor_units, -r.refund_bank_minor_units
      FROM sale_revisions r JOIN sales s ON s.id = r.sale_id
      WHERE r.kind = 'RETURN' AND $realSale
      UNION ALL
      SELECT COALESCE(pk.shift_id, s.shift_id), pk.created_at, 'CANCEL',
             CASE WHEN pk.refund_method = 'CASH' THEN -pk.refund_minor_units ELSE 0 END,
             CASE WHEN pk.refund_method = 'BANK' THEN -pk.refund_minor_units ELSE 0 END
      FROM sale_pickups pk JOIN sales s ON s.id = pk.sale_id
      WHERE pk.kind = 'CANCEL' AND $realSale
      UNION ALL
      SELECT bp.shift_id, bp.created_at, 'FAKTUR',
             CASE WHEN bp.method = 'CASH' THEN -bp.amount_minor_units ELSE 0 END,
             CASE WHEN bp.method = 'BANK' THEN -bp.amount_minor_units ELSE 0 END
      FROM bulk_order_payments bp
      WHERE bp.kind = 'REFUND' AND ${notDemoOperator('bp.created_by')}
      UNION ALL
      -- A 'refund:' row only puts the customer's account right; its money is in
      -- the VOID or RETURN above.
      SELECT cr.shift_id, cr.created_at, 'REPAID',
             cr.cash_minor_units, cr.bank_minor_units
      FROM credit_repayments cr
      WHERE cr.id NOT LIKE 'refund:%' AND ${notDemoOperator('cr.created_by')}
      UNION ALL
      -- Bank money of Salesman stays out, like a payment from before cash went
      -- into the drawer (no shift). An undone payment keeps its day; the cash
      -- leaves on the day of the undo. Same rows as pos_drawer_moves.
      SELECT sp.shift_id, COALESCE(sp.decided_at, sp.created_at), 'SALESMAN',
             sp.amount_minor_units, 0
      FROM salesman_payments sp
      WHERE sp.method = 'CASH' AND sp.shift_id IS NOT NULL
        AND (COALESCE(sp.status, 'APPROVED') = 'APPROVED'
             OR sp.undone_at IS NOT NULL)
        AND ${notDemoOperator('sp.created_by')}
      UNION ALL
      SELECT ${_shiftAt('sp.undone_at', 'sp.shift_id')}, sp.undone_at,
             'SALESMAN', -sp.amount_minor_units, 0
      FROM salesman_payments sp
      WHERE sp.method = 'CASH' AND sp.shift_id IS NOT NULL
        AND sp.undone_at IS NOT NULL
        AND ${notDemoOperator('sp.created_by')}
      UNION ALL
      -- Cancelled by an older app, which does not say how the money went back.
      SELECT sp.shift_id, ss.cancelled_at, 'SALESMAN', -sp.amount_minor_units, 0
      FROM salesman_payments sp JOIN salesman_sales ss ON ss.id = sp.sale_id
      WHERE ss.cancelled_at IS NOT NULL AND ss.refund_cash_minor_units IS NULL
        AND sp.method = 'CASH' AND sp.shift_id IS NOT NULL
        AND COALESCE(sp.status, 'APPROVED') = 'APPROVED'
        AND ${notDemoOperator('sp.created_by')}
      UNION ALL
      SELECT ${_shiftAt('ss.cancelled_at', 'NULL')}, ss.cancelled_at,
             'SALESMAN', -ss.refund_cash_minor_units, 0
      FROM salesman_sales ss
      WHERE ss.cancelled_at IS NOT NULL AND ss.refund_cash_minor_units > 0
        AND ${notDemoOperator('ss.cancelled_by')}
      UNION ALL
      SELECT ${_shiftAt('sr.created_at', 'NULL')}, sr.created_at,
             'SALESMAN', -sr.cash_minor_units, 0
      FROM salesman_returns sr
      WHERE sr.cash_minor_units > 0
        AND ${notDemoOperator('sr.created_by')}
      UNION ALL
      SELECT cm.shift_id, cm.created_at,
             CASE WHEN cm.type = 'DEPOSIT' THEN 'DEPOSIT'
                  WHEN cm.purpose = 'WORKERS_PAY' AND cm.type = 'WITHDRAWAL'
                    THEN 'WORKERS' ELSE 'OUT' END,
             CASE WHEN cm.type = 'DEPOSIT' THEN cm.amount_minor_units
                  ELSE -cm.amount_minor_units END, 0
      FROM cash_movements cm
      WHERE cm.type IN ('DEPOSIT', 'WITHDRAWAL', 'EXPENSE')
        AND (cm.void_status IS NULL OR cm.void_status <> 'APPROVED'
             OR ${_dayExpr('cm.voided_at')} > ${_dayExpr('cm.created_at')})
        AND ${notDemoOperator('cm.user_id')}
      UNION ALL
      -- Voided on a later day: it goes back on that day.
      SELECT ${_shiftAt('cm.voided_at', 'cm.shift_id')}, cm.voided_at,
             CASE WHEN cm.type = 'DEPOSIT' THEN 'DEPOSIT_VOID' ELSE 'OUT_VOID' END,
             CASE WHEN cm.type = 'DEPOSIT' THEN -cm.amount_minor_units
                  ELSE cm.amount_minor_units END, 0
      FROM cash_movements cm
      WHERE cm.type IN ('DEPOSIT', 'WITHDRAWAL', 'EXPENSE')
        AND cm.void_status = 'APPROVED'
        AND ${_dayExpr('cm.voided_at')} > ${_dayExpr('cm.created_at')}
        AND ${notDemoOperator('cm.user_id')}
    ''';
  }();

  static const _refundKinds = {'VOID', 'RETURN', 'CANCEL', 'FAKTUR'};

  /// The shift's money by kind, in [start]..[end] when given.
  Future<_Moves> _moves(
    DatabaseExecutor db,
    String shiftId, {
    String? start,
    String? end,
  }) async {
    final rows = await db.rawQuery(
      'SELECT kind, SUM(cash) AS cash, SUM(bank) AS bank FROM ($_movesSql) '
      'WHERE shift_id = ? ${start == null ? '' : 'AND at >= ?'} '
      '${end == null ? '' : 'AND at < ?'} GROUP BY kind',
      [shiftId, ?start, ?end],
    );
    return _Moves(rows);
  }

  static Future<int> _openingCash(DatabaseExecutor db, String shiftId) async {
    final rows = await db.query(
      'shifts',
      columns: ['opening_cash_minor_units'],
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    return (rows.firstOrNull?['opening_cash_minor_units'] as num?)?.toInt() ??
        0;
  }

  /// Public so the workers' pay payout can check the drawer
  /// inside its own transaction; [executor] defaults to the repository
  /// database.
  Future<int> drawerBalanceAt(
    DateTime at,
    String shiftId, [
    DatabaseExecutor? executor,
  ]) async {
    final db = executor ?? _db;
    return await _openingCash(db, shiftId) +
        (await _moves(db, shiftId, end: at.toIso8601String())).allCash;
  }

  /// Runs [change] and refuses it when it takes the open Register below zero.
  /// A Register that is below zero already can still be put right.
  Future<T> keepDrawer<T>(DatabaseExecutor txn, Future<T> Function() change) async {
    Future<int?> drawer() async {
      final id = (await txn.query('shifts', columns: ['id'],
          where: "status = 'OPEN'", limit: 1)).firstOrNull?['id'] as String?;
      return id == null ? null
          : await _openingCash(txn, id) + (await _moves(txn, id)).allCash;
    }
    final before = await drawer();
    final result = await change();
    final after = await drawer();
    final held = before ?? 0;
    if (after != null && after < 0 && after < held) {
      throw Exception('Not enough cash in the Register. It holds '
          '${MoneyUtils.formatBr(held < 0 ? 0 : held)}. '
          'Do Cash in first, or use the bank.');
    }
    return result;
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
    for (final d in days) {
      if (d.day == day) return d;
    }
    // A quiet day still starts with the cash left from the day before.
    final shift = await getActiveShift(userId: userId);
    final drawer = shift == null ? 0 : await drawerBalanceAt(day, shift.id);
    return RegisterDay(
      day: day,
      drawerStart: drawer,
      cashSales: 0,
      bankSales: 0,
      creditRepaymentsCash: 0,
      creditsIn: 0,
      debitsOut: 0,
      cashRefunds: 0,
      cashPaymentChanges: 0,
      drawerEnd: drawer,
      salesCount: 0,
      creditsCount: 0,
      debitsCount: 0,
      voidedCount: 0,
    );
  }

  @override
  Future<List<RegisterDay>> listRegisterDays(
    DateRange range, {
    String? userId,
  }) async {
    // Today's drawer (Register tab) needs 'register'; older days need
    // 'register_history'.
    await requireFeature(
      _db,
      userId,
      feature: 'register_history',
      aliases: _startsToday(range.start) ? const ['register'] : const [],
    );
    final shift = await getActiveShift(userId: userId);
    if (shift == null) return const [];
    final start = range.start.toIso8601String();
    final end = range.end.toIso8601String();

    final byDay = <String, List<Map<String, Object?>>>{};
    for (final row in await _db.rawQuery(
      'SELECT ${_dayExpr('at')} AS day, kind, COUNT(*) AS n, '
      'SUM(cash) AS cash, SUM(bank) AS bank FROM ($_movesSql) '
      'WHERE shift_id = ? AND at >= ? AND at < ? GROUP BY day, kind',
      [shift.id, start, end],
    )) {
      byDay.putIfAbsent(row['day'] as String, () => []).add(row);
    }
    final salesCounts = {
      for (final row in await _db.rawQuery(
        'SELECT ${_dayExpr('created_at')} AS day, COUNT(*) AS n FROM sales '
        "WHERE status = 'COMPLETED' AND payment_method <> 'LOAN' "
        'AND ${notDemoOperator('cashier_id')} AND shift_id = ? '
        'AND created_at >= ? AND created_at < ? GROUP BY day',
        [shift.id, start, end],
      ))
        row['day'] as String: row['n'] as int,
    };

    final editedFrom = {
      for (final row in await _db.rawQuery(
        'SELECT ${_dayExpr('r.edited_at')} AS day, '
        'MIN(${_dayExpr('s.created_at')}) AS from_day '
        'FROM sale_revisions r JOIN sales s ON s.id = r.sale_id '
        "WHERE r.kind <> 'RETURN' AND s.status IN ('COMPLETED', 'VOIDED') "
        "AND ${_dayExpr('r.edited_at')} > ${_dayExpr('s.created_at')} "
        "AND ${notDemoOperator('s.cashier_id')} "
        'AND r.edited_at >= ? AND r.edited_at < ? GROUP BY day',
        [start, end],
      ))
        row['day'] as String: row['from_day'] as String?,
    };

    final out = <RegisterDay>[];
    var drawer = await drawerBalanceAt(range.start, shift.id);
    for (final key in byDay.keys.toList()..sort()) {
      final moves = _Moves(byDay[key]!);
      final parts = key.split('-');
      final drawerStart = drawer;
      drawer += moves.allCash;
      out.add(
        RegisterDay(
          day: DateTime(
            int.parse(parts[0]),
            int.parse(parts[1]),
            int.parse(parts[2]),
          ),
          drawerStart: drawerStart,
          cashSales: moves.cash('SALE'),
          bankSales: moves.bank('SALE') + moves.bank('EDIT'),
          creditRepaymentsCash: moves.cash('REPAID'),
          creditsIn: moves.cash('DEPOSIT'),
          debitsOut: -moves.cash('OUT'),
          cashRefunds: -moves.cash('CANCEL') - moves.cash('FAKTUR'),
          cashPaymentChanges: moves.cash('EDIT')
              + moves.cash('DEPOSIT_VOID') + moves.cash('OUT_VOID'),
          drawerEnd: drawer,
          salesCount: salesCounts[key] ?? 0,
          creditsCount: moves.count('DEPOSIT'),
          debitsCount: moves.count('OUT'),
          voidedCount: moves.count('VOID'),
          voidRefundsCash: -moves.cash('VOID') - moves.cash('RETURN'),
          bankRefunds: moves.refunds.bank,
          workersPaid: -moves.cash('WORKERS'),
          salesmanCash: moves.cash('SALESMAN'),
          editedSaleFrom: moves.cash('DEPOSIT_VOID') + moves.cash('OUT_VOID') == 0
              ? editedFrom[key] : null,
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
    await requireFeature(_db, userId, feature: 'register');
    // One OPEN shift is shared by every login on the device; practice money of
    // a demo cashier stays out of every sum.
    final moves = await _moves(_db, shift.id);
    final voids = await _db.rawQuery(
      '''
      SELECT SUM(total_minor_units) as total
      FROM sales
      WHERE status = 'VOIDED' AND ${notDemoOperator('cashier_id')}
        AND (voided_shift_id = ? OR (voided_shift_id IS NULL AND shift_id = ?))
    ''',
      [shift.id, shift.id],
    );
    return {
      'cash_sales': moves.cash('SALE') + moves.cash('EDIT') + moves.cash('REPAID'),
      'bank_sales': moves.bank('SALE') + moves.bank('EDIT') + moves.bank('REPAID'),
      'voids': (voids.first['total'] as int?) ?? 0,
      'deposits': moves.cash('DEPOSIT') + moves.cash('DEPOSIT_VOID'),
      'withdrawals': -moves.cash('OUT') - moves.cash('WORKERS')
          - moves.cash('OUT_VOID'),
      'cash_refunds': moves.refunds.cash,
      'bank_refunds': moves.refunds.bank,
      'expected_cash': shift.openingCashMinorUnits + moves.allCash,
    };
  }

  @override
  Future<Map<String, int>> getRegisterSnapshot(
    DateRange day, {
    String? userId,
  }) async {
    await requireFeature(_db, userId, feature: 'register');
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
    final today = await _moves(
      _db,
      shift.id,
      start: day.start.toIso8601String(),
      end: day.end.toIso8601String(),
    );
    return {
      'balance':
          shift.openingCashMinorUnits + (await _moves(_db, shift.id)).allCash,
      'today_cash_sales': today.cash('SALE') + today.cash('EDIT') + today.cash('REPAID'),
      'today_bank_sales': today.bank('SALE') + today.bank('EDIT') + today.bank('REPAID'),
      'today_deposits': today.cash('DEPOSIT') + today.cash('DEPOSIT_VOID'),
      'today_withdrawals': -today.cash('OUT') - today.cash('WORKERS')
          - today.cash('OUT_VOID'),
    };
  }

  @override
  Future<void> closeShift(
    Shift shift,
    int closingCash, {
    String? userId,
  }) async {
    await requireFeature(_db, userId, feature: 'register');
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
      final expected =
          currentShift.openingCashMinorUnits +
          (await _moves(txn, shift.id)).allCash;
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

  Future<void> _enqueueCashVoid(
    Transaction txn,
    String movementId,
    String userId,
  ) async {
    final row = await _movementRow(txn, movementId);
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.cashVoid,
      entityId: movementId,
      payload: {
        'actor_id': userId,
        'cash_void': {
          for (final column in const [
            'void_status',
            'void_reason',
            'void_requested_by',
            'void_requested_at',
          ])
            column: row[column],
        },
      },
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
    // The TEXT column is empty: the proof lives as a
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

/// Sums of `_movesSql` by kind; money that went out is negative.
class _Moves {
  final Map<String, Map<String, Object?>> _byKind;

  _Moves(List<Map<String, Object?>> rows)
    : _byKind = {for (final row in rows) row['kind'] as String: row};

  int _int(String kind, String column) =>
      (_byKind[kind]?[column] as num?)?.toInt() ?? 0;

  int cash(String kind) => _int(kind, 'cash');
  int bank(String kind) => _int(kind, 'bank');
  int count(String kind) => _int(kind, 'n');

  int get allCash => _byKind.keys.fold(0, (sum, kind) => sum + cash(kind));

  /// What went back to customers (positive).
  ({int cash, int bank}) get refunds => (
    cash: -SqfliteShiftRepository._refundKinds.fold(0, (s, k) => s + cash(k)),
    bank: -SqfliteShiftRepository._refundKinds.fold(0, (s, k) => s + bank(k)),
  );
}
