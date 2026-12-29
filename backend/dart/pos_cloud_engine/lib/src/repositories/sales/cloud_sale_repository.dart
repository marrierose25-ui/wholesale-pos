import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/sales.dart';

import '../../api/cloud_api_client.dart';
import '../reporting/cloud_reporting_repository.dart';

/// Web/PWA [SaleRepository] over the `pos-api` Edge Function.
///
/// [Sale] has no `fromMap` (the local row and its items are stitched by the
/// SQLite repository), so this class hand-builds the aggregate from the
/// server's hydrated row — mirroring [_hydrate] in [SqfliteSaleRepository] but
/// sourced from `search_sales`/`list_void_requests`, which already return the
/// `cashier_name`, `has_pending_void_request` and nested `items` the screens
/// expect. Role and tenancy are enforced server-side from the bearer token, so
/// the `userId`/`ownerId` arguments exist only to keep the native/cloud call
/// sites interchangeable; the server ignores a client's claim of who it is.
class CloudSaleRepository implements SaleRepository {
  final CloudApiClient _api;

  /// Reporting calls live in [CloudReportingRepository]; the overrides below
  /// are thin compatibility delegates so existing [SaleRepository] consumers
  /// keep working unchanged.
  final CloudReportingRepository _reporting;

  CloudSaleRepository(this._api) : _reporting = CloudReportingRepository(_api);

  /// Posts the cart and refuses to report success unless the server booked the
  /// sale we sent. `pos_create_sale` answers with the row it matched on either
  /// the sale id or the receipt number, so a receipt collision used to come
  /// back as `ok: true` carrying someone else's sale and the screen still said
  /// "Sale recorded" (audit 2 #7). The RPC now raises on a foreign receipt, and
  /// this check catches any remaining mismatch at the client boundary.
  @override
  Future<void> saveSale(Sale sale) async {
    final Map<String, dynamic> json;
    try {
      json = await _api.call('insert_sale', {
        'sale': sale.toMap(),
        'items': sale.items.map((item) => item.toMap()).toList(),
        'payments': sale.payments.map((p) => p.toMap()).toList(),
        // Initial take-now quantities ride with create_sale so the sale,
        // stock deduction and pickup ledger commit in one server transaction.
        'initial_pickups': sale.collectLater
            ? [
                for (final item in sale.items)
                  if ((item.takeNowBillingMilliunits ??
                          item.billingQuantityMilliunits ??
                          0) >
                      0)
                    {
                      'sale_item_id': item.id,
                      'quantity_milliunits': CollectLaterMath.takeNowMilliunits(
                        takeNowBillingMilliunits:
                            item.takeNowBillingMilliunits ??
                            item.billingQuantityMilliunits ??
                            0,
                        unitFactorMilliunits: item.unitFactorMilliunits,
                      ),
                    },
              ]
            : const [],
      });
    } on CloudApiTimeoutException {
      // The server may have booked the sale before the connection dropped.
      // Ask once by the id we sent; if it is there, the sale is saved and a
      // retry would only be answered as a duplicate anyway (WEB-01).
      if (await _saleWasRecorded(sale.id)) return;
      rethrow;
    } on CloudApiException catch (error) {
      final response = error.response;
      if (response != null && _isInventoryConflict(response)) {
        throw CloudInventoryConflictException(
          saleId: (response['id'] as String?) ?? sale.id,
          inventoryStatus:
              response['inventory_status'] as String? ?? 'CONFLICT',
          conflictIds: _conflictIds(response['conflict_ids']),
          statusCode: error.statusCode,
        );
      }
      rethrow;
    }
    final booked = json['id'];
    if (booked is! String || booked != sale.id) {
      throw CloudApiException(
        'Receipt ${sale.receiptNumber} is already used by another sale. '
        'Nothing was recorded — check the receipt number and try again.',
      );
    }
    if (_isInventoryConflict(json)) {
      throw CloudInventoryConflictException(
        saleId: sale.id,
        inventoryStatus: json['inventory_status'] as String? ?? 'CONFLICT',
        conflictIds: _conflictIds(json['conflict_ids']),
      );
    }
  }

