import '../../../catalog/domain/entities/product.dart';

/// Stock health of a product, per the inventory rules:
///   * above the reorder quantity  -> [healthy]  (green)
///   * below the reorder quantity  -> [low]      (red)
///   * exactly at the reorder mark -> [reorder]  (amber — the threshold is
///     visible rather than presented as healthy stock)
enum StockStatus { healthy, low, reorder }

/// One store's slice of a product's stock, joined for display.
class StoreStock {
  final String storeId;
  final String storeName;
  final int onHandMilliunits;
  final int reorderMilliunits;

  const StoreStock({
    required this.storeId,
    required this.storeName,
    required this.onHandMilliunits,
    required this.reorderMilliunits,
  });

  StockStatus get status {
    if (onHandMilliunits < reorderMilliunits) return StockStatus.low;
    if (onHandMilliunits == reorderMilliunits) return StockStatus.reorder;
    return StockStatus.healthy;
  }
}

/// A catalogue product plus every store it is stocked in — the row the
/// Inventory screen renders. A product appears once even when it has stock
/// records in several stores.
class InventoryItem {
  final Product product;
  final List<StoreStock> stocks;

  const InventoryItem({required this.product, required this.stocks});

  /// Combined on-hand across every stocked store (milliunits).
  int get totalOnHandMilliunits =>
      stocks.fold(0, (sum, s) => sum + s.onHandMilliunits);

  /// Aggregate status for the "All stores" view: the combined on-hand is
  /// compared against the combined reorder threshold, so one store running
  /// low does not paint the whole product red while the total is healthy.
  /// Per-store rows keep their own [StoreStock.status] for filtered views.
  StockStatus get aggregateStatus {
    if (stocks.isEmpty) return StockStatus.healthy;
    var totalOnHand = 0;
    var totalReorder = 0;
    for (final stock in stocks) {
      totalOnHand += stock.onHandMilliunits;
      totalReorder += stock.reorderMilliunits;
    }
    if (totalOnHand < totalReorder) return StockStatus.low;
    if (totalOnHand == totalReorder) return StockStatus.reorder;
    return StockStatus.healthy;
  }

  /// The stock row for one store, or null when the product is not stocked
  /// there.
  StoreStock? stockFor(String storeId) {
    for (final stock in stocks) {
      if (stock.storeId == storeId) return stock;
    }
    return null;
  }
}
