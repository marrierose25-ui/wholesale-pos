import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

/// Inventory foundation: stores plus the product-to-store stock records.
/// A store is a location holding stock; [StoreInventory] is the per-store
/// on-hand/reorder pair for one catalogue [Product]. Quantities are
/// milliunits. Every write is offline-first: the concrete repository commits
/// locally and enqueues the sync outbox in the same transaction.
abstract class InventoryRepository {
  /// Live (non-deleted) stores, name order.
  Future<List<Store>> getStores();

  /// Creates a store. The name is trimmed; empty and duplicate names
  /// (case-insensitive) are rejected. Backed by a database-level uniqueness
  /// constraint as well as this check.
  Future<void> createStore(String name);

  /// Renames a live store. The name is trimmed; empty and duplicate names
  /// (case-insensitive, excluding the store itself) are rejected. Every write
  /// is offline-first: the local repository commits and enqueues sync in the
  /// same transaction; the cloud repository calls pos-api `rename_store`.
  Future<void> renameStore(String id, String name);

  /// Explicitly enables or disables ordinary direct POS stock deduction for a
  /// live store. This is an inventory-management capability, not a POS lookup
  /// permission. Existing stores default to disabled until an authorized owner
  /// classifies them.
  Future<void> setStorePosDirectDeduction(String id, bool enabled);

  /// Explicitly enables or disables automatic warehouse picklist generation for
  /// a live store. Requires the store to have `posDirectDeduction` enabled for
  /// the auto-picklist behavior to take effect. Existing stores default to
  /// disabled until an authorized owner classifies them.
  Future<void> setStoreAutoPicklist(String id, bool enabled);

  /// Deletes a store, but only when no product is stocked in it — including
  /// records whose quantity is zero. Throws with a human-readable reason
  /// when the store still holds inventory; never cascades products away.
  Future<void> deleteStore(String id);

  /// Inventory rows for the product list. With [storeId] null ("All stores")
  /// every stocked product appears once with all of its store stocks; with a
  /// store id only products stocked in that store appear, each carrying just
  /// that Store's stock row.
  ///
  /// This method fetches all inventory at once. For paginated reads (e.g.
  /// large catalogues on the web), use [getInventoryPage].
  Future<List<InventoryItem>> getInventory({String? storeId});

  /// Fetches a single page of inventory with cursor-based pagination.
  /// Returns a tuple of (items, nextCursor). When [nextCursor] is null,
  /// there are no more pages.
  ///
  /// [limit] caps the page size (default 20, max 200).
  /// [cursor] is the opaque cursor returned by the previous page.
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  });

  /// The wizard's single logical operation: create the catalogue product AND
  /// its first store stock record atomically. [product] carries the catalogue
  /// fields (name, unit, prices, optional image); [onHandMilliunits] and
  /// [reorderMilliunits] are the initial stock at [storeId]. Any failure
  /// rolls the whole thing back — a product can never exist without the
  /// stock record the user believes they created.
  Future<void> createProductWithStock({
    required Product product,
    required String storeId,
    required int onHandMilliunits,
    required int reorderMilliunits,
  });

  /// Creates a product AND its initial store stock atomically across
  /// multiple stores. [product] carries the catalogue fields; each
  /// [storeId]/[onHandMilliunits]/[reorderMilliunits] defines a stock row.
  /// Any failure rolls the whole operation back.
  Future<void> createProductWithStockMulti({
    required Product product,
    required List<MultiStoreStock> storeStocks,
  });

  /// Updates on-hand quantity for [productId] at [storeId] through the
  /// stock-operation/movement ledger (never directly overwrites balance).
  /// Records a stock operation and updates the product's on_hand_milliunits
  /// transactionally. Returns the updated inventory row.
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  });

  /// Reorders the [productId]'s stock at [storeId] to [newOnHand] via the
  /// ledger. Records a stock operation and the new on-hand balance.
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  });
}

/// Stock record for multi-store creation.
class MultiStoreStock {
  final String storeId;
  final int onHandMilliunits;
  final int reorderMilliunits;

  const MultiStoreStock({
    required this.storeId,
    required this.onHandMilliunits,
    required this.reorderMilliunits,
  });
}
