import 'dart:convert';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Locally stored, server-issued actor grants.
///
/// A device licence authenticates the DEVICE. It says nothing about which
/// person is operating the till, so the sync gateway will not attribute a
/// staged sale or cash movement to a cashier_id/created_by inside the payload.
/// Instead the native client signs a user in with their
/// password and asks `pos-api` for an opaque grant bound to
/// (tenant, user, device); this class keeps that token in the same local
/// settings table as the licence.
///
/// Security properties:
///   * The grant is a delegated credential, not a password. It expires and is
///     invalidated server-side by a token-version bump (password reset,
///     deactivation, deletion) or device deactivation.
///   * It is stored locally so an offline till can attach it to queued rows
///     when the network returns. It is never written into the outbox payload
///     itself, so a later reader of the outbox cannot replay it as data.
///   * No grant is required to SELL. A missing/expired grant leaves the outbox
///     row queued; it never blocks the register.
class ActorGrantStore {
  /// Settings key prefix. One grant per user id, so a device that several
  /// people use keeps each person's grant rather than overwriting one.
  static const String keyPrefix = 'actor_grant:';

  final Database _db;

  /// The signed-in user, set by the auth shell. Used as the fallback actor for
  /// outbox rows that carry no actor column (e.g. a product edit): the person
  /// operating the till is the actor.
  String? get currentUserId => _currentUserId;
  String? _currentUserId;
  set currentUserId(String? id) {
    _currentUserId = id;
    SyncOutbox.signedInUserId = id;
  }

  // Not const: [currentUserId] is mutable session state.
  ActorGrantStore(this._db);

  static String keyFor(String userId) => '$keyPrefix$userId';

  Future<void> save(
    String userId, {
    required String grant,
    DateTime? expiresAt,
  }) async {
    if (userId.isEmpty || grant.isEmpty) return;
    await LocalDatabase.setSetting(
      _db,
      keyFor(userId),
      jsonEncode({
        'grant': grant,
        'expires_at': expiresAt?.toUtc().toIso8601String(),
      }),
    );
    // What waited for this sign-in goes with the next sync, not hours later.
    await _db.update(
      'sync_outbox',
      {'next_attempt_at': null},
      where: 'synced_at IS NULL AND next_attempt_at IS NOT NULL',
    );
  }

  /// Drops a grant the cloud refused, so the app asks for the password again.
  Future<void> forget(String grant) => _db.delete(
    'settings',
    where: 'key LIKE ? AND instr(value, ?) > 0',
    whereArgs: ['$keyPrefix%', jsonEncode(grant)],
  );

