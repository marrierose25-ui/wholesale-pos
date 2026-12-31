import 'dart:convert';

import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/sales.dart' show RefundWay;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

/// Outcome of one reconciliation pass over [PendingOwnerActions].
class OwnerActionReconcileResult {
  /// Entries the server confirmed this pass (already removed locally).
  final int confirmed;

  /// Entries still awaiting authorization (kept in the pending store).
  final int stillPending;

  /// pos-api refused the owner's credentials — nothing was attempted.
  final bool authFailed;

  /// Entries the cloud had already decided another way. The cloud's decision
  /// stands and this device takes it over; a purchase void it refused is also
  /// in the list of refused changes.
  final int conflicts;

  /// First server/client error encountered, safe to show the operator.
  final String? error;

  const OwnerActionReconcileResult({
    required this.confirmed,
    required this.stillPending,
    this.authFailed = false,
    this.conflicts = 0,
    this.error,
  });
}

/// Releases locally-recorded owner transitions (offline voids / void-request
/// decisions) through the authenticated `pos-api` surface.
///
/// The sync gateway stages DATA only — it can no longer
/// turn a pushed `VOIDED`/`APPROVED`/`REJECTED` payload into an authoritative
/// transition, because a license proves the device, not which user acted.
/// The release path:
///
///   * **Prerequisite ordering** — an action is only attempted after its
///     target is verified present in the cloud (a staged-but-unapplied sync
///     row does not count). If the target has not landed yet, the entry
///     stays pending and is retried on the next pass. After a JSON restore
///     the outbox rows are gone, so the prerequisite sync event is re-queued
///     from the local row before the check.
///   * **Idempotent retries** — if the transition committed but the response
///     was lost, the next attempt sees a conflict. Instead of trusting the
///     error, the reconciler reads the authoritative state through pos-api
///     and confirms the entry only when it matches the exact intended
///     action AND actor. For a conflicting decision the cloud's stands: the
///     void made here is taken back and the entry is done ([_settle]).
///
/// The sync loop does this by itself with the owner's actor grant
/// ([releaseWithGrants]); Settings keeps the way with a password for a device
/// without one. There the owner re-authenticates with their pos-api (cloud)
/// credentials — the
/// same phone + password the web/PWA uses, NOT necessarily the local till
/// password. [CloudApiClient] holds the returned JWT in memory only; the
/// pending record's `localUserId` is audit context and is never sent as
/// proof of identity.
class OwnerActionReconciler {
  final Database db;
  final CloudApiClient api;

  /// The shop's activation code — the tenant identity `pos-api` resolves at
  /// login. Read from the same `settings` key [DeviceActivation] writes.
  final String activationCode;

  /// The verified pos-api user id from the login response — used ONLY to
  /// confirm that an already-applied transition was made by this same
  /// owner, never sent to the server as authorization.
  String? _authedUserId;

  OwnerActionReconciler({
    required this.db,
    required this.api,
    required this.activationCode,
  });

  /// True when there is queued owner work AND this build can reach pos-api.
  /// A corrupt pending store counts as pending so the owner is prompted and
  /// the raw record is preserved for recovery rather than silently dropped.
  Future<bool> hasPending() async {
    if (!api.isConfigured || activationCode.isEmpty) return false;
    try {
      return (await PendingOwnerActions.load(db)).isNotEmpty;
    } on PendingOwnerActionsCorrupt {
      return true;
    }
  }

  /// Number of unresolved pending actions (for UI indicators). Returns -1
  /// when the store is corrupt so the UI can show a recovery state.
  Future<int> pendingCount() async {
    try {
      return (await PendingOwnerActions.load(db)).length;
    } on PendingOwnerActionsCorrupt {
      return -1;
    }
  }

