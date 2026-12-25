/// Profit and inventory-value report value types (Task 2.1, F4 reporting).
///
/// Money is integer minor units, quantities are integer milliunits and every
/// nullable figure means "not known yet", never zero:
///
///  * a period that ends before profit tracking started carries no cost,
///    gross profit, net profit or margin at all — the UI shows "—";
///  * a product with no cost snapshot contributes revenue but no cost and no
///    profit, so its own cost figure is null too.
library;

int _int(Object? value) => (value as num?)?.toInt() ?? 0;
int? _optionalInt(Object? value) => (value as num?)?.toInt();
DateTime? _date(Object? value) =>
    value is String && value.isNotEmpty ? DateTime.parse(value) : null;

/// One period's profit, as the reports screen shows it.
class ProfitSummary {
  /// Revenue of every completed sale line in the period (voided sales are
  /// excluded), after each line's share of the header discount.
  final int revenueMinor;

  /// Cost of the lines that carry a cost snapshot, over the tracked period.
  /// Null when the whole period is before profit tracking started.
  final int? costMinor;
  final int giveawayCostMinor;

  /// Revenue of those costed lines minus their cost. Null when untracked.
  final int? grossProfitMinor;

  /// Value of stock written off by adjustments and stocktakes.
  final int stockLossMinor;

  /// Gross profit minus stock loss. Null when untracked.
  final int? netProfitMinor;

  /// Gross profit over the revenue it was computed from, in basis points
  /// (10000 = 100%). Null when untracked or when that revenue is zero.
  final int? marginBasisPoints;

  /// Completed sales in the period, including sales before tracking started
  /// and sales with lines that have no cost.
  final int salesCount;

  /// Tracked lines with revenue but no cost snapshot.
  final int missingCostLines;

  /// When cost-aware profit reporting began for this shop.
  final DateTime? trackingStartedAt;

  const ProfitSummary({
    required this.revenueMinor,
    required this.costMinor,
    this.giveawayCostMinor = 0,
    required this.grossProfitMinor,
    required this.stockLossMinor,
    required this.netProfitMinor,
    required this.marginBasisPoints,
    required this.salesCount,
    required this.missingCostLines,
    required this.trackingStartedAt,
  });

  factory ProfitSummary.fromJson(Map<String, dynamic> json) => ProfitSummary(
    revenueMinor: _int(json['revenue_minor']),
    costMinor: _optionalInt(json['cost_minor']),
    giveawayCostMinor: _int(json['giveaway_cost_minor']),
    grossProfitMinor: _optionalInt(json['gross_profit_minor']),
    stockLossMinor: _int(json['stock_loss_minor']),
    netProfitMinor: _optionalInt(json['net_profit_minor']),
    marginBasisPoints: _optionalInt(json['margin_basis_points']),
    salesCount: _int(json['sales_count']),
    missingCostLines: _int(json['missing_cost_lines']),
    trackingStartedAt: _date(json['tracking_started_at']),
  );

  Map<String, dynamic> toJson() => {
    'revenue_minor': revenueMinor,
    'cost_minor': costMinor,
    'giveaway_cost_minor': giveawayCostMinor,
    'gross_profit_minor': grossProfitMinor,
    'stock_loss_minor': stockLossMinor,
    'net_profit_minor': netProfitMinor,
    'margin_basis_points': marginBasisPoints,
    'sales_count': salesCount,
    'missing_cost_lines': missingCostLines,
    'tracking_started_at': trackingStartedAt?.toIso8601String(),
  };
}

/// One business day of the profit trend.
class DailyProfit {
  /// Local calendar day, at midnight.
  final DateTime day;
  final int revenueMinor;
  final int? costMinor;
  final int? grossProfitMinor;
  final int stockLossMinor;
  final int? netProfitMinor;
  final int? marginBasisPoints;
  final int salesCount;

  const DailyProfit({
    required this.day,
    required this.revenueMinor,
    required this.costMinor,
    required this.grossProfitMinor,
    required this.stockLossMinor,
    required this.netProfitMinor,
    required this.marginBasisPoints,
    required this.salesCount,
  });

  factory DailyProfit.fromJson(Map<String, dynamic> json) => DailyProfit(
    day: DateTime.parse(json['day'] as String),
    revenueMinor: _int(json['revenue_minor']),
    costMinor: _optionalInt(json['cost_minor']),
    grossProfitMinor: _optionalInt(json['gross_profit_minor']),
    stockLossMinor: _int(json['stock_loss_minor']),
    netProfitMinor: _optionalInt(json['net_profit_minor']),
    marginBasisPoints: _optionalInt(json['margin_basis_points']),
    salesCount: _int(json['sales_count']),
  );