  @override
  Future<void> editSale(SaleEdit edit, {String? userId}) => _api
      .call('edit_sale', {
        'sale_id': edit.saleId,
        'expected_revision': edit.expectedRevision,
        'kind': edit.kind,
        'note': ?edit.note,
        'refund': ?edit.refund?.toJson(),
        'lines': [
          for (final line in edit.newLines)
            {
              'product_id': line.productId,
              'unit_index': line.unitIndex,
              'quantity_milliunits': line.quantityMilliunits,
              'unit_price_minor_units': line.unitPriceMinorUnits,
            },
        ],
        'payments': edit.newPayments.banks.length > 1
            ? [
                {
                  'method': 'CASH',
                  'amount_minor_units': edit.newPayments.cash,
                },
                for (final b in edit.newPayments.banks)
                  {
                    'method': 'BANK',
                    'amount_minor_units': b.amount,
                    'bank_name': b.name,
                  },
                {
                  'method': 'LOAN',
                  'amount_minor_units': edit.newPayments.loan,
                },
              ]
            : {
                'cash': edit.newPayments.cash,
                'bank': edit.newPayments.bank,
                'bank_name': ?edit.newPayments.bankName,
                'loan': edit.newPayments.loan,
              },
      })
      .then((_) {});

  Future<bool> _saleWasRecorded(String saleId) async {
    try {
      final json = await _api.call('get_sale', {'sale_id': saleId});
      return json['found'] == true && json['id'] == saleId;
    } on CloudApiException {
      return false;
    }
  }

  static bool _isInventoryConflict(Map<String, dynamic> json) =>
      json['inventory_status'] == 'CONFLICT' ||
      json['inventory_status'] == 'UNRECONCILED';

  static List<String> _conflictIds(Object? value) =>
      value is List ? value.whereType<String>().toList() : const [];

  @override
  Future<String> nextReceiptNumber({String? userId}) async {
    final json = await _api.call('next_receipt_number');
    return json['receipt_number'] as String;
  }

  /// Needs the pos-api `get_sale_revisions` action (tenant-scoped read
  /// of `sale_revisions` joined to `users.username AS edited_by_name`).
  @override
  Future<List<SaleRevision>> getSaleRevisions(
    String saleId, {
    String? userId,
  }) async {
    final json = await _api.call('get_sale_revisions', {'sale_id': saleId});
    final rows = json['revisions'];
    if (rows is! List) return const [];
    return rows
        .whereType<Map<String, dynamic>>()
        .map(SaleRevision.fromMap)
        .toList();
  }

