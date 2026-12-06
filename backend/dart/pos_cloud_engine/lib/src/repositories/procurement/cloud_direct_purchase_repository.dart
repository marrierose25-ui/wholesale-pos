import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

Never _unsupported() => throw UnsupportedError(
      'Direct purchase writes sync through the offline outbox; '
      'direct cloud access is not supported.',
    );

/// Cloud [DirectPurchaseRepository] — direct purchases post through the
/// outbox aggregate; no direct cloud path exists.
class CloudDirectPurchaseRepository implements DirectPurchaseRepository {
  CloudDirectPurchaseRepository(CloudApiClient api);
  @override
  Future<DirectPurchase> createPurchase({
    required String storeId,
    required String paymentMethod,
    required List<DirectPurchaseLineInput> lines,
    String? notes,
    String? purchaseId,
    required String userId,
  }) =>
      _unsupported();
  @override
  Future<DirectPurchaseRecovery> recoverPendingPurchases() => _unsupported();
  @override
  Future<void> discardPendingPurchase(String purchaseId) => _unsupported();
  @override
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) =>
      _unsupported();
  @override
  Future<DirectPurchase?> getPurchase(String id) => _unsupported();
  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(
    String purchaseId,
  ) =>
      _unsupported();
}
