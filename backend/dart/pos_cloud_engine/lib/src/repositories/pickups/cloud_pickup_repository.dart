import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../api/cloud_api_client.dart';

/// Web/PWA [PickupRepository]. The tenant and actor come from the session, so
/// the userId arguments exist only for native parity and are never trusted by
/// pos-api.
class CloudPickupRepository implements PickupRepository {
  final CloudApiClient _api;

  CloudPickupRepository(this._api);

  static int _int(Object? value) => (value as num?)?.toInt() ?? 0;

  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) async {
    final json = await _api.call('list_waiting_pickups', {
      if (search != null && search.isNotEmpty) 'search': search,
    });
    final orders = json['orders'];
    if (orders is! List) return const [];
    return [
      for (final order in orders)
        WaitingPickupOrder(
          saleId: order['sale_id'] as String,
          receiptNumber: order['receipt_number'] as String,
          customerName: order['customer_name'] as String? ?? 'Walk-in customer',
          customerId: order['customer_id'] as String?,
          customerPhone: order['customer_phone'] as String?,
          saleStoreId: order['sale_store_id'] as String?,
          saleFromWarehouseStore: order['from_warehouse_store'] == true,
          saleDate: DateTime.parse(order['sale_date'] as String),
          waitingItemCount: _int(order['waiting_item_count']),
          loanMinorUnits: _int(order['loan_minor_units']),
          loanAvailableMinorUnits: _int(order['loan_available_minor_units']),
          lines: [
            for (final line in (order['lines'] as List? ?? const []))
              WaitingPickupLine(
                saleItemId: line['sale_item_id'] as String,
                productId: line['product_id'] as String?,
                productName: line['product_name'] as String,
                orderedMilliunits: _int(line['ordered_milliunits']),
                collectedMilliunits: _int(line['collected_milliunits']),
                cancelledMilliunits: _int(line['cancelled_milliunits']),
                waitingMilliunits: _int(line['waiting_milliunits']),
                atWarehouseMilliunits: _int(line['at_warehouse_milliunits']),
                unitFactorMilliunits: line['unit_factor_milliunits'] == null
                    ? null
                    : _int(line['unit_factor_milliunits']),
                stockUnit: line['stock_unit'] as String? ?? '',
                revenueMinorUnits: _int(line['revenue_minor_units']),
              ),
          ],
        ),
    ];
  }

  @override
  Future<List<WaitingPickupOrder>> listDone({String? search, DateTime? from}) async {
    final json = await _api.call('list_done_pickups', {
      if (search != null && search.isNotEmpty) 'search': search,
      if (from != null) 'from': from.toUtc().toIso8601String(),
    });
    final orders = json['orders'];
    if (orders is! List) return const [];
    return [
      for (final order in orders)
        WaitingPickupOrder(
          saleId: order['sale_id'] as String,
          receiptNumber: order['receipt_number'] as String,
          customerName: order['customer_name'] as String? ?? 'Walk-in customer',
          customerId: order['customer_id'] as String?,
          customerPhone: order['customer_phone'] as String?,
          saleStoreId: order['sale_store_id'] as String?,
          saleFromWarehouseStore: order['from_warehouse_store'] == true,
          saleDate: DateTime.parse(order['sale_date'] as String),
          waitingItemCount: 0,
          lines: [
            for (final line in (order['lines'] as List? ?? const []))
              WaitingPickupLine(
                saleItemId: line['sale_item_id'] as String,
                productName: line['product_name'] as String,
                orderedMilliunits: _int(line['ordered_milliunits']),
                collectedMilliunits: _int(line['collected_milliunits']),
                cancelledMilliunits: _int(line['cancelled_milliunits']),
                waitingMilliunits: _int(line['waiting_milliunits']),
                atWarehouseMilliunits: _int(line['at_warehouse_milliunits']),
                unitFactorMilliunits: line['unit_factor_milliunits'] == null
                    ? null
                    : _int(line['unit_factor_milliunits']),
                stockUnit: line['stock_unit'] as String? ?? '',
                revenueMinorUnits: _int(line['revenue_minor_units']),
              ),
          ],
        ),
    ];
  }

  @override
  Future<void> recordPickup({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String userId,
  }) async {
    await _api.call('record_pickup', {
      'sale_id': saleId,
      'lines': [
        for (final entry in quantitiesMilliunits.entries)
          {'sale_item_id': entry.key, 'quantity_milliunits': entry.value},
      ],
    });
  }

  @override
  Future<int> cancelRemainder({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required String refundMethod,
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
  }) async {
    final json = await _api.call('cancel_pickup_remainder', {
      'sale_id': saleId,
      'refund_method': refundMethod,
      if (refundMethod == 'BOTH') 'refund_cash_minor': refundCashMinor,
      'bank_name': ?bankName,
      'lines': [
        for (final entry in cancelMilliunits.entries)
          {'sale_item_id': entry.key, 'quantity_milliunits': entry.value},
      ],
    });
    return _int(json['refund_minor']);
  }

  @override
  Future<SwapResult> swap({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required Sale newSale,
    required String userId,
  }) async {
    final json = await _api.call('swap_collect_later', {
      'sale_id': saleId,
      'cancel_lines': [
        for (final entry in cancelMilliunits.entries)
          {'sale_item_id': entry.key, 'quantity_milliunits': entry.value},
      ],
      'new_sale': {
        'sale': newSale.toMap(),
        'items': newSale.items.map((item) => item.toMap()).toList(),
        'payments': newSale.payments.map((p) => p.toMap()).toList(),
      },
      // The replacement is collect-later, so its take-now quantities become
      // PICKUP rows inside the same server transaction — computed exactly
      // like CloudSaleRepository.saveSale's initial_pickups.
      'initial_pickups': [
        for (final item in newSale.items)
          if ((item.takeNowBillingMilliunits ??
                      item.billingQuantityMilliunits ??
                      0) >
                  0)
            {
              'sale_item_id': item.id,
              'quantity_milliunits': CollectLaterMath.takeNowMilliunits(
                takeNowBillingMilliunits: item.takeNowBillingMilliunits ??
                    item.billingQuantityMilliunits ??
                    0,
                unitFactorMilliunits: item.unitFactorMilliunits,
              ),
            },
      ],
    });
    return SwapResult(
      refundMinor: _int(json['refund_minor']),
      newSaleId: json['new_sale_id'] as String,
      newReceiptNumber: json['new_receipt_number'] as String,
    );
  }

  @override
  Future<List<PickupWarehouseStore>> listWarehouseStores() async {
    final json = await _api.call('list_warehouse_stores', const {});
    final stores = json['stores'];
    if (stores is! List) return const [];
    return [
      for (final store in stores)
        PickupWarehouseStore(
          id: store['id'] as String,
          name: store['name'] as String,
        ),
    ];
  }

  @override
  Future<void> sendToWarehouse({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String warehouseStoreId,
    required String userId,
  }) async {
    await _api.call('send_pickup_to_warehouse', {
      'sale_id': saleId,
      'warehouse_store_id': warehouseStoreId,
      'lines': [
        for (final entry in quantitiesMilliunits.entries)
          {'sale_item_id': entry.key, 'quantity_milliunits': entry.value},
      ],
    });
  }

  @override
  Future<List<PickupRefund>> listRefunds({
    required DateTime from,
    required DateTime to,
  }) async {
    final json = await _api.call('list_pickup_refunds', {
      'from': from.toUtc().toIso8601String(),
      'to': to.toUtc().toIso8601String(),
    });
    final refunds = json['refunds'];
    if (refunds is! List) return const [];
    return [
      for (final r in refunds)
        PickupRefund(
          id: r['id'] as String,
          saleId: r['sale_id'] as String,
          receiptNumber: r['receipt_number'] as String? ?? '',
          customerName: r['customer_name'] as String? ?? 'Walk-in customer',
          customerId: r['customer_id'] as String?,
          saleDate: DateTime.parse(r['sale_date'] as String),
          createdAt: DateTime.parse(r['created_at'] as String),
          createdBy: r['created_by'] as String? ?? '',
          actorName: r['actor_name'] as String?,
          note: r['note'] as String?,
          refundMinorUnits: _int(r['refund_minor_units']),
          parts: [
            for (final p in (r['parts'] as List? ?? const []))
              PickupRefundPart(
                method: p['method'] as String? ?? 'CASH',
                bankName: p['bank_name'] as String?,
                amountMinorUnits: _int(p['amount_minor_units']),
              ),
          ],
          lines: [
            for (final l in (r['lines'] as List? ?? const []))
              PickupRefundLine(
                saleItemId: l['sale_item_id'] as String? ?? '',
                productName: l['product_name'] as String? ?? '',
                stockUnit: l['stock_unit'] as String? ?? '',
                quantityMilliunits: _int(l['quantity_milliunits']),
                amountMinorUnits: _int(l['amount_minor_units']),
              ),
          ],
        ),
    ];
  }

  @override
  Future<List<PickupRefund>> listFakturRefunds({
    required DateTime from,
    required DateTime to,
    String? orderId,
  }) async {
    final json = await _api.call('list_faktur_refunds', {
      if (orderId != null) 'order_id': orderId,
      'from': from.toUtc().toIso8601String(),
      'to': to.toUtc().toIso8601String(),
    });
    final refunds = json['refunds'];
    if (refunds is! List) return const [];
    return [
      for (final r in refunds)
        PickupRefund(
          id: r['id'] as String,
          saleId: r['sale_id'] as String,
          receiptNumber: r['receipt_number'] as String? ?? '',
          customerName: r['customer_name'] as String? ?? 'Walk-in customer',
          customerId: r['customer_id'] as String?,
          saleDate: DateTime.parse(r['sale_date'] as String),
          createdAt: DateTime.parse(r['created_at'] as String),
          createdBy: r['created_by'] as String? ?? '',
          actorName: r['actor_name'] as String?,
          note: r['note'] as String?,
          refundMinorUnits: _int(r['refund_minor_units']),
          parts: [
            for (final p in (r['parts'] as List? ?? const []))
              PickupRefundPart(
                method: p['method'] as String? ?? 'CASH',
                bankName: p['bank_name'] as String?,
                amountMinorUnits: _int(p['amount_minor_units']),
              ),
          ],
          lines: [
            for (final l in (r['lines'] as List? ?? const []))
              PickupRefundLine(
                saleItemId: l['sale_item_id'] as String? ?? '',
                productName: l['product_name'] as String? ?? '',
                stockUnit: l['stock_unit'] as String? ?? '',
                quantityMilliunits: _int(l['quantity_milliunits']),
                amountMinorUnits: _int(l['amount_minor_units']),
              ),
          ],
          isFaktur: true,
        ),
    ];
  }

  @override
  Future<List<PickupHistoryRow>> listHistory({required String saleId}) async {
    final json = await _api.call('pickup_history', {'sale_id': saleId});
    final rows = json['rows'];
    if (rows is! List) return const [];
    return [
      for (final row in rows)
        PickupHistoryRow(
          id: row['id'] as String,
          saleItemId: row['sale_item_id'] as String? ?? '',
          kind: row['kind'] as String,
          quantityMilliunits: _int(row['quantity_milliunits']),
          refundMinorUnits: _int(row['refund_minor_units']),
          refundMethod: row['refund_method'] as String?,
          bankName: row['bank_name'] as String?,
          createdBy: row['created_by'] as String,
          actorName: row['actor_name'] as String?,
          createdAt: DateTime.parse(row['created_at'] as String),
          note: row['note'] as String?,
        ),
    ];
  }

  @override
  Future<void> undoPickup({
    required String saleId,
    required String saleItemId,
    required int quantityMilliunits,
    required String userId,
  }) async {
    await _api.call('undo_pickup', {
      'sale_id': saleId,
      'sale_item_id': saleItemId,
      'quantity_milliunits': quantityMilliunits,
    });
  }
}