  @override
  Future<int> voidRefundAmount(String saleOrRequestId, {String? userId}) async {
    final json = await _api.call('void_refund_amount', {'id': saleOrRequestId});
    return (json['refund_minor_units'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<void> voidSale(
    String saleId,
    String userId,
    String reason, {
    RefundWay? refund,
  }) async {
    await _refundAware(
      () => _api.call('void_sale', {
        'sale_id': saleId,
        'reason': reason,
        'refund': ?refund?.toJson(),
      }),
    );
  }

  /// Maps pos-api's 409 REFUND_REQUIRED onto the
  /// contract's [VoidRefundRequiredException] so the UI asks the owner the
  /// same way on the web as on a till.
  static Future<void> _refundAware(Future<Object?> Function() send) async {
    try {
      await send();
    } on CloudApiException catch (e) {
      final body = e.response;
      if (body != null && body['code'] == 'REFUND_REQUIRED') {
        final amount = (body['refund_minor_units'] as num?)?.toInt() ?? 0;
        if (amount > 0) throw VoidRefundRequiredException(amount);
      }
      rethrow;
    }
  }

  @override
  Future<List<Sale>> getSales({
    String? userId,
    String? searchQuery,
    DateRange? period,
    String? status,
    int? limit,
  }) async {
    final body = {
      if (searchQuery != null && searchQuery.trim().isNotEmpty)
        'search_query': searchQuery.trim(),
      if (period != null) 'period_start': isoInstant(period.start),
      if (period != null) 'period_end': isoInstant(period.end),
      if (status != null && status.isNotEmpty && status != 'ALL')
        'status': status,
    };
    if (limit == null) {
      final rows = await _api.allRows('search_sales', 'sales', body);
      return rows.map(_saleFromRow).toList();
    }
    final json = await _api.call('search_sales', {...body, 'limit': limit});
    final rows = json['sales'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map(_saleFromRow).toList();
  }

  @override
  Future<List<Sale>> getRecentSales({String? userId, int limit = 5}) {
    return getSales(limit: limit, userId: userId);
  }

  /// Voids reviewed at shift close. The server exposes no shift-scoped void
  /// query, so the voided set (small) is filtered here using exactly the local
  /// rule: voided in this shift, or voided while this shift was open but rung
  /// up earlier with no recorded voiding shift.
  @override
  Future<List<Sale>> getVoidedSalesForShift(
    String shiftId, {
    String? userId,
  }) async {
    final all = await getSales(status: 'VOIDED', userId: userId);
    return all
        .where(
          (s) =>
              s.voidedShiftId == shiftId ||
              (s.voidedShiftId == null && s.shiftId == shiftId),
        )
        .toList();
  }

  @override
  Future<void> requestVoid(String saleId, String userId, String reason) async {
    await _api.call('request_void', {'sale_id': saleId, 'reason': reason});
  }

  @override
  Future<List<VoidRequest>> getPendingVoidRequests({String? userId}) async {
    final json = await _api.call('list_void_requests');
    final rows = json['void_requests'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map((row) {
      final sale = row['sale'];
      return VoidRequest(
        id: row['id'] as String,
        saleId: row['sale_id'] as String,
        requestedBy: row['requested_by'] as String,
        requesterName: row['requester_name'] as String?,
        reason: row['reason'] as String,
        status: row['status'] as String,
        createdAt: DateTime.parse(row['created_at'] as String),
        decidedBy: row['decided_by'] as String?,
        decidedAt: row['decided_at'] == null
            ? null
            : DateTime.parse(row['decided_at'] as String),
        sale: sale is Map<String, dynamic> ? _saleFromRow(sale) : null,
      );
    }).toList();
  }

  @override
  Future<void> approveVoidRequest(
    String requestId,
    String ownerId, {
    RefundWay? refund,
  }) async {
    await _refundAware(
      () => _api.call('approve_void', {
        'request_id': requestId,
        'refund': ?refund?.toJson(),
      }),
    );
  }

  @override
  Future<void> rejectVoidRequest(String requestId, String ownerId) async {
    await _api.call('reject_void', {'request_id': requestId});
  }

  // Reporting methods delegate to [CloudReportingRepository] — see
  // cloud_reporting_repository.dart for the exact API actions and mapping.

  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) => _reporting.getRevenueTrend(period, userId: userId);

  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) => _reporting.getDashboardStats(userId: userId, period: period);

  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) => _reporting.getAuditLogs(userId: userId, limit: limit);

  @override
  Future<int> getTodayRevenue({String? userId}) =>
      _reporting.getTodayRevenue(userId: userId);

  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) => _reporting.getProductSalesSummary(userId: userId, period: period);

  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) => _reporting.getCashierPerformance(userId: userId, period: period);

  // ---- mapping helpers --------------------------------------------------

