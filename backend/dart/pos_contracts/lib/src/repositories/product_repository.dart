// Extracted verbatim from the pre-Stage-6 application implementation.
// Signatures and documentation are unchanged; only the SQLite factory
// line (which belongs to the implementation package) was removed.
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

abstract class ProductRepository {
  Future<void> save(Product product);

  /// Updates name, default price and active flag. Used by the Saved Names
  /// screen for rename, price edits and deactivate/reactivate.
  ///
  /// Changing how many smaller units fit in a bigger one (the pack factor
  /// chain) on a product that has stock keeps the count in the BIGGEST unit
  /// (owner decision 2026-12-13): 5 Carton stay 5 Carton and the stored
  /// smallest-unit stock is rescaled through the stock ledger as an
  /// adjustment by [actorUserId]. Reorder thresholds follow the same rule.
  Future<void> update(Product product, {String? actorUserId});

  Future<void> deactivate(String id);

  Future<void> reactivate(String id);

  /// Returns the product with its current [code] (stable SKU). If the product
  /// has no code, generates one (UUID-backed) and persists it.
  Future<String> ensureCode(String id);

  Future<Product?> getById(String id);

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

  Future<List<Product>> getAllActive();

  /// Deactivated names are kept for history; the Saved Names screen can
  /// bring them back instead of recreating them.
  Future<List<Product>> getAllInactive();
}