  /// Attempts every pending action in order. Stops at the first hard
  /// failure (bad credentials, owner-required refusal, network) so a refused
  /// session cannot partially drain the queue; entries already confirmed
  /// are still removed.
  Future<OwnerActionReconcileResult> reconcile({
    required String username,
    required String password,
  }) async {
    final List<PendingOwnerAction> pending;
    try {
      pending = await PendingOwnerActions.load(db);
    } on PendingOwnerActionsCorrupt catch (e) {
      return OwnerActionReconcileResult(
        confirmed: 0,
        stillPending: -1,
        error: 'Pending owner-action record is corrupt: ${e.reason}. '
            'Raw data preserved for recovery.',
      );
    }
    if (pending.isEmpty) {
      return const OwnerActionReconcileResult(confirmed: 0, stillPending: 0);
    }
    if (!api.isConfigured || activationCode.isEmpty) {
      return OwnerActionReconcileResult(
        confirmed: 0,
        stillPending: pending.length,
        error: 'This build cannot reach the cloud authorization service.',
      );
    }

    try {
      final json = await api.call('login', {
        'activation_code': activationCode,
        'username': PhoneNumber.loginIdentifier(username),
        'password': password,
      });
      final token = json['token'];
      if (token is! String || token.isEmpty) {
        return OwnerActionReconcileResult(
          confirmed: 0,
          stillPending: pending.length,
          authFailed: true,
          error: 'Sign-in did not return a session.',
        );
      }
      api.token = token;
      _authedUserId = json['user_id'] is String ? json['user_id'] as String : null;
    } on CloudApiException catch (e) {
      return OwnerActionReconcileResult(
        confirmed: 0,
        stillPending: pending.length,
        authFailed: true,
        error: e.message,
      );
    }

    return _release(pending);
  }

  DateTime _notBefore = DateTime.fromMillisecondsSinceEpoch(0);

  /// Releases what waits without asking anyone: the grant this device got when
  /// that owner signed in with their password says who voided. Called after
  /// every push, so other devices see a void as soon as they see a sale.
  Future<void> releaseWithGrants({
    required Future<String?> Function() license,
    required Future<String?> Function(String userId) grantFor,
  }) async {
    if (!api.isConfigured || DateTime.now().isBefore(_notBefore)) return;
    final pending = await PendingOwnerActions.load(db);
    if (pending.isEmpty) return;
    // What stays (a refusal, a conflict, no grant) is not tried every cycle.
    _notBefore = DateTime.now().add(const Duration(minutes: 1));
    final signed = await license();
    if (signed == null || signed.isEmpty) return;
    for (final owner in {for (final a in pending) a.localUserId}) {
      final grant = await grantFor(owner);
      if (grant == null) continue;
      final json = await api.call('owner_void_session', {
        'license': signed,
        'grant': grant,
      });
      api.token = json['token'] as String;
      _authedUserId = json['user_id'] as String;
      final result = await _release([
        for (final a in pending)
          if (a.localUserId == owner) a,
      ]);
      if (result.stillPending == 0) {
        _notBefore = DateTime.fromMillisecondsSinceEpoch(0);
      }
    }
  }

  /// The answer to a request, as the person signed in on this device.
  Future<void> answerRequest(
    Map<String, Object?> body, {
    required String userId,
    required Future<String?> Function() license,
    required Future<String?> Function(String userId) grantFor,
  }) async {
    final signed = await license();
    final grant = await grantFor(userId);
    if (!api.isConfigured || signed == null || grant == null) {
      throw Exception(
        'Sign out and sign in again with internet, then try again.',
      );
    }
    try {
      final json = await api.call('owner_void_session', {
        'license': signed,
        'grant': grant,
      });
      api.token = json['token'] as String;
      await api.call('decide_request', body);
    } on CloudApiException catch (e) {
      // Without a status the server was never reached.
      if (e.statusCode == null) {
        throw Exception(
          'Answering needs internet. Try again when you are online.',
        );
      }
      rethrow;
    }
  }

