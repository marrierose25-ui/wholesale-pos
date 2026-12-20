// Extracted verbatim from the pre-Stage-6 application implementation.
// Signatures and documentation are unchanged; only the SQLite factory
// line (which belongs to the implementation package) was removed.
import 'package:pos_contracts/src/utils/date_range.dart';
import 'package:pos_core/reporting.dart';

abstract class ReportingRepository {
  /// Cost-aware profit for one period (Task 2.1, F4 reporting).
  ///
  /// Revenue is each completed sale line's total minus its share of the
  /// sale's header discount ([DiscountAllocation]); voided sales are
  /// excluded. Cost comes from the line's `unit_cost_mm` snapshot through
  /// [CostMath.valueMinor], and a line with no snapshot adds revenue but no
  /// cost and no profit. Profit exists only from the shop's profit-tracking
  /// start onwards; a period entirely before it carries null profit fields.
  ///
  /// Stock loss (adjustments and stocktakes, never transfers) is subtracted
  /// to give net profit. Money Tracking entries are never part of profit.
  ///
  /// [userId] is the native engine's permission check (the owner, or an
  /// account holding `reports` AND `cost_profit`); the cloud implementation
  /// derives the caller from the session token and ignores it. The native
  /// engine FAILS CLOSED: a null or empty id is refused exactly like an
  /// account without `cost_profit`, so every UI call must pass the
  /// signed-in user.
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  });

  /// The same definitions, one row per local business day, oldest first.
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  });

  /// Per-product quantities (smallest unit), revenue, cost and profit.
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  });

  /// What the live stock is worth at the maintained average cost.
  Future<InventoryValue> inventoryValue({String? storeId, String? userId});

  /// Stock written off by adjustments and stocktakes in the period. A
  /// transfer moves stock between shops and is never a loss, and an
  /// adjustment posted by another feature (`source_kind`) is that feature's
  /// own business, not a loss.
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  });

  /// Completed revenue and sale count per calendar day across [period],
  /// ordered oldest to newest, for the dashboard trend chart. Loan sales are
  /// money owed rather than collected, so they are left out of the trend.
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  });

  /// Revenue figures for the dashboard. Voided sales are always excluded.
  /// Loan sales collect no money, so they stay out of every revenue figure,
  /// but they are real completed sales and DO count toward the sales count.
  /// Defaults to today so the dashboard resets at local midnight purely by
  /// date filtering — records are never deleted.
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  });

  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  });

  Future<int> getTodayRevenue({String? userId});

  /// Revenue by entered product name for the reports screen. Quantities are
  /// summed in milliunits; lines with manual totals contribute revenue but no
  /// numeric quantity. Loan sales are excluded — their money was never
  /// collected.
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  });

  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  });
}
