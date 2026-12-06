import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

Never _unsupported() => throw UnsupportedError(
      'Procurement writes sync through the offline outbox; '
      'direct cloud access is not supported.',
    );

/// Cloud [PurchaseOrderRepository] — same offline-first rule.
class CloudPurchaseOrderRepository implements PurchaseOrderRepository {
  CloudPurchaseOrderRepository(CloudApiClient api);
  @override
  Future<List<PurchaseOrder>> getOrders({
    String? supplierId,
    PurchaseOrderStatus? status,
    int limit = 200,
    int offset = 0,
  }) => _unsupported();
  @override
  Future<PurchaseOrder> getOrder(String id) => _unsupported();
  @override
  Future<PurchaseOrder> createOrder({required String supplierId, required String storeId, required List<PurchaseOrderLineInput> lines, String? notes, required String userId}) => _unsupported();
  @override
  Future<PurchaseOrder> updateDraftOrder({required String id, String? supplierId, String? storeId, List<PurchaseOrderLineInput>? lines, String? notes, required String userId}) => _unsupported();
  @override
  Future<PurchaseOrder> submitOrder({required String id, required String userId}) => _unsupported();
  @override
  Future<PurchaseOrder> cancelOrder({required String id, String? reason, required String userId}) => _unsupported();
}