  Future<OwnerActionReconcileResult> _release(
    List<PendingOwnerAction> pending,
  ) async {
    final confirmed = <String>{};
    var conflicts = 0;
    String? firstError;
    var stop = false;
    for (final action in pending) {
      if (stop) break;
      // Assess authoritative state BEFORE executing.
      // A target that already reflects this exact action is confirmed
      // without a second privileged call; a conflicting decision is kept
      // pending and surfaced; a missing target waits for the sync pipeline.
      var verdict = await _assess(action);
      if (verdict == Verdict.waitingForTarget) {
        await _ensureOutboxTarget(action);
      }
      if (verdict == Verdict.waitingForTarget ||
          verdict == Verdict.retryableFailure) {
        if (verdict == Verdict.retryableFailure) {
          firstError ??= 'Could not verify cloud state.';
          stop = true;
        }
        continue; // stays pending; retried on the next pass
      }
      if (verdict == Verdict.confirmed) {
        if (await _sendAgain(action)) confirmed.add(action.dedupeKey);
        continue;
      }
      if (verdict == Verdict.conflict) {
        conflicts++;
        if (await _settle(action, 'Somebody else changed it first.')) {
          confirmed.add(action.dedupeKey);
        }
        continue;
      }
      // readyToExecute — attempt the privileged transition.
      try {
        await _callAction(action);
        confirmed.add(action.dedupeKey);
      } on CloudApiException catch (e) {
        firstError ??= e.message;
        if (e.message.toLowerCase().contains('owner')) {
          // Not an owner (or session revoked): nothing else can succeed.
          stop = true;
          break;
        }
        // The transition may have committed with a lost response. Re-assess
        // authoritative state rather than trusting the error.
        verdict = await _assess(action);
        if (verdict == Verdict.confirmed) {
          if (await _sendAgain(action)) {
            confirmed.add(action.dedupeKey);
          }
        } else if (verdict == Verdict.conflict ||
            // The server answered and refused a purchase void: another till
            // already sold its goods.
            (verdict == Verdict.readyToExecute &&
                const [400, 409].contains(e.statusCode) &&
                PendingOwnerActions.purchaseKinds.contains(action.kind))) {
          conflicts++;
          if (await _settle(action, e.message)) confirmed.add(action.dedupeKey);
        } else {
          stop = true; // waitingForTarget/retryableFailure: keep queued
        }
      }
    }

    await PendingOwnerActions.removeConfirmed(db, confirmed);
    final remaining = await PendingOwnerActions.load(db);
    return OwnerActionReconcileResult(
      confirmed: confirmed.length,
      stillPending: remaining.length,
      conflicts: conflicts,
      error: firstError,
    );
  }

  /// Done in the cloud already, its answer got lost: while the entry waited, the
  /// pull passed over the cloud's row (its time, its name), so it comes again.
  Future<bool> _sendAgain(PendingOwnerAction action) async {
    try {
      await api.call('send_again', {'id': await _rowToSend(action)});
      return true;
    } on CloudApiException {
      return false;
    }
  }

  /// A purchase by its own id: the cloud does not know this device's request
  /// when somebody voided the purchase before it came.
  Future<String> _rowToSend(PendingOwnerAction action) async {
    if (!PendingOwnerActions.purchaseKinds.contains(action.kind)) {
      return action.targetId;
    }
    final purchase = await _localPurchase(db, action);
    return purchase?['id'] as String? ?? action.targetId;
  }

  /// The cloud decided otherwise. Every device must show the same, so what
  /// was done here is taken back and the cloud sends its own rows again.
  /// False when that did not work out; the entry then waits.
  Future<bool> _settle(PendingOwnerAction action, String why) async {
    try {
      final target = await _rowToSend(action);
      if (action.kind == PendingOwnerActions.approveVoid) {
        // Turned down on one device, approved on another: the goods and the
        // money went back, so the sale is voided.
        final req = await _findVoidRequest(target);
        if ('${req?['status']}' == 'REJECTED') {
          await api.call('void_sale', {
            'sale_id': req!['sale_id'],
            'reason': req['reason'] ?? 'Void request approved',
            ...await _refundOf('${req['sale_id']}'),
          });
        }
      }
      String? undo;
      if (action.kind == PendingOwnerActions.voidPurchase ||
          action.kind == PendingOwnerActions.approvePurchaseVoid) {
        undo = (await _localPurchase(db, action))?['id'] as String?;
      }
      await api.call('send_again', {'id': target});
      if (undo != null) {
        await db.transaction(
          (txn) => SyncPullApplier(db).undoPurchaseVoid(txn, undo!, why),
        );
      }
      return true;
    } on CloudApiException {
      return false;
    }
  }

