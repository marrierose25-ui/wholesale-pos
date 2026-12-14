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
}
