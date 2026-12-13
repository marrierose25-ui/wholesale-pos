import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';

import '../../api/cloud_api_client.dart';
import '../../mapping/procurement_json.dart';

/// Cloud [PurchaseOrderRepository] for the browser build. pos-api's order
/// actions call `pos_web_save_purchase_order` /
/// `pos_web_transition_purchase_order`, which hold the native rules (draft
/// only edits, one line per product, no orders for archived suppliers).
class CloudPurchaseOrderRepository implements PurchaseOrderRepository {
  CloudPurchaseOrderRepository(this._api);

  final CloudApiClient _api;

  static const _statusText = {
    PurchaseOrderStatus.draft: 'DRAFT',
    PurchaseOrderStatus.ordered: 'ORDERED',
    PurchaseOrderStatus.partiallyReceived: 'PARTIALLY_RECEIVED',
    PurchaseOrderStatus.fullyReceived: 'FULLY_RECEIVED',
    PurchaseOrderStatus.cancelled: 'CANCELLED',
  };

  static List<Map<String, dynamic>> _lines(
    List<PurchaseOrderLineInput> lines,
  ) =>
      [
        for (final l in lines)
          {
            'product_id': l.productId,
            'ordered_milliunits': l.orderedMilliunits,
            'unit_cost_minor_units': l.unitCostMinorUnits,
            'description': ?l.description,
          },
      ];

  @override
  Future<List<PurchaseOrder>> getOrders({
    String? supplierId,
    PurchaseOrderStatus? status,
    int limit = 200,
    int offset = 0,
  }) async {
    final res = await _api.call('list_purchase_orders', {
      'supplier_id': ?supplierId,
      if (status != null) 'status': _statusText[status],
      'limit': limit,
      'offset': offset,
    });
    return [for (final r in rows(res['orders'])) orderFrom(r)];
  }

  @override
  Future<PurchaseOrder> getOrder(String id) async {
    final res = await _api.call('get_purchase_order', {'id': id});
    return orderFrom(res['order']);
  }

  @override
  Future<PurchaseOrder> createOrder({
    required String supplierId,
    required String storeId,
    required List<PurchaseOrderLineInput> lines,
    String? notes,
    required String userId,
  }) async {
    if (lines.isEmpty) {
      throw Exception('A purchase order needs at least one line.');
    }
    final res = await _api.call('save_purchase_order', {
      'supplier_id': supplierId,
      'store_id': storeId,
      'notes': ?notes,
      'lines': _lines(lines),
    });
    return orderFrom(res['order']);
  }

  @override
  Future<PurchaseOrder> updateDraftOrder({
    required String id,
    String? supplierId,
    String? storeId,
    List<PurchaseOrderLineInput>? lines,
    String? notes,
    required String userId,
  }) async {
    if (lines != null && lines.isEmpty) {
      throw Exception('A purchase order needs at least one line.');
    }
    final res = await _api.call('save_purchase_order', {
      'id': id,
      'supplier_id': ?supplierId,
      'store_id': ?storeId,
      'notes': ?notes,
      if (lines != null) 'lines': _lines(lines),
    });
    return orderFrom(res['order']);
  }

  @override
  Future<PurchaseOrder> submitOrder({
    required String id,
    required String userId,
  }) async {
    final res = await _api.call('submit_purchase_order', {'id': id});
    return orderFrom(res['order']);
  }

  @override
  Future<PurchaseOrder> cancelOrder({
    required String id,
    String? reason,
    required String userId,
  }) async {
    final res = await _api.call('cancel_purchase_order', {
      'id': id,
      'reason': ?reason,
    });
    return orderFrom(res['order']);
  }
}
