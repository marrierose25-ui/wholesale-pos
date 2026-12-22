# TASK 2.1 — F4 core reporting (server `20270115000000_reporting_pnl.sql`; no local schema change)

Pasted verbatim from the architect (2026-12-14).

## Contract (`pos_contracts` `ReportingRepository`; `CloudBackend.reporting` is currently null — implement it, the web must get the same numbers)

- `Future<ProfitSummary> profitSummary({required DateTime from, required DateTime to, String? productId})`
  `ProfitSummary` (pos_core value type): `revenueMinor`, `costMinor`, `grossProfitMinor`, `stockLossMinor`, `netProfitMinor`, `marginBasisPoints`, `salesCount`, `missingCostLines`, `trackingStartedAt`.
- `Future<List<DailyProfit>> profitByDay({from, to})`
- `Future<List<ItemProfit>> itemProfit({from, to, int limit, ItemProfitSort sort})` (qty sold in smallest units, revenue, cost, profit, margin)
- `Future<InventoryValue> inventoryValue({String? storeId})` (total value, item count, missingCostItems)
- `Future<List<StockLossRow>> stockLosses({from, to})`

## Definitions (exact)

- Period boundaries are local business days (the same day logic as the existing dashboard and `sales_by_day_screen`; reuse it, don't invent a new one).
- Revenue of a POS sale = `line_total_minor_units` minus that line's share of the header `discount_minor_units`. Share = proportional to line totals with largest-remainder rounding so shares sum exactly to the header discount (put this in `pos_core` so local and server use the same vectors). Only status COMPLETED sales; voided sales are excluded entirely (existing behaviour).
- Cost of a line = `CostMath.valueMinor(smallest_qty_milli, unit_cost_mm)`, where `smallest_qty_milli = billing_quantity_milliunits × unit_factor_milliunits / 1000` (with the existing fallbacks for NULL). Lines with NULL `unit_cost_mm` count in revenue, add to `missingCostLines`, and contribute 0 cost AND are excluded from profit (profit only over lines with a cost).
- Profit only counts sales on/after `trackingStartedAt` (settings `profit_tracking_started_at`; server equivalent = the migration time stored in a one-row table). Before it, profit fields are null and the UI shows "—".
- Stock loss = Σ `valueMinor(qty, unit_cost_mm)` of `ADJUSTMENT_OUT` and `STOCKTAKE_OUT` movements whose stock_operation has `source_kind IS NULL`, in the period.
- Net profit = gross profit − stock loss. Money Tracking (finance) entries are NEVER included.
- Phase 4 and Phase 5 extend these definitions (collect-later cancellations, bulk orders): write the queries so each revenue source is a separate, named CTE/function that later tasks add to.
- Credit sales count on the sale day like cash.

## Server

SQL functions `pos_report_profit_summary`, `pos_report_profit_by_day`, `pos_report_item_profit`, `pos_report_inventory_value`, `pos_report_stock_losses` (`SECURITY DEFINER`, tenant from the caller's verified `customer_id`, require `reports` + `cost_profit`), and pos-api reporting actions calling them.

## Tests

A pure-Dart fixture of sales/discounts/voids/adjustments with hand-computed expected numbers, run against BOTH the Sqflite implementation and (as a psql test) the SQL functions, asserting identical results; discount allocation sums exactly; voided sale excluded; pre-tracking sale has no profit; missing-cost line counted; transfer is not a loss; permission denied without `cost_profit` (deno).
