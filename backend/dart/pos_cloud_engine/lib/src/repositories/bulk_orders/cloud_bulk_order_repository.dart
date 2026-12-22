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

  static PosCustomer _posCustomer(Map<String, dynamic> row) => PosCustomer(
        id: row['id'] as String,
        name: row['name'] as String,
        phone: row['phone'] as String?,
        notes: row['notes'] as String?,
        customerNo: (row['customer_no'] as num?)?.toInt(),
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: row['updated_at'] == null
            ? null
            : DateTime.parse(row['updated_at'] as String),
        deletedAt: row['deleted_at'] == null
            ? null
            : DateTime.parse(row['deleted_at'] as String),
      );

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async {
    final json = await _api.call('list_bulk_customers');
    final rows = json['customers'];
    if (rows is! List) return const [];
    return [
      for (final row in rows.whereType<Map>())
        BulkCustomer(
          customer: _posCustomer(Map<String, dynamic>.from(row)),
          cityId: row['city_id'] as String?,
          openOrders: _int(row['open_orders']),
          owed: _int(row['owed']),
        ),
    ];
  }

  static FakturCity _city(Map<String, dynamic> row) => FakturCity(
        id: row['id'] as String,
        name: row['name'] as String,
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
        deletedAt: row['deleted_at'] == null
            ? null
            : DateTime.parse(row['deleted_at'] as String),
      );

  @override
  Future<List<FakturCity>> listCities() async {
    final json = await _api.call('list_faktur_cities');
    final rows = json['cities'];
    if (rows is! List) return const [];
    return [for (final row in rows.whereType<Map>()) _city(Map<String, dynamic>.from(row))];
  }

  @override
  Future<FakturCity> saveCity({
    String? id,
    required String name,
    required String userId,
  }) async {
    final json = await _api.call('save_faktur_city', {
      if (id != null) 'id': id,
      'name': name,
    });
    return _city(Map<String, dynamic>.from(json['city'] as Map? ?? json));
  }

  @override
  Future<void> deleteCity(String cityId, {required String userId}) =>
      _api.call('delete_faktur_city', {'city_id': cityId}).then((_) {});

  @override
  Future<void> moveBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) => _api.call('move_bulk_customer', {
        'customer_id': customerId,
        'city_id': cityId,
      }).then((_) {});

  @override
  Future<void> addBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) => _api
      .call('save_bulk_customer', {
        'customer_id': customerId,
        'city_id': cityId,
      })
      .then((_) {});

  @override
  Future<void> removeBulkCustomer(
    String customerId, {
    required String userId,
  }) => _api
      .call('remove_bulk_customer', {'customer_id': customerId})
      .then((_) {});

  @override
  Future<Map<String, int>> customerPrices(String customerId) async {
    final json = await _api.call('list_bulk_customers');
    final rows = json['customers'];
    if (rows is! List) return const {};
    for (final row in rows.whereType<Map>()) {
      if (row['id'] != customerId) continue;
      final prices = row['prices'];
      if (prices is! Map) return const {};
      return {
        for (final entry in prices.entries)
          entry.key.toString(): (entry.value as num?)?.toInt() ?? 0,
      };
    }
    return const {};
  }

  @override
  Future<void> saveCustomerPrices(
    String customerId,
    Map<String, int> pricesByProduct, {
    required String userId,
  }) => _api.call('save_bulk_customer_prices', {
        'customer_id': customerId,
        'prices': pricesByProduct,
      }).then((_) {});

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
  Future<String> payFaktur({
    required String customerId,
    String? upToOrderId,
    required int cashMinor,
    required int bankMinor,
    required bool full,
    required String userId,
  }) async {
    final json = await _api.call('faktur_pay', {
      'pos_customer_id': customerId,
      if (upToOrderId != null) 'up_to_order_id': upToOrderId,
      'cash_minor': cashMinor,
      'bank_minor': bankMinor,
      'full': full,
    });
    return json['group_id'] as String;
  }

  @override
  Future<void> leaveForPickup({
    required String orderId,
    List<String>? lineIds,
    required String userId,
  }) async {
    await _api.call('bulk_order_leave_for_pickup', {
      'order_id': orderId,
      if (lineIds != null) 'line_ids': lineIds,
    });
  }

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