  Map<String, dynamic> toJson() => {
    'day': day.toIso8601String().substring(0, 10),
    'revenue_minor': revenueMinor,
    'cost_minor': costMinor,
    'gross_profit_minor': grossProfitMinor,
    'stock_loss_minor': stockLossMinor,
    'net_profit_minor': netProfitMinor,
    'margin_basis_points': marginBasisPoints,
    'sales_count': salesCount,
  };
}

/// How the item-profit list is ordered.
enum ItemProfitSort {
  revenue('revenue'),
  profit('profit'),
  quantity('quantity'),
  name('name');

  const ItemProfitSort(this.wireName);

  /// The name the server accepts.
  final String wireName;

  /// Parses a wire name; anything unrecognised means revenue.
  static ItemProfitSort fromName(String? name) {
    for (final sort in ItemProfitSort.values) {
      if (sort.wireName == name) return sort;
    }
    return ItemProfitSort.revenue;
  }
}

/// One product's contribution to the period.
class ItemProfit {
  final String productId;
  final String productName;

  /// Quantity sold in the product's smallest unit (milliunits).
  final int qtyMilliunits;
  final int revenueMinor;

  /// Null when no line of this product carried a cost snapshot.
  final int? costMinor;
  final int? profitMinor;
  final int? marginBasisPoints;

  const ItemProfit({
    required this.productId,
    required this.productName,
    required this.qtyMilliunits,
    required this.revenueMinor,
    required this.costMinor,
    required this.profitMinor,
    required this.marginBasisPoints,
  });

  factory ItemProfit.fromJson(Map<String, dynamic> json) => ItemProfit(
    productId: json['product_id'] as String? ?? '',
    productName: json['product_name'] as String? ?? '',
    qtyMilliunits: _int(json['qty_milliunits']),
    revenueMinor: _int(json['revenue_minor']),
    costMinor: _optionalInt(json['cost_minor']),
    profitMinor: _optionalInt(json['profit_minor']),
    marginBasisPoints: _optionalInt(json['margin_basis_points']),
  );

  Map<String, dynamic> toJson() => {
    'product_id': productId,
    'product_name': productName,
    'qty_milliunits': qtyMilliunits,
    'revenue_minor': revenueMinor,
    'cost_minor': costMinor,
    'profit_minor': profitMinor,
    'margin_basis_points': marginBasisPoints,
  };
}

/// What the stock on hand is worth at the maintained average cost.
class InventoryValue {
  final int totalValueMinor;

  /// Live stock rows counted (one per store and product).
  final int itemCount;

  /// Stock rows whose product has no known average cost; they add no value.
  final int missingCostItems;

  const InventoryValue({
    required this.totalValueMinor,
    required this.itemCount,
    required this.missingCostItems,
  });

  factory InventoryValue.fromJson(Map<String, dynamic> json) => InventoryValue(
    totalValueMinor: _int(json['total_value_minor']),
    itemCount: _int(json['item_count']),
    missingCostItems: _int(json['missing_cost_items']),
  );

  Map<String, dynamic> toJson() => {
    'total_value_minor': totalValueMinor,
    'item_count': itemCount,
    'missing_cost_items': missingCostItems,
  };
}

/// One product's stock written off in the period.
class StockLossRow {
  final String productId;
  final String productName;

  /// Lost quantity in the product's smallest unit (milliunits).
  final int qtyMilliunits;
  final int lossMinor;

  /// Adjustments and stocktake lines behind the figure.
  final int movementCount;

  const StockLossRow({
    required this.productId,
    required this.productName,
    required this.qtyMilliunits,
    required this.lossMinor,
    required this.movementCount,
  });

  factory StockLossRow.fromJson(Map<String, dynamic> json) => StockLossRow(
    productId: json['product_id'] as String? ?? '',
    productName: json['product_name'] as String? ?? '',
    qtyMilliunits: _int(json['qty_milliunits']),
    lossMinor: _int(json['loss_minor']),
    movementCount: _int(json['movement_count']),
  );

  Map<String, dynamic> toJson() => {
    'product_id': productId,
    'product_name': productName,
    'qty_milliunits': qtyMilliunits,
    'loss_minor': lossMinor,
    'movement_count': movementCount,
  };
}
