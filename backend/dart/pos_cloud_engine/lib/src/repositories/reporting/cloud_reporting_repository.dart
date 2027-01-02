import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/reporting.dart';
import '../../api/cloud_api_client.dart';

/// Web/PWA [ReportingRepository] over the `pos-api` Edge Function.
///
/// Method bodies are the exact calls that previously lived in
/// [CloudSaleRepository] — same actions, same parameters, same response
/// mapping — so the reports, dashboard and audit screens behave identically
/// on web. Role and tenancy remain enforced server-side from the bearer
/// token; the `userId` arguments exist only to keep the native/cloud call
/// sites interchangeable.
class CloudReportingRepository implements ReportingRepository {
  final CloudApiClient _api;

  CloudReportingRepository(this._api);

  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) async {
    final json = await _api.call('revenue_trend', {
      'period_start': isoInstant(period.start),
      'period_end': isoInstant(period.end),
    });
    final rows = json['trend'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().toList();
  }

  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) async {
    final range = period ?? DateRange.today();
    final json = await _api.call('dashboard_summary', {
      'period_start': isoInstant(range.start),
      'period_end': isoInstant(range.end),
    });
    final stats = json['stats'];
    if (stats is! Map<String, dynamic>) return const {};
    return {
      for (final e in stats.entries) e.key: (e.value as num?)?.toInt() ?? 0,
    };
  }

  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) async {
    final json = await _api.call('list_audit', {'limit': limit});
    final rows = json['audit_logs'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().toList();
  }

  @override
  Future<int> getTodayRevenue({String? userId}) async {
    final stats = await getDashboardStats(userId: userId);
    return stats['revenue'] ?? 0;
  }

  /// Server field names (`qty`/`lines`/`revenue`) are mapped back to the exact
  /// keys the reports screen already reads from the local aggregate, so no
  /// screen changes are needed for the cloud path.
  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) async {
    final json = await _api.call('report_summary', {
      if (period != null) 'period_start': isoInstant(period.start),
      if (period != null) 'period_end': isoInstant(period.end),
    });
    final rows = json['product_summary'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map((row) {
      return {
        'product_name_snapshot': row['product_name_snapshot'],
        'total_qty_milliunits': (row['qty'] as num?)?.toInt() ?? 0,
        'line_count': (row['lines'] as num?)?.toInt() ?? 0,
        'total_revenue': (row['revenue'] as num?)?.toInt() ?? 0,
        'unit': row['unit'] as String?,
      };
    }).toList();
  }

  // -------------------------------------------------------------------
  // reporting.
  //
  // The server computes these figures with the same definitions the native
  // engine uses (one shared discount rule, one cost rule, one tracking
  // start), so the web and the till must not disagree. Every call is scoped
  // by the bearer token; a refusal comes back as a CloudApiException.
  // -------------------------------------------------------------------

  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async {
    final json = await _api.call('report_profit_summary', {
      'period_start': isoInstant(from),
      'period_end': isoInstant(to),
      if (productId != null) 'product_id': productId,
    });
    final summary = json['summary'];
    if (summary is! Map<String, dynamic>) {
      return const ProfitSummary(
        revenueMinor: 0,
        costMinor: null,
        grossProfitMinor: null,
        stockLossMinor: 0,
        netProfitMinor: null,
        marginBasisPoints: null,
        salesCount: 0,
        missingCostLines: 0,
        trackingStartedAt: null,
      );
    }
    return ProfitSummary.fromJson(summary);
  }

  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async {
    final json = await _api.call('report_profit_by_day', {
      'period_start': isoInstant(from),
      'period_end': isoInstant(to),
      if (productId != null) 'product_id': productId,
    });
    final days = json['days'];
    if (days is! List) return const [];
    return days
        .whereType<Map<String, dynamic>>()
        .map(DailyProfit.fromJson)
        .toList();
  }

  @override
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  }) async {
    final json = await _api.call('report_item_profit', {
      'period_start': isoInstant(from),
      'period_end': isoInstant(to),
      'limit': limit,
      'sort': sort.wireName,
      if (productId != null) 'product_id': productId,
    });
    final items = json['items'];
    if (items is! List) return const [];
    return items
        .whereType<Map<String, dynamic>>()
        .map(ItemProfit.fromJson)
        .toList();
  }

  @override
  Future<InventoryValue> inventoryValue({
    String? storeId,
    String? userId,
  }) async {
    final json = await _api.call('report_inventory_value', {
      if (storeId != null) 'store_id': storeId,
    });
    final value = json['value'];
    if (value is! Map<String, dynamic>) {
      return const InventoryValue(
        totalValueMinor: 0,
        itemCount: 0,
        missingCostItems: 0,
      );
    }
    return InventoryValue.fromJson(value);
  }

  @override
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  }) async {
    final json = await _api.call('report_stock_losses', {
      'period_start': isoInstant(from),
      'period_end': isoInstant(to),
    });
    final rows = json['losses'];
    if (rows is! List) return const [];
    return rows
        .whereType<Map<String, dynamic>>()
        .map(StockLossRow.fromJson)
        .toList();
  }

  @override
  Future<List<String>> wrongNumbers({required String userId}) async {
    final json = await _api.call('check_numbers', {});
    return (json['wrong'] as List).cast<String>();
  }

  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) async {
    final json = await _api.call('report_summary', {
      if (period != null) 'period_start': isoInstant(period.start),
      if (period != null) 'period_end': isoInstant(period.end),
    });
    final rows = json['cashier_performance'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().toList();
  }
}
