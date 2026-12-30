import 'sync_outbox_entry.dart';

/// Persistence and lifecycle for the local sync outbox.
///
/// Enqueuing lives in the SQLite implementation (`SyncOutbox`), called inside
/// business transactions; this contract only covers draining the queue.
abstract class SyncOutboxRepository {
  /// Oldest unsynced entries first, so the cloud sees events in order.
  /// Entries backed off after a deferral are left out until their
  /// `next_attempt_at` has passed (SYNC-06).
  Future<List<SyncOutboxEntry>> pending({int limit = 200});

  /// Number of entries still waiting to be pushed, backed-off ones included.
  Future<int> pendingCount();

  /// Backs off entries the server deferred: each one's attempt count goes up
  /// and it is skipped until now + min(2^attempts, 60) minutes, so newer
  /// entries behind it can upload. [reasons] maps outbox id -> server reason.
  Future<void> markDeferred(Map<String, String> reasons);

  /// How many queued entries are currently backed off, and the reason most
  /// of them share (null when none are).
  Future<SyncDeferralSummary> deferralSummary();

  /// Marks entries as pushed. Done only after the backend confirmed the
  /// server applied them — never for deferred, retryable, or rejected rows.
  Future<void> markSynced(List<String> ids);

  /// Moves permanently refused entries into durable quarantine: the row keeps
  /// its original payload, entity identity and timestamps, gains the server's
  /// rejection reason, and leaves the pending queue so it is never retried
  /// automatically and never pruned. [rejections] maps outbox id -> reason.
  Future<void> markQuarantined(Map<String, String> rejections);

  /// Quarantined entries, oldest first — the operator's recovery view.
  Future<List<SyncOutboxEntry>> quarantined({int limit = 200});

  /// Number of entries held in quarantine.
  Future<int> quarantinedCount();

  /// Operator action: returns quarantined entries to the pending queue so the
  /// next drain re-sends them (e.g. after the cause was fixed).
  Future<void> retryQuarantined(List<String> ids);

  /// Whether refused entry [id] can be thrown away, with the question to ask
  /// or the reason it cannot.
  Future<DiscardPreview> previewDiscard(String id);

  /// Throws refused entries away, taking back what they did. Owner only.
  Future<int> discardQuarantined(List<String> ids, {required String userId});

  /// Removes already-synced rows, returning how many were deleted. Only ever
  /// deletes rows with a non-null synced_at; quarantined rows are untouched.
  Future<int> pruneSynced();
}

/// What is waiting in the queue after a deferral (SYNC-06).
class SyncDeferralSummary {
  /// Queued entries the server deferred and that have not been applied yet.
  final int count;

  /// The most common server reason among them, or null when [count] is 0.
  final String? topReason;

  const SyncDeferralSummary({this.count = 0, this.topReason});

  static const SyncDeferralSummary none = SyncDeferralSummary();
}

/// The answer of [SyncOutboxRepository.previewDiscard].
class DiscardPreview {
  const DiscardPreview.allowed(this.message) : canDiscard = true;
  const DiscardPreview.refused(this.message) : canDiscard = false;

  final bool canDiscard;
  final String message;
}