  /// The live grant for [userId], or null when absent/expired/malformed.
  /// Expiry is checked locally so an offline till does not queue a push it
  /// already knows the server will defer.
  Future<String?> grantFor(String userId, {DateTime? now}) async {
    if (userId.isEmpty) return null;
    final raw = await LocalDatabase.getSetting(_db, keyFor(userId));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final grant = decoded['grant'];
      if (grant is! String || grant.isEmpty) return null;
      final expires = DateTime.tryParse('${decoded['expires_at'] ?? ''}');
      if (expires != null &&
          !(now ?? DateTime.now()).toUtc().isBefore(expires.toUtc())) {
        return null;
      }
      return grant;
    } catch (_) {
      return null;
    }
  }

  Future<void> clear(String userId) async {
    await _db.delete(
      'settings',
      where: 'key = ?',
      whereArgs: [keyFor(userId)],
    );
  }

  /// The grant to attach to [entry]: the entry's own actor when it names one
  /// (so an owner's queued edit still resolves after a cashier logs in), else
  /// the currently signed-in user.
  Future<String?> grantForEntry(SyncOutboxEntry entry) async {
    final actor = actorIdOf(entry) ?? currentUserId;
    return actor == null ? null : grantFor(actor);
  }

  /// Every grant [entry] needs, as the sync gateway expects them:
  /// [SyncActorGrantSet.primary] for the row's main actor plus
  /// [SyncActorGrantSet.byActor] for EACH actor id the payload references.
  ///
  /// The payload's actor ids each get their own grant so the server resolves
  /// every actor independently. The payload ids only SELECT which stored grant
  /// to send — the server re-derives the real user from the grant itself.
  Future<SyncActorGrantSet?> grantsForEntry(SyncOutboxEntry entry) async {
    final actorIds = actorIdsOf(entry);
    final wanted = <String>{...actorIds, ?currentUserId};
    final byActor = <String, String>{};
    for (final id in wanted) {
      final grant = await grantFor(id);
      if (grant != null) byActor[id] = grant;
    }
    if (byActor.isEmpty) return null;
    final primaryActor = actorIdOf(entry) ?? currentUserId;
    // The primary grant must belong to the entry's OWN actor. Falling back to
    // any available grant would let the currently signed-in user stand in for
    // a missing actor — e.g. B's grant becoming the primary actor for A's
    // sale. A null primary leaves the row deferred server-side until the real
    // actor's grant can be attached; that is the correct outcome.
    //
    // One exception: an account that was switched off can never sign in again,
    // so an owner who signs in here sends its work, under the owner's name.
    final sender = await _isOff(primaryActor) && await _isOwner(currentUserId)
        ? currentUserId
        : primaryActor;
    return SyncActorGrantSet(
      primary: sender == null ? null : byActor[sender],
      byActor: byActor,
    );
  }

  Future<bool> _isOff(String? userId) =>
      _userIs(userId, '(is_active = 0 OR deleted_at IS NOT NULL)');

  Future<bool> _isOwner(String? userId) => _userIs(
    userId,
    "role = 'OWNER' AND is_active = 1 AND deleted_at IS NULL",
  );

  Future<bool> _userIs(String? userId, String what) async =>
      userId != null &&
      (await _db.query(
        'users',
        columns: ['id'],
        where: 'id = ? AND $what',
        whereArgs: [userId],
      )).isNotEmpty;

  /// Actor ids a queued row's payload claims, used ONLY to choose which
  /// locally stored grants to attach. The server never trusts these fields;
  /// it resolves each grant to a live user and uses THAT user for the column.
  static Set<String> actorIdsOf(SyncOutboxEntry entry) {
    Map<String, dynamic> payload;
    try {
      payload = entry.payload;
    } catch (_) {
      return const {};
    }
    String? read(String objectKey, String field) {
      final object = payload[objectKey];
      if (object is Map) {
        final value = object[field];
        if (value is String && value.isNotEmpty) return value;
      }
      return null;
    }

    String? single(String objectKey, String field) => read(objectKey, field);
    if (SyncEntities.actorStamped.contains(entry.entityType)) {
      final id = payload['actor_id'];
      if (id is String && id.isNotEmpty) return {id};
      final key = SyncEntities.payloadKeys[entry.entityType];
      return {if (key != null) read(key, 'created_by')}.nonNulls.toSet();
    }

    switch (entry.entityType) {
      case SyncEntities.sale:
        return {single('sale', 'cashier_id')}.nonNulls.toSet();
      case SyncEntities.shift:
        return {single('shift', 'cashier_id')}.nonNulls.toSet();
      case SyncEntities.cashMovement:
        return {single('cash_movement', 'user_id')}.nonNulls.toSet();
      case SyncEntities.voidRequest:
        return {single('void_request', 'requested_by')}.nonNulls.toSet();
      case SyncEntities.purchaseVoidRequest:
        return {
          single('purchase_void_request', 'requested_by'),
        }.nonNulls.toSet();
      case SyncEntities.picklist:
        return {single('picklist', 'created_by')}.nonNulls.toSet();
      case SyncEntities.directPurchase:
        return {single('direct_purchase', 'purchased_by')}.nonNulls.toSet();
      case SyncEntities.workersPayEntry:
        return {single('workers_pay_entry', 'created_by')}.nonNulls.toSet();
      // `user` is deliberately absent: the payload id is the ACCOUNT being
      // edited, not the person editing it. Falling through to who was
      // signed in is what attributes an owner's offline cashier edit correctly.
      default:
        return {?_signedIn(payload)};
    }
  }

  /// Actor id a queued row claims, used ONLY to choose which locally stored
  /// grant to attach. The server never trusts this field; it resolves the
  /// grant to a live user and uses that user for every actor column.
  static String? actorIdOf(SyncOutboxEntry entry) {
    Map<String, dynamic> payload;
    try {
      payload = entry.payload;
    } catch (_) {
      return null;
    }
    String? read(String objectKey, String field) {
      final object = payload[objectKey];
      if (object is Map) {
        final value = object[field];
        if (value is String && value.isNotEmpty) return value;
      }
      return null;
    }

    if (SyncEntities.actorStamped.contains(entry.entityType)) {
      final id = payload['actor_id'];
      if (id is String && id.isNotEmpty) return id;
      final key = SyncEntities.payloadKeys[entry.entityType];
      return key == null ? null : read(key, 'created_by');
    }
    switch (entry.entityType) {
      case SyncEntities.sale:
        return read('sale', 'cashier_id');
      case SyncEntities.shift:
        return read('shift', 'cashier_id');
      case SyncEntities.cashMovement:
        return read('cash_movement', 'user_id');
      case SyncEntities.voidRequest:
        return read('void_request', 'requested_by');
      case SyncEntities.purchaseVoidRequest:
        return read('purchase_void_request', 'requested_by');
      case SyncEntities.picklist:
        return read('picklist', 'created_by');
      case SyncEntities.directPurchase:
        return read('direct_purchase', 'purchased_by');
      case SyncEntities.workersPayEntry:
        return read('workers_pay_entry', 'created_by');
      // `user` is deliberately absent: the payload id is the ACCOUNT being
      // edited, not the person editing it. Falling through to who was
      // signed in is what attributes an owner's offline cashier edit correctly.
      default:
        return _signedIn(payload);
    }
  }

  /// Who was signed in when the change was made.
  static String? _signedIn(Map<String, dynamic> payload) {
    final id = payload[SyncOutbox.signedInKey];
    return id is String && id.isNotEmpty ? id : null;
  }
}
