import 'package:pos_core/pos_core.dart';
import 'package:test/test.dart';

/// F4 core reporting (Task 2.1): the shared discount-allocation vector, the
/// smallest-unit quantity fallbacks and the report value types.
///
/// The same vectors appear in `backend/supabase/tests/reporting_pnl/` — the
/// native engine and the server must split one sale's header discount and
/// value one line's cost the same way, so the vectors are written by hand
/// here and asserted again in SQL.
void main() {
  group('DiscountAllocation.share', () {
    test('splits proportionally with largest-remainder rounding', () {
      // The reporting fixture's sale S1: lines 120000 / 35000, discount 1001.
      // 120000*1001/155000 = 774.97 -> floor 774, remainder 150000
      //  35000*1001/155000 = 226.03 -> floor 226, remainder 5000
      // floors sum to 1000, one unit is left over and the bigger remainder
      // takes it.
      final shares = DiscountAllocation.share(
        lineTotalsMinor: const [120000, 35000],
        discountMinor: 1001,
      );
      expect(shares, [775, 226]);
      expect(shares.reduce((a, b) => a + b), 1001);
    });

    test('shares always sum exactly to the header discount', () {
      final shares = DiscountAllocation.share(
        lineTotalsMinor: const [3333, 3333, 3334],
        discountMinor: 1000,
      );
      expect(shares.reduce((a, b) => a + b), 1000);
    });

    test('ties settle toward the earlier line', () {
      // Equal lines and an odd discount: the first line takes the spare unit.
      expect(
        DiscountAllocation.share(
          lineTotalsMinor: const [1000, 1000],
          discountMinor: 1,
        ),
        [1, 0],
      );
    });

    test('a zero discount allocates nothing', () {
      expect(
        DiscountAllocation.share(
          lineTotalsMinor: const [120000, 35000],
          discountMinor: 0,
        ),
        [0, 0],
      );
    });

    test('no money on any line puts the whole discount on the first line', () {
      expect(
        DiscountAllocation.share(
          lineTotalsMinor: const [0, 0],
          discountMinor: 500,
        ),
        [500, 0],
      );
    });

    test('large amounts stay exact past the web 53-bit range', () {
      final shares = DiscountAllocation.share(
        lineTotalsMinor: const [4000000000000, 5000000000000],
        discountMinor: 1000000000001,
      );
      expect(shares.reduce((a, b) => a + b), 1000000000001);
      expect(shares.first + shares.last, 1000000000001);
    });
  });

  group('CostMath.smallestQtyMilli', () {
    test('converts billed milliunits through the unit factor', () {
      // 2 cartons of 12 pieces, billed in milliunits.
      expect(
        CostMath.smallestQtyMilli(
          billingQtyMilli: 2000,
          unitFactorMilli: 12000,
        ),
        24000,
      );
    });

    test('a missing or 1000 factor leaves the billed quantity alone', () {
      expect(
        CostMath.smallestQtyMilli(billingQtyMilli: 5000, unitFactorMilli: null),
        5000,
      );
      expect(
        CostMath.smallestQtyMilli(billingQtyMilli: 5000, unitFactorMilli: 1000),
        5000,
      );
      expect(
        CostMath.smallestQtyMilli(billingQtyMilli: 5000, unitFactorMilli: 0),
        5000,
      );
    });

    test('a missing billed quantity is zero', () {
      expect(
        CostMath.smallestQtyMilli(
          billingQtyMilli: null,
          unitFactorMilli: 12000,
        ),
        0,
      );
    });
  });

  group('report value types', () {
    test('ProfitSummary round-trips its JSON', () {
      final summary = ProfitSummary(
        revenueMinor: 190999,
        costMinor: 140000,
        grossProfitMinor: 34999,
        stockLossMinor: 12500,
        netProfitMinor: 22499,
        marginBasisPoints: 2000,
        salesCount: 3,
        missingCostLines: 1,
        trackingStartedAt: DateTime.utc(2027, 2, 1),
      );
      final parsed = ProfitSummary.fromJson(summary.toJson());
      expect(parsed.revenueMinor, 190999);
      expect(parsed.costMinor, 140000);
      expect(parsed.netProfitMinor, 22499);
      expect(parsed.marginBasisPoints, 2000);
      expect(parsed.salesCount, 3);
      expect(parsed.missingCostLines, 1);
      expect(parsed.trackingStartedAt, DateTime.utc(2027, 2, 1));
    });

    test('an untracked period carries null profit fields', () {
      final parsed = ProfitSummary.fromJson({
        'revenue_minor': 7000,
        'cost_minor': null,
        'gross_profit_minor': null,
        'stock_loss_minor': 0,
        'net_profit_minor': null,
        'margin_basis_points': null,
        'sales_count': 1,
        'missing_cost_lines': 0,
        'tracking_started_at': '2027-02-01T00:00:00Z',
      });
      expect(parsed.revenueMinor, 7000);
      expect(parsed.costMinor, isNull);
      expect(parsed.grossProfitMinor, isNull);
      expect(parsed.netProfitMinor, isNull);
      expect(parsed.marginBasisPoints, isNull);
      expect(parsed.stockLossMinor, 0);
    });

    test('ItemProfitSort travels by name and falls back to revenue', () {
      expect(ItemProfitSort.fromName('profit'), ItemProfitSort.profit);
      expect(ItemProfitSort.fromName('quantity'), ItemProfitSort.quantity);
      expect(ItemProfitSort.fromName('name'), ItemProfitSort.name);
      expect(ItemProfitSort.fromName('anything'), ItemProfitSort.revenue);
    });

    test('DailyProfit, ItemProfit, InventoryValue and StockLossRow parse', () {
      final day = DailyProfit.fromJson({
        'day': '2027-02-10',
        'revenue_minor': 153999,
        'cost_minor': 132500,
        'gross_profit_minor': 21499,
        'stock_loss_minor': 10000,
        'net_profit_minor': 11499,
        'margin_basis_points': 1396,
        'sales_count': 1,
      });
      expect(day.day, DateTime(2027, 2, 10));
      expect(day.netProfitMinor, 11499);

      final item = ItemProfit.fromJson({
        'product_id': 'p1',
        'product_name': 'Sugar',
        'qty_milliunits': 24000,
        'revenue_minor': 119225,
        'cost_minor': 120000,
        'profit_minor': -775,
        'margin_basis_points': -65,
      });
      expect(item.qtyMilliunits, 24000);
      expect(item.profitMinor, -775);

      final value = InventoryValue.fromJson({
        'total_value_minor': 140000,
        'item_count': 3,
        'missing_cost_items': 1,
      });
      expect(value.totalValueMinor, 140000);
      expect(value.missingCostItems, 1);

      final loss = StockLossRow.fromJson({
        'product_id': 'p1',
        'product_name': 'Sugar',
        'qty_milliunits': 2000,
        'loss_minor': 10000,
        'movement_count': 1,
      });
      expect(loss.lossMinor, 10000);
      expect(loss.movementCount, 1);
    });
  });
}
