import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';

Never _unsupported() => throw UnsupportedError(
      'Procurement writes sync through the offline outbox; '
      'direct cloud access is not supported.',
    );

/// Cloud [PurchaseReceiptRepository] — receipts post through the outbox
/// aggregate; no direct cloud path exists.
class CloudPurchaseReceiptRepository implements PurchaseReceiptRepository {
  CloudPurchaseReceiptRepository(CloudApiClient api);
  @override
  Future<PurchaseReceipt> postReceipt({required String orderId, required String storeId, required List<ReceiptLineInput> lines, String? destinationOverrideReason, String? notes, String? receiptId, required String userId}) => _unsupported();
  @override
  Future<List<PurchaseReceipt>> getReceiptsForOrder(String orderId) => _unsupported();
  @override
  Future<List<PurchaseReceipt>> getReceipts({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) => _unsupported();
  @override
  Future<List<PurchaseReceiptLine>> getReceiptLines(String receiptId) => _unsupported();
}
