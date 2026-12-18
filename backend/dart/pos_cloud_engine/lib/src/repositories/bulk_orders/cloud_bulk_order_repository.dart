import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../../api/cloud_api_client.dart';

/// Web/PWA [BulkOrderRepository]. The tenant and actor come from the
/// session, so the userId arguments exist only for native parity and are
/// never trusted by pos-api; every rule is re-checked in SQL.
class CloudBulkOrderRepository implements BulkOrderRepository {
  final CloudApiClient _api;

  CloudBulkOrderRepository(this._api);

  static int _int(Object? value) => (value as num?)?.toInt() ?? 0;

  static BulkOrder _order(Map<String, dynamic> json) {
    final order = BulkOrder.fromMap(
      Map<String, dynamic>.from(json['bulk_order'] as Map? ?? json),
    );
    final lines = json['lines'];
    final takes = json['takes'];
    final payments = json['payments'];
    return BulkOrder(
      id: order.id,
      orderNo: order.orderNo,
      customerId: order.customerId,
      storeId: order.storeId,
      status: order.status,
      note: order.note,
      createdBy: order.createdBy,
      createdAt: order.createdAt,
      updatedAt: order.updatedAt,
      checkedAt: order.checkedAt,
      checkedBy: order.checkedBy,
      paidStepAt: order.paidStepAt,
      paidStepBy: order.paidStepBy,
      releasedAt: order.releasedAt,
      releasedBy: order.releasedBy,
      cancelledAt: order.cancelledAt,
      cancelledBy: order.cancelledBy,
      customerName: json['customer_name'] as String?,
      lines: [
        for (final line in (lines as List? ?? const []))
          BulkOrderLine.fromMap(Map<String, dynamic>.from(line as Map)),
      ],
      takes: [
        for (final take in (takes as List? ?? const []))
          BulkOrderTake.fromMap(Map<String, dynamic>.from(take as Map)),
      ],
      payments: [
        for (final payment in (payments as List? ?? const []))
          BulkOrderPayment.fromMap(Map<String, dynamic>.from(payment as Map)),
      ],
    );
  }

  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async {
    final json = await _api.call('list_bulk_orders', {
      if (status != null && status.isNotEmpty) 'status': status,
      if (search != null && search.isNotEmpty) 'search': search,
    });
    final orders = json['orders'];
    if (orders is! List) return const [];
    return [
      for (final order in orders)
        _order(Map<String, dynamic>.from(order as Map)),
    ];
  }

  @override
  Future<BulkOrder> get(String id) async {
    final json = await _api.call('get_bulk_order', {'order_id': id});
    return _order(Map<String, dynamic>.from(json['order'] as Map? ?? json));
  }

  @override
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
  }) async {
    await _api.call('save_bulk_order', {
      'bulk_order': order.toMap(),
      'lines': [for (final line in order.lines) line.toMap()],
      if (refundMethod != null) 'refund_method': refundMethod,
    });
  }

  @override
  Future<void> check(String orderId, {required String userId}) =>
      _api.call('check_bulk_order', {'order_id': orderId}).then((_) {});

  @override
  Future<void> uncheck(String orderId, {required String userId}) =>
      _api.call('uncheck_bulk_order', {'order_id': orderId}).then((_) {});

  @override
  Future<void> release(String orderId, {required String userId}) =>
      _api.call('release_bulk_order', {'order_id': orderId}).then((_) {});

  @override
  Future<void> unrelease(String orderId, {required String userId}) =>
      _api.call('unrelease_bulk_order', {'order_id': orderId}).then((_) {});

  @override
  Future<void> take({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) async {
    await _api.call('take_bulk_order_line', {
      'line_id': lineId,
      'quantity_milliunits': quantityMilliunits,
    });
  }

  @override
  Future<void> untake({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) async {
    await _api.call('untake_bulk_order_line', {
      'line_id': lineId,
      'quantity_milliunits': quantityMilliunits,
    });
  }

  @override
  Future<void> pay({
    required String orderId,
    required int cashMinorUnits,
    required int bankMinorUnits,
    required String userId,
  }) async {
    await _api.call('pay_bulk_order', {
      'order_id': orderId,
      'cash_minor_units': cashMinorUnits,
      'bank_minor_units': bankMinorUnits,
    });
  }

  @override
  Future<void> markPaidStep(String orderId, {required String userId}) => _api
      .call('mark_bulk_order_paid_step', {'order_id': orderId})
      .then((_) {});

  @override
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    required String userId,
  }) async {
    await _api.call('cancel_bulk_order_lines', {
      'order_id': orderId,
      if (quantitiesMilliunits != null)
        'lines': [
          for (final entry in quantitiesMilliunits.entries)
            {'line_id': entry.key, 'quantity_milliunits': entry.value},
        ],
      if (refundMethod != null) 'refund_method': refundMethod,
    });
  }

  @override
  Future<BulkOrderReport> report({
    required DateTime from,
    required DateTime to,
  }) async {
    final json = await _api.call('bulk_orders_report', {
      'period_start': from.toIso8601String(),
      'period_end': to.toIso8601String(),
    });
    final orders = json['orders'];
    return BulkOrderReport(
      orderCount: _int(json['order_count']),
      itemsTotalMinorUnits: _int(json['items_total_minor_units']),
      workersPaidMinorUnits: _int(json['workers_paid_minor_units']),
      unpaidBalanceMinorUnits: _int(json['unpaid_balance_minor_units']),
      rows: [
        for (final row in (orders as List? ?? const []))
          BulkOrderReportRow(
            order: _order(Map<String, dynamic>.from(row as Map)),
            itemsTotalMinorUnits: _int(row['items_total_minor_units']),
            workersTotalMinorUnits: _int(row['workers_total_minor_units']),
            paidMinorUnits: _int(row['paid_minor_units']),
            balanceMinorUnits: _int(row['balance_minor_units']),
          ),
      ],
    );
  }
}