  /// How the money of this void (by sale or request id) went back on this
  /// device, and when: the cloud keeps the same.
  Future<Map<String, Object?>> _refundOf(String saleOrRequestId) async {
    final rows = await db.rawQuery(
      'SELECT * FROM sales WHERE status = \'VOIDED\' AND id = COALESCE('
      '(SELECT sale_id FROM void_requests WHERE id = ?), ?)',
      [saleOrRequestId, saleOrRequestId],
    );
    final sale = rows.firstOrNull;
    // Void known only by its answer from another device: the way it was paid.
    if (sale == null) return const {'refund': <String, Object?>{}};
    return {
      'refund': RefundWay.ofAmounts(
        sale['refund_cash_minor_units'] as int,
        sale['refund_bank_minor_units'] as int,
        sale['refund_bank_name'] as String?,
      ).toJson(),
      'voided_at': SyncOutbox.timestampsToUtc(sale)['voided_at'],
    };
  }

  Future<void> _callAction(PendingOwnerAction action) {
    switch (action.kind) {
      case PendingOwnerActions.voidSale:
        return _refundOf(action.targetId).then(
          (refund) => api.call('void_sale', {
            'sale_id': action.targetId,
            'reason': action.reason ?? '',
            ...refund,
          }),
        );
      case PendingOwnerActions.approveVoid:
        return _refundOf(action.targetId).then(
          (refund) => api.call('approve_void', {
            'request_id': action.targetId,
            ...refund,
          }),
        );
      case PendingOwnerActions.rejectVoid:
        return api.call('reject_void', {'request_id': action.targetId});
      case PendingOwnerActions.voidPurchase:
        return _localPurchase(db, action).then(
          (local) => api.call('void_purchase', {
            'purchase_id': action.targetId,
            'reason': action.reason ?? '',
            'expected_edit_count': ?local?['edit_count'],
          }),
        );
      case PendingOwnerActions.approvePurchaseVoid:
        return _localPurchase(db, action).then(
          (local) => api.call('approve_purchase_void', {
            'request_id': action.targetId,
            'expected_edit_count': ?local?['edit_count'],
          }),
        );
      case PendingOwnerActions.rejectPurchaseVoid:
        return api.call('reject_purchase_void', {
          'request_id': action.targetId,
        });
      default:
        throw CloudApiException('Unknown pending action: ${action.kind}');
    }
  }

  /// Re-queues the sync event for the action's target when the outbox no
  /// longer holds it (JSON restore deletes `sync_outbox` but keeps
  /// `settings`, so pending actions would otherwise wait forever for a
  /// cloud record that can never arrive). Idempotent: the server applies
  /// by entity id, so a duplicate push is a no-op.
  Future<void> _ensureOutboxTarget(PendingOwnerAction action) async {
    if (PendingOwnerActions.purchaseKinds.contains(action.kind)) {
      return _ensurePurchaseTarget(action);
    }
    final entityType = action.kind == PendingOwnerActions.voidSale
        ? SyncEntities.sale
        : SyncEntities.voidRequest;
    // Check-and-insert in one transaction so two concurrent reconciles
    // cannot both observe "missing" and double-enqueue.
    await db.transaction((txn) async {
      final queued = await txn.query(
        'sync_outbox',
        columns: const ['id'],
        where: 'entity_type = ? AND entity_id = ? AND synced_at IS NULL',
        whereArgs: [entityType, action.targetId],
        limit: 1,
      );
      if (queued.isNotEmpty) return;

      if (action.kind == PendingOwnerActions.voidSale) {
        final saleRows = await txn.query(
          'sales',
          where: 'id = ?',
          whereArgs: [action.targetId],
          limit: 1,
        );
        if (saleRows.isEmpty) return; // nothing to sync; stays pending
        final items = await txn.query(
          'sale_items',
          where: 'sale_id = ?',
          whereArgs: [action.targetId],
        );
        await txn.insert('sync_outbox', {
          'id': const Uuid().v4(),
          'entity_type': entityType,
          'entity_id': action.targetId,
          'operation': 'upsert',
          'payload': jsonEncode({
            'sale': SyncOutbox.timestampsToUtc(saleRows.first),
            'items': [
              for (final i in items) SyncOutbox.timestampsToUtc(i),
            ],
          }),
          'created_at': DateTime.now().toIso8601String(),
          'synced_at': null,
        });
      } else {
        final rows = await txn.query(
          'void_requests',
          where: 'id = ?',
          whereArgs: [action.targetId],
          limit: 1,
        );
        if (rows.isEmpty) return;
        await txn.insert('sync_outbox', {
          'id': const Uuid().v4(),
          'entity_type': entityType,
          'entity_id': action.targetId,
          'operation': 'upsert',
          'payload': jsonEncode({
            'void_request': SyncOutbox.timestampsToUtc(rows.first),
          }),
          'created_at': DateTime.now().toIso8601String(),
          'synced_at': null,
        });
      }
    });
  }