  /// Builds a [Sale] from a hydrated server row. Money columns arrive as JSON
  /// numbers; on web they decode through `num`, so every one is normalised with
  /// [_asInt] rather than an `as int` cast that would break on a `double` value.
  Sale _saleFromRow(Map<String, dynamic> row) {
    final items = row['items'];
    return Sale(
      id: row['id'] as String,
      receiptNumber: row['receipt_number'] as String,
      cashierId: row['cashier_id'] as String,
      deviceId: (row['device_id'] as String?) ?? '',
      shiftId: (row['shift_id'] as String?) ?? '',
      customerName: row['customer_name'] as String?,
      // `customer_id` on the server row is the TENANT id. The debtor of
      // a loan sale is `credit_customer_id`.
      customerId: row['credit_customer_id'] as String?,
      paymentMethod: row['payment_method'] as String? ?? 'CASH',
      subtotalMinorUnits: _asInt(row['subtotal_minor_units']),
      discountMinorUnits: _asInt(row['discount_minor_units']),
      totalMinorUnits: _asInt(row['total_minor_units']),
      amountPaidMinorUnits: _asInt(row['amount_paid_minor_units']),
      changeMinorUnits: _asInt(row['change_minor_units']),
      status: row['status'] as String? ?? 'COMPLETED',
      voidReason: row['void_reason'] as String?,
      voidedAt: row['voided_at'] == null
          ? null
          : DateTime.parse(row['voided_at'] as String),
      voidedBy: row['voided_by'] as String?,
      voidedShiftId: row['voided_shift_id'] as String?,
      refundCashMinorUnits:
          (row['refund_cash_minor_units'] as num?)?.toInt() ?? 0,
      refundBankMinorUnits:
          (row['refund_bank_minor_units'] as num?)?.toInt() ?? 0,
      refundBankName: row['refund_bank_name'] as String?,
      createdAt: DateTime.parse(row['created_at'] as String),
      syncedAt: row['synced_at'] == null
          ? null
          : DateTime.parse(row['synced_at'] as String),
      cashierName: row['cashier_name'] as String?,
      hasPendingVoidRequest: row['has_pending_void_request'] == true,
      editCount: _asInt(row['edit_count']),
      editedAt: row['edited_at'] == null
          ? null
          : DateTime.tryParse(row['edited_at'] as String),
      items: items is List
          ? items
                .whereType<Map<String, dynamic>>()
                .map(SaleItem.fromMap)
                .toList()
          : const [],
      payments: _paymentsFromRow(row['payments']),
      refundsByMethodMinorUnits: _refundsFromRow(row['pickup_refunds']),
    );
  }

  static Map<String, int> _refundsFromRow(Object? value) {
    if (value is! Map) return const {};
    return {for (final entry in value.entries) entry.key.toString(): _asInt(entry.value)};
  }

  /// The server hydrates `payments` alongside `items` for mixed-payment
  /// sales; older sales carry none and read through the header fields.
  static List<SalePayment> _paymentsFromRow(Object? value) {
    if (value is! List) return const [];
    return value
        .whereType<Map<String, dynamic>>()
        .map(
          (row) => SalePayment(
            id: row['id'] as String,
            saleId: row['sale_id'] as String? ?? '',
            method: row['method'] as String? ?? 'CASH',
            amountMinorUnits: _asInt(row['amount_minor_units']),
            bankName: row['bank_name'] as String?,
            createdAt: row['created_at'] == null
                ? DateTime.fromMillisecondsSinceEpoch(0)
                : DateTime.parse(row['created_at'] as String),
          ),
        )
        .toList();
  }

  static int _asInt(Object? value) => (value as num?)?.toInt() ?? 0;
}

/// The server preserved the sale, but its inventory deduction is not fully
/// applied. Callers must surface this as a reconciliation issue, not as a
/// successfully synchronized inventory sale.
class CloudInventoryConflictException extends CloudApiException {
  final String saleId;
  final String inventoryStatus;
  final List<String> conflictIds;

  CloudInventoryConflictException({
    required this.saleId,
    required this.inventoryStatus,
    required this.conflictIds,
    int? statusCode,
  }) : super(
         'The sale was preserved, but its inventory deduction is conflicted. '
         'An owner must reconcile it before it can be treated as synchronized.',
         statusCode: statusCode,
       );
}
