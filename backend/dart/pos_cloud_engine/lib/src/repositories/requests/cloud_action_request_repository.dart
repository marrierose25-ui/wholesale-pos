import 'package:pos_contracts/pos_contracts.dart';
import 'package:uuid/uuid.dart';

import '../../api/cloud_api_client.dart';

class CloudActionRequestRepository implements ActionRequestRepository {
  final CloudApiClient _api;
  CloudActionRequestRepository(this._api);

  @override
  Future<void> ask({
    required String action,
    required String targetId,
    required Map<String, Object?> wanted,
    required String line,
    required String userId,
  }) async {
    await _api.call('ask_request', {
      'id': const Uuid().v4(),
      'request_action': action,
      'target_id': targetId,
      'wanted': wanted,
    });
  }

  @override
  Future<List<ActionRequest>> list(String userId) async {
    final res = await _api.call('list_requests', {});
    return [
      for (final r in res['requests'] as List? ?? const [])
        ActionRequest.fromRow((r as Map).cast<String, Object?>()),
    ];
  }

  @override
  Future<void> takeBack(String id, String userId) =>
      _api.call('take_back_request', {'id': id}).then((_) {});

  @override
  Future<void> decide(
    String id, {
    required bool yes,
    String? note,
    required String userId,
  }) => _api
      .call('decide_request', {'id': id, 'yes': yes, 'note': ?note})
      .then((_) {});
}
