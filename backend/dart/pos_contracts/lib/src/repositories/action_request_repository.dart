/// Something a person asked for that waits until somebody else says yes.
class ActionRequest {
  final String id;
  final String action;
  final String targetId;
  final String line;
  final String askedBy;
  final String? askedByName;
  final DateTime askedAt;
  final String status;
  final String? decidedByName;
  final String? note;

  const ActionRequest({
    required this.id,
    required this.action,
    required this.targetId,
    required this.line,
    required this.askedBy,
    this.askedByName,
    required this.askedAt,
    required this.status,
    this.decidedByName,
    this.note,
  });

  bool get open => status == 'PENDING' || status == 'APPROVING';

  factory ActionRequest.fromRow(Map<String, Object?> row) => ActionRequest(
    id: row['id'] as String,
    action: row['action'] as String,
    targetId: row['target_id'] as String,
    line: row['line'] as String? ?? '',
    askedBy: row['asked_by'] as String,
    askedByName: row['asked_by_name'] as String?,
    askedAt: DateTime.parse(row['asked_at'] as String).toLocal(),
    status: row['status'] as String,
    decidedByName: row['decided_by_name'] as String?,
    note: row['note'] as String?,
  );
}

/// What `action_requests.target_type` says for each action that can be asked.
const Map<String, String> kRequestTargets = {
  'sale_lower': 'sale',
  'sale_return': 'sale',
  'pickup_refund': 'sale',
  'stock_lower': 'product',
  'purchase_lower': 'purchase',
};

abstract interface class ActionRequestRepository {
  /// Changes nothing but the request. Works without internet. [wanted] is the
  /// body of the `pos-api` action; [line] is shown until the server's arrives.
  Future<void> ask({
    required String action,
    required String targetId,
    required Map<String, Object?> wanted,
    required String line,
    required String userId,
  });

  /// One's own requests, and the open ones for whoever may answer. Newest first.
  Future<List<ActionRequest>> list(String userId);

  Future<void> takeBack(String id, String userId);

  /// Needs internet: only the server carries a request out.
  Future<void> decide(
    String id, {
    required bool yes,
    String? note,
    required String userId,
  });
}
