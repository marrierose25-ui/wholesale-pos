import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

Never _unsupported() => throw UnsupportedError(
      'Procurement writes sync through the offline outbox; '
      'direct cloud access is not supported.',
    );

/// Cloud [SupplierRepository] — unsupported until a pos-api action exists;
/// writes flow through the sync outbox like every other entity.
class CloudSupplierRepository implements SupplierRepository {
  CloudSupplierRepository(CloudApiClient api);
  @override
  Future<List<Supplier>> getSuppliers({String? query, bool includeArchived = true}) => _unsupported();
  @override
  Future<Supplier> getSupplier(String id) => _unsupported();
  @override
  Future<Supplier> createSupplier({required String name, String? contactPerson, String? phone, String? email, String? address, String? notes, required String userId}) => _unsupported();
  @override
  Future<Supplier> updateSupplier({required String id, String? name, String? contactPerson, String? phone, String? email, String? address, String? notes, required String userId}) => _unsupported();
  @override
  Future<void> archiveSupplier({required String id, required String userId}) => _unsupported();
  @override
  Future<void> unarchiveSupplier({required String id, required String userId}) => _unsupported();
}

/// Cloud [PurchaseOrderRepository] — same offline-first rule.
class CloudPurchaseOrderRepository implements PurchaseOrderRepository {
  CloudPurchaseOrderRepository(CloudApiClient api);
  @override
  Future<List<PurchaseOrder>> getOrders({String? supplierId, PurchaseOrderStatus? status, int limit = 200}) => _unsupported();
  @override
  Future<PurchaseOrder> getOrder(String id) => _unsupported();
  @override
  Future<PurchaseOrder> createOrder({required String supplierId, required String storeId, required List<PurchaseOrderLineInput> lines, String? notes, required String userId}) => _unsupported();
  @override
  Future<PurchaseOrder> updateDraftOrder({required String id, String? supplierId, String? storeId, List<PurchaseOrderLineInput>? lines, String? notes, required String userId}) => _unsupported();
  @override
  Future<PurchaseOrder> submitOrder({required String id, required String userId}) => _unsupported();
  @override
  Future<PurchaseOrder> cancelOrder({required String id, required String userId}) => _unsupported();
}

/// Cloud [PurchaseReceiptRepository] — receipts post through the outbox
/// aggregate; no direct cloud path exists.
class CloudPurchaseReceiptRepository implements PurchaseReceiptRepository {
  CloudPurchaseReceiptRepository(CloudApiClient api);
  @override
  Future<PurchaseReceipt> postReceipt({required String orderId, required String storeId, required List<ReceiptLineInput> lines, String? destinationOverrideReason, String? notes, String? receiptId, required String userId}) => _unsupported();
  @override
  Future<List<PurchaseReceipt>> getReceiptsForOrder(String orderId) => _unsupported();
  @override
  Future<List<PurchaseReceipt>> getReceipts({String? storeId, int limit = 200}) => _unsupported();
  @override
  Future<List<PurchaseReceiptLine>> getReceiptLines(String receiptId) => _unsupported();
}
