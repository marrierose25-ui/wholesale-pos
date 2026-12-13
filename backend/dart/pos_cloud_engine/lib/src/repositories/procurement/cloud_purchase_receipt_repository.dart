import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';
import '../../mapping/procurement_json.dart';

/// Cloud [PurchaseReceiptRepository] for the browser build. pos-api's
/// `post_purchase_receipt` builds the same receipt aggregate a native till
/// pushes and posts it through `pos_apply_purchase_receipt`, so stock moves
/// through the one server ledger writer. Without an explicit receipt id the
/// server derives the native idempotency key, so a retried post returns the
/// first receipt instead of receiving twice.
class CloudPurchaseReceiptRepository implements PurchaseReceiptRepository {
  CloudPurchaseReceiptRepository(this._api);

  final CloudApiClient _api;

  @override
  Future<PurchaseReceipt> postReceipt({
    required String orderId,
    required String storeId,
    required List<ReceiptLineInput> lines,
    String? destinationOverrideReason,
    String? notes,
    String? receiptId,
    required String userId,
  }) async {
    if (lines.isEmpty) throw Exception('A receipt needs at least one line.');
    final res = await _api.call('post_purchase_receipt', {
      'order_id': orderId,
      'store_id': storeId,
      'lines': [
        for (final l in lines)
          {
            'order_line_id': l.orderLineId,
            'quantity_milliunits': l.quantityMilliunits,
          },
      ],
      'destination_override_reason': ?destinationOverrideReason,
      'notes': ?notes,
      'receipt_id': ?receiptId,
    });
    return receiptFrom(res['receipt']);
  }

  @override
  Future<List<PurchaseReceipt>> getReceiptsForOrder(String orderId) async {
    final res = await _api.call('list_purchase_receipts', {
      'order_id': orderId,
      'limit': 500,
    });
    return [for (final r in rows(res['receipts'])) receiptFrom(r)];
  }

  @override
  Future<List<PurchaseReceipt>> getReceipts({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async {
    final res = await _api.call('list_purchase_receipts', {
      'store_id': ?storeId,
      'limit': limit,
      'offset': offset,
    });
    return [for (final r in rows(res['receipts'])) receiptFrom(r)];
  }

  @override
  Future<List<PurchaseReceiptLine>> getReceiptLines(String receiptId) async {
    final res = await _api.call('list_purchase_receipts', {
      'id': receiptId,
      'limit': 1,
    });
    final list = rows(res['receipts']);
    return list.isEmpty ? const [] : receiptFrom(list.first).lines;
  }
}