  /// The local purchase an owner action is about; null when a newer request
  /// replaced the one this action decided.
  Future<Map<String, Object?>?> _localPurchase(
    DatabaseExecutor executor,
    PendingOwnerAction action,
  ) async {
    final rows = await executor.query(
      'direct_purchases',
      where: action.kind == PendingOwnerActions.voidPurchase
          ? 'id = ?'
          : 'void_request_id = ?',
      whereArgs: [action.targetId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// A restored backup has no outbox rows at all: put the purchase, and the
  /// request the owner decided, back in the queue. An edited purchase is left
  /// out, because its original lines are gone and the server would refuse it.
  Future<void> _ensurePurchaseTarget(PendingOwnerAction action) async {
    final purchase = await _localPurchase(db, action);
    if (purchase == null) return;
    final purchaseId = purchase['id'] as String;
    final requestId = action.kind == PendingOwnerActions.voidPurchase
        ? null
        : action.targetId;
    final known = await db.query(
      'sync_outbox',
      columns: const ['id'],
      where: 'entity_id IN (?, ?)',
      whereArgs: [purchaseId, requestId ?? purchaseId],
      limit: 1,
    );
    if (known.isNotEmpty ||
        await _assess(action) != Verdict.waitingForTarget) {
      return;
    }
    await db.transaction((txn) async {
      if (((purchase['edit_count'] as num?)?.toInt() ?? 0) == 0) {
        await SqfliteDirectPurchaseRepository.enqueueAggregate(txn, purchaseId);
      }
      if (requestId != null) {
        await SqfliteDirectPurchaseRepository.enqueueVoidRequest(txn, purchase);
      }
    });
  }

  Future<Verdict> _assessPurchase(PendingOwnerAction action) async {
    final local = await _localPurchase(db, action);
    if (local == null) {
      return action.kind == PendingOwnerActions.rejectPurchaseVoid
          ? Verdict.confirmed
          : Verdict.conflict;
    }
    final res = await api.call('get_direct_purchase', {'id': local['id']});
    final cloud = res['purchase'];
    if (cloud == null) return Verdict.waitingForTarget;
    if (cloud is! Map) return Verdict.retryableFailure;
    final rejecting = action.kind == PendingOwnerActions.rejectPurchaseVoid;
    if (cloud['status'] == 'VOIDED') {
      // Whoever voided it, the server wrote the same stock and pay rows.
      return rejecting ? Verdict.conflict : Verdict.confirmed;
    }
    int edits(Object? v) => (v as num?)?.toInt() ?? 0;
    final behind = edits(cloud['edit_count']) - edits(local['edit_count']);
    if (!rejecting && behind != 0) {
      // Behind: this device's edit is still in the queue. Ahead: another
      // device changed the goods this void took back.
      return behind < 0 ? Verdict.waitingForTarget : Verdict.conflict;
    }
    if (action.kind == PendingOwnerActions.voidPurchase) {
      return Verdict.readyToExecute;
    }
    if (cloud['void_request_id'] != action.targetId) {
      return Verdict.waitingForTarget;
    }
    if (cloud['void_status'] == 'REJECTED') {
      return rejecting ? Verdict.confirmed : Verdict.conflict;
    }
    return Verdict.readyToExecute;
  }

  /// Exact-id void-request lookup. `status` may be null to probe every
  /// decision state — exact-id queries bypass the list page limit, so this
  /// is reliable regardless of how many requests the shop has.
  Future<Map<String, dynamic>?> _findVoidRequest(
    String requestId, {
    String? status,
  }) async {
    final statuses = status != null
        ? [status]
        : const ['PENDING', 'APPROVED', 'REJECTED'];
    for (final s in statuses) {
      final res = await api.call('list_void_requests', {
        'request_id': requestId,
        'status': s,
        'limit': 1,
      });
      final reqs = res['void_requests'];
      if (reqs is List && reqs.isNotEmpty && reqs.first is Map) {
        return Map<String, dynamic>.from(reqs.first as Map);
      }
    }
    return null;
  }

  /// Authoritative-state assessment for [action] (verdict
  /// model). Reads only through pos-api's tenant-scoped, JWT-authenticated
  /// endpoints — never trusts local rows or payload claims.
  Future<Verdict> _assess(PendingOwnerAction action) async {
    try {
      if (PendingOwnerActions.purchaseKinds.contains(action.kind)) {
        return await _assessPurchase(action);
      }
      if (action.kind == PendingOwnerActions.voidSale) {
        final res = await api.call('search_sales', {
          'sale_id': action.targetId,
          'limit': 1,
        });
        final sales = res['sales'];
        if (sales is! List || sales.isEmpty) return Verdict.waitingForTarget;
        final sale = sales.first;
        if (sale is! Map) return Verdict.retryableFailure;
        final status = '${sale['status']}';
        if (status == 'VOIDED') {
          // Confirmed only when the recorded voidor is this same verified
          // owner AND the reason matches the recorded intent.
          final sameActor = '${sale['voided_by']}' == _authedUserId;
          final sameReason = _norm(sale['void_reason']) ==
              _norm(action.reason);
          return sameActor && sameReason
              ? Verdict.confirmed
              : Verdict.conflict;
        }
        return status == 'COMPLETED'
            ? Verdict.readyToExecute
            : Verdict.conflict;
      }

      final wanted = action.kind == PendingOwnerActions.approveVoid
          ? 'APPROVED'
          : 'REJECTED';
      final other = action.kind == PendingOwnerActions.approveVoid
          ? 'REJECTED'
          : 'APPROVED';
      final req = await _findVoidRequest(action.targetId);
      if (req == null) return Verdict.waitingForTarget;
      final status = '${req['status']}';
      final decidedBy = '${req['decided_by']}';
      if (status == wanted) {
        return decidedBy == _authedUserId
            ? Verdict.confirmed
            : Verdict.conflict;
      }
      if (status == other) return Verdict.conflict;
      return status == 'PENDING'
          ? Verdict.readyToExecute
          : Verdict.conflict;
    } on CloudApiException {
      return Verdict.retryableFailure;
    }
  }

  static String _norm(Object? v) =>
      v == null ? '' : v.toString().trim().toLowerCase();
}

/// Explicit reconciliation verdicts.
enum Verdict {
  /// Authoritative cloud state already reflects exactly this action by this
  /// verified actor — safe to drop the pending record.
  confirmed,

  /// The cloud holds a DIFFERENT authoritative decision (other actor, or
  /// same actor with different parameters). Never overwritten.
  conflict,

  /// The target record has not reached the cloud business table yet.
  waitingForTarget,

  /// Target exists and is still in the pre-transition state — safe to call
  /// the privileged pos-api action.
  readyToExecute,

  /// Transient failure (network, 5xx, unreadable state) — retry later.
  retryableFailure,
}
