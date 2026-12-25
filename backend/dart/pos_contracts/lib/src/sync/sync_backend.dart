import 'sync_outbox_entry.dart';

/// One page of cloud-side changes plus the keyset to resume from.
///
/// [changes] is keyed by CLOUD table name (`sales`, `sale_items`, `shifts`,
/// `cash_movements`, `void_requests`, `users`) and holds rows exactly as the
/// server returned them. Nothing is applied here — [SyncPullApplier] decides
/// what lands in SQLite.
class SyncPullResult {
  final Map<String, List<Map<String, dynamic>>> changes;

  /// Opaque cursor of the last row in this page, or null when empty.
  /// `{received_at, id}` for single-key tables, `{received_at, k: {...}}`
  /// for multi-key tables, `{seq}` for the stock-movement feed. Passed back
  /// verbatim on the next call — the client never interprets it.
  final Map<String, dynamic>? nextCursor;

  /// True when the server held back rows, so the caller should page again.
  final bool hasMore;

  const SyncPullResult({
    required this.changes,
    this.nextCursor,
    this.hasMore = false,
  });

  const SyncPullResult.empty()
    : changes = const {},
      nextCursor = null,
      hasMore = false;

  int get rowCount =>
      changes.values.fold(0, (total, rows) => total + rows.length);

  bool get isEmpty => rowCount == 0;
}

/// The actor grants to attach to one outbox entry (Request 3 acceptance).
///
/// [primary] is the single grant sent as `actorGrant` — the entry's main
/// actor. [byActor] maps every actor id the payload references (a money
/// entry's `created_by`, `completed_by`, `deleted_by`, …) to that user's
/// grant, sent as `actorGrants` so the server can resolve EACH actor through
/// its own server-issued credential instead of attributing the whole entity
/// to one person.
class SyncActorGrantSet {
  final String? primary;
  final Map<String, String> byActor;

  const SyncActorGrantSet({this.primary, this.byActor = const {}});
}

/// Looks up the grants for one outbox entry at push time. Returns null when
/// no grant is available — the entry is still pushed and simply defers
/// server-side until a grant can be attached.
typedef SyncGrantProvider = Future<SyncActorGrantSet?> Function(
  SyncOutboxEntry entry,
);

/// One permanently refused outbox row, reported by a [SyncBackend] so the
/// caller can quarantine it instead of silently dropping it. [entryId] is the
/// outbox row id; [error] is the server's reason, safe to show an operator.
class SyncPushRejection {
  final String entryId;
  final String entityId;
  final String error;

  const SyncPushRejection({
    required this.entryId,
    required this.entityId,
    required this.error,
  });
}

/// Per-entry verdicts from one push batch (Request 3 acceptance).
///
/// Only [acked] rows may be marked synced: the server confirmed the record
/// landed. [rejected] rows are PERMANENT refusals — they must be quarantined
/// in durable local storage with their payload and [SyncPushRejection.error],
/// never acked and never pruned. Deferred and retryable rows simply stay
/// queued (they are in neither set).
class SyncPushOutcome {
  /// Outbox row ids ([SyncOutboxEntry.id]) the server confirmed applied.
  final Set<String> acked;

  /// Permanent per-entry refusals to quarantine.
  final List<SyncPushRejection> rejected;

  /// Entries the server reported as deferred (e.g. waiting for an actor
  /// grant). Informational; those rows stay queued like everything unacked.
  final int deferred;

  /// Deferred outbox row ids with the server's reason. The caller backs these
  /// rows off so they stop holding the front of the queue (SYNC-06).
  final Map<String, String> deferredEntries;

  const SyncPushOutcome({
    this.acked = const {},
    this.rejected = const [],
    this.deferred = 0,
    this.deferredEntries = const {},
  });

  static const SyncPushOutcome empty = SyncPushOutcome();
}

/// Per-entry verdicts from a quarantine-recovery pass (Request 3 P1).
///
/// [applied] rows are confirmed landed — mark the outbox row synced.
/// [rejected] rows were refused AGAIN — they stay quarantined with the new
/// server reason. [retryable] rows are deferred or still staged — they go
/// back to the normal pending queue. [missing] rows have no staged copy
/// server-side at all — they stay quarantined with the explanation.
class SyncRecoveryOutcome {
  final Set<String> applied;
  final List<SyncPushRejection> rejected;
  final Set<String> retryable;
  final List<SyncPushRejection> missing;

  const SyncRecoveryOutcome({
    this.applied = const {},
    this.rejected = const [],
    this.retryable = const {},
    this.missing = const [],
  });

  static const SyncRecoveryOutcome empty = SyncRecoveryOutcome();
}

