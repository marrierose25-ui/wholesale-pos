import 'dart:convert';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:uuid/uuid.dart';

import '../../api/cloud_api_client.dart';
import '../../mapping/procurement_json.dart';

/// Cloud [DirectPurchaseRepository] for the browser build. pos-api's
/// `create_direct_purchase` builds the native aggregate and posts it through
/// `pos_apply_direct_purchase`. The purchase id is chosen here before the
/// call, so a retry after a lost response returns the stored purchase and
/// never posts stock twice. The browser keeps no local intent log, so there
/// is nothing to recover or discard.
class CloudDirectPurchaseRepository implements DirectPurchaseRepository {
  CloudDirectPurchaseRepository(this._api);

  final CloudApiClient _api;

  static const _uuid = Uuid();

  @override
  Future<DirectPurchase> createPurchase({
    required String storeId,
    required String paymentMethod,
    required List<DirectPurchaseLineInput> lines,
    String? notes,
    String? purchaseId,
    required String userId,
  }) async {
    if (lines.isEmpty) throw Exception('A purchase needs at least one line.');
    final res = await _api.call('create_direct_purchase', {
      'purchase_id': purchaseId ?? _uuid.v4(),
      'store_id': storeId,
      'payment_method': paymentMethod,
      'notes': ?notes,
      'lines': [for (final l in lines) l.toJson()],
    });
    return purchaseFrom(res['purchase']);
  }

  @override
  Future<DirectPurchaseRecovery> recoverPendingPurchases() async =>
      const DirectPurchaseRecovery();

  @override
  Future<void> discardPendingPurchase(String purchaseId) async {}

  @override
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async {
    final res = await _api.call('list_direct_purchases', {
      'store_id': ?storeId,
      'limit': limit,
      'offset': offset,
    });
    return [for (final r in rows(res['purchases'])) purchaseFrom(r)];
  }

  @override
  Future<DirectPurchase?> getPurchase(String id) async {
    final res = await _api.call('get_direct_purchase', {'id': id});
    final raw = res['purchase'];
    return raw == null ? null : purchaseFrom(raw);
  }

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(String purchaseId) async =>
      (await getPurchase(purchaseId))?.lines ?? const [];

  @override
  Future<int?> lastUnitCostPerSmallestUnitMm(String productId) async {
    final res = await _api.call('last_purchase_cost', {
      'product_id': productId,
    });
    final raw = res['cost_mm'];
    return raw == null ? null : (raw as num).toInt();
  }

  @override
  Future<DirectPurchase> editPurchase({
    required String purchaseId,
    required List<DirectPurchaseLineInput> lines,
    String? storeId,
    String? notes,
    required int expectedEditCount,
    required String userId,
  }) async {
    if (lines.isEmpty) throw Exception('A purchase needs at least one line.');
    // The revision id is generated HERE (device-side) and is the server's
    // idempotent-replay key: a retry after a lost response replays the same
    // revision instead of applying the edit twice.
    final revisionId = _uuid.v4();
    await _api.call('edit_purchase', {
      'revision_id': revisionId,
      'purchase_id': purchaseId,
      'revision_no': expectedEditCount + 1,
      'store_id': ?storeId,
      'notes': ?notes,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'lines': [for (final l in lines) l.toJson()],
    });
    // The core committed everything in one transaction; re-read the
    // purchase so the caller gets the post-edit aggregate.
    final updated = await getPurchase(purchaseId);
    if (updated == null) throw Exception('Purchase not found.');
    return updated;
  }

  @override
  Future<List<PurchaseRevision>> getPurchaseRevisions(
    String purchaseId,
  ) async {
    final res = await _api.call('list_purchase_revisions', {
      'purchase_id': purchaseId,
    });
    final revisions = res['revisions'];
    if (revisions is! List) return const [];
    return [
      for (final r in revisions)
        PurchaseRevision(
          id: r['id'] as String,
          purchaseId: r['purchase_id'] as String,
          revisionNo: (r['revision_no'] as num).toInt(),
          oldLinesJson: jsonEncode(r['old_lines_json'] ?? []),
          newLinesJson: jsonEncode(r['new_lines_json'] ?? []),
          oldStoreId: r['old_store_id'] as String?,
          newStoreId: r['new_store_id'] as String?,
          editedBy: r['edited_by'] as String,
          createdAt: DateTime.parse(r['created_at'] as String),
        ),
    ];
  }

  @override
  Future<PurchaseVoidCheck> purchaseVoidCheck(String purchaseId) async {
    final res = await _api.call('purchase_void_check', {
      'purchase_id': purchaseId,
    });
    return PurchaseVoidCheck.fromMap(
      Map<String, dynamic>.from(res['check'] as Map),
    );
  }

  @override
  Future<void> requestPurchaseVoid(
    String purchaseId, {
    required String reason,
    required String userId,
  }) => _api.call('request_purchase_void', {
    'purchase_id': purchaseId,
    'request_id': _uuid.v4(),
    'reason': reason,
  });

  @override
  Future<void> voidPurchase(
    String purchaseId, {
    required String reason,
    required String userId,
  }) => _api.call('void_purchase', {
    'purchase_id': purchaseId,
    'reason': reason,
  });

  @override
  Future<void> approvePurchaseVoid(
    String requestId, {
    required String userId,
  }) => _api.call('approve_purchase_void', {'request_id': requestId});

  @override
  Future<void> rejectPurchaseVoid(
    String requestId, {
    required String userId,
  }) => _api.call('reject_purchase_void', {'request_id': requestId});

  @override
  Future<List<DirectPurchase>> pendingPurchaseVoids() async {
    final res = await _api.call('list_direct_purchases', {
      'void_pending': true,
      'limit': 200,
    });
    return [for (final r in rows(res['purchases'])) purchaseFrom(r)];
  }
}
