import 'package:pos_contracts/pos_contracts.dart';

import '../../api/cloud_api_client.dart';

import 'package:pos_core/register.dart';

/// Web/PWA [ShiftRepository] over the `pos-api` Edge Function.
///
/// Backs the register open/close ("close the drawer") flow the PWA needs. The
/// active shift's cashier is taken from the session token server-side, so the
/// `cashierId`/`userId` arguments exist only to keep the native/cloud call
/// sites interchangeable; the server ignores the client's claim of who it is.
class CloudShiftRepository implements ShiftRepository {
  final CloudApiClient _api;

  CloudShiftRepository(this._api);

  @override
  Future<Shift?> getActiveShift({String? userId}) async {
    final json = await _api.call('get_shift');
    final shift = json['shift'];
    if (shift is! Map<String, dynamic>) return null;
    return Shift.fromMap(shift);
  }

  @override
  Future<Shift> ensureActiveShift(String cashierId, {String? userId}) async {
    final json = await _api.call('ensure_shift');
    final shift = json['shift'];
    if (shift is! Map<String, dynamic>) {
      throw Exception('Server returned no shift.');
    }
    return Shift.fromMap(shift);
  }

  @override
  Future<Map<String, int>> getRegisterSnapshot(
    DateRange day, {
    String? userId,
  }) async {
    final json = await _api.call('register_snapshot', {
      'period_start': isoInstant(day.start),
      'period_end': isoInstant(day.end),
    });
    final snapshot = json['snapshot'];
    if (snapshot is! Map<String, dynamic>) return const {};
    return {
      for (final e in snapshot.entries) e.key: (e.value as num?)?.toInt() ?? 0,
    };
  }

  @override
  Future<List<Shift>> getShiftHistory({
    String? userId,
    DateRange? period,
    String? status,
  }) async {
    final json = await _api.call('shift_history', {
      if (period != null) 'period_start': isoInstant(period.start),
      if (period != null) 'period_end': isoInstant(period.end),
      'status': ?status,
    });
    final rows = json['shifts'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map(Shift.fromMap).toList();
  }

  @override
  Future<void> openShift(String cashierId, int openingCash) async {
    await _api.call('open_shift', {'opening_cash_minor_units': openingCash});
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
    await _api.call('add_cash_movement', {
      'shift_id': shiftId,
      'type': type,
      'amount_minor_units': amount,
      'reason': reason,
      'photo': ?photo,
    });
  }

  @override
  Future<List<CashMovement>> getCashMovements({
    String? userId,
    String? shiftId,
    DateRange? period,
  }) async {
    final json = await _api.call('list_cash_movements', {
      'shift_id': ?shiftId,
      if (period != null) 'period_start': isoInstant(period.start),
      if (period != null) 'period_end': isoInstant(period.end),
    });
    final rows = json['movements'];
    if (rows is! List) return const [];
    return rows
        .whereType<Map<String, dynamic>>()
        .map(CashMovement.fromMap)
        .toList();
  }

  @override
  Future<Map<String, int>> getShiftSummary(
    Shift shift, {
    String? userId,
  }) async {
    final json = await _api.call('shift_summary', {'shift_id': shift.id});
    final summary = json['summary'];
    if (summary is! Map<String, dynamic>) return const {};
    return {
      for (final e in summary.entries) e.key: (e.value as num?)?.toInt() ?? 0,
    };
  }

  @override
  Future<void> requestCashMovementVoid(
    String movementId,
    String reason, {
    required String userId,
  }) => _api
      .call('request_cash_void', {'movement_id': movementId, 'reason': reason})
      .then((_) {});

  @override
  Future<void> approveCashMovementVoid(
    String movementId, {
    required String userId,
  }) =>
      _api.call('approve_cash_void', {'movement_id': movementId}).then((_) {});

  @override
  Future<void> rejectCashMovementVoid(
    String movementId, {
    required String userId,
  }) => _api.call('reject_cash_void', {'movement_id': movementId}).then((_) {});

  @override
  Future<List<CashMovement>> getPendingCashMovementVoids({
    String? userId,
  }) async {
    final movements = await getCashMovements(userId: userId);
    return [
      for (final m in movements)
        if (m.isVoidPending) m,
    ];
  }

  @override
  Future<RegisterDay> getRegisterDay(
    DateTime addisDay, {
    String? userId,
  }) async {
    final json = await _api.call('register_day', {
      'day': isoInstant(DateTime(addisDay.year, addisDay.month, addisDay.day)),
    });
    return RegisterDay.fromMap(Map<String, dynamic>.from(json['day'] as Map));
  }

  @override
  Future<List<RegisterDay>> listRegisterDays(
    DateRange range, {
    String? userId,
  }) async {
    final json = await _api.call('register_days', {
      'period_start': isoInstant(range.start),
      'period_end': isoInstant(range.end),
    });
    final rows = json['days'];
    if (rows is! List) return const [];
    return [
      for (final row in rows)
        RegisterDay.fromMap(Map<String, dynamic>.from(row as Map)),
    ];
  }

  @override
  Future<void> closeShift(
    Shift shift,
    int closingCash, {
    String? userId,
  }) async {
    await _api.call('close_shift', {
      'shift_id': shift.id,
      'closing_cash_minor_units': closingCash,
    });
  }
}