/// A [SyncBackend] that can ask the cloud to re-validate quarantined records.
///
/// Re-queueing a quarantined outbox row locally is NOT recovery: the staged
/// server row is still REJECTED and refuses identically forever. Only a
/// backend that implements this can honour an operator "retry" — anything
/// else must tell the operator recovery is unsupported instead of pretending
/// the requeue did something.
abstract class SyncRecoveryBackend {
  /// Asks the server to re-queue each entry's still-REJECTED staged row and
  /// re-run it through the normal apply path. The entries are the quarantined
  /// outbox rows; the payload is NOT re-sent — the server already holds it.
  Future<SyncRecoveryOutcome> recover(List<SyncOutboxEntry> entries);
}

/// Seam between the offline POS and whatever remote store is used later
/// (Supabase/PostgREST, a REST API, etc.). The app never talks to the network
/// directly — it hands batches of queued changes to a [SyncBackend].
///
/// Implementations must be idempotent: the same entry may be pushed more than
/// once (e.g. after a crash between a successful push and marking it synced), so
/// the backend should upsert by [SyncOutboxEntry.entityId].
///
/// [pull] is the other half: without it a till can only send, so a second
/// device never learns about the first one's transactions.
abstract class SyncBackend {
  /// True when a remote target is configured and reachable enough to try.
  bool get isConfigured;

  /// Pushes a batch of queued changes. Throw on any wholesale failure; the
  /// caller leaves every row in the outbox and retries later.
  ///
  /// Return a [SyncPushOutcome]: only [SyncPushOutcome.acked] ids are marked
  /// synced, [SyncPushOutcome.rejected] ids are quarantined with their server
  /// error, and everything else stays queued for the next drain.
  ///
  /// Back-ends that cannot report per-entry outcomes ack the whole batch
  /// (the pre-existing behaviour).
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries);

  /// Fetches cloud changes recorded after [cursor].
  ///
  /// A null cursor asks for the tenant's history from the beginning, which is
  /// what a device does on its first sync. Throw on a transport or auth
  /// failure — the caller keeps its cursor and retries, so a pull can never
  /// lose rows or apply a partial page out of order.
  ///
  /// [tables] narrows the page to specific cloud tables. Callers page one table
  /// at a time on purpose: a keyset cursor is only ordered within one table, so
  /// a mixed page would let a fast-moving table drag the cursor past rows a
  /// slower one has not delivered yet.
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  });
}

/// The answer to [SyncBatchPullBackend.pullMany].
class SyncBatchPullResult {
  /// One page per table that has rows, in the order asked. A table that is
  /// missing before [next] has nothing new.
  final List<(String table, SyncPullResult page)> pages;

  /// The first table the cloud did not look at, or null when all were.
  final String? next;

  const SyncBatchPullResult({required this.pages, this.next});
}

/// A [SyncBackend] that answers for every table with one request, so a quiet
/// round costs one server call instead of one per table.
abstract class SyncBatchPullBackend {
  /// [cursors] holds every table to ask for, parents before children, each
  /// with its stored cursor or null.
  Future<SyncBatchPullResult> pullMany(
    Map<String, Map<String, dynamic>?> cursors, {
    int limit = 1000,
  });
}

/// The cloud refused this device's licence — as opposed to being unreachable.
///
/// The distinction is the whole difference between "offline, keep selling" and
/// "this till will never sync until it is activated": the first fixes itself on
/// the next tick, the second needs the operator to paste the shop's activation
/// code. A pre-Phase-17 `license.key` validates locally but carries no tenant,
/// so the gateway answers 401 for it and sync would otherwise fail silently.
class SyncAuthException implements Exception {
  final String message;

  const SyncAuthException(this.message);

  @override
  String toString() => message;
}

/// The cloud refused a push because the request body was too large (HTTP
/// 413). Nothing in the batch was stored; the caller sends a smaller batch
/// (SYNC-05).
class SyncPayloadTooLargeException implements Exception {
  final String message;

  const SyncPayloadTooLargeException([
    this.message = 'The upload was too large for the cloud.',
  ]);

  @override
  String toString() => message;
}

/// Default backend used while the app is still purely offline (and in tests).
/// It accepts nothing and throws nothing: rows simply stay queued, so wiring a
/// real backend later is a drop-in replacement with no other code changes.
class NoopSyncBackend implements SyncBackend {
  const NoopSyncBackend();

  @override
  bool get isConfigured => false;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async {
    // Intentionally does nothing. The outbox retains every row.
    return SyncPushOutcome.empty;
  }

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async => const SyncPullResult.empty();
}
