import '../../../catalog/domain/entities/product.dart';

class PosSellableStore {
  final String id;
  final String name;

  /// F1: sales drawn from this store are collect-later with take-now 0 —
  /// the warehouse picks first and ticking the picklist records the PICKUP.
  final bool autoPicklist;

  const PosSellableStore({
    required this.id,
    required this.name,
    this.autoPicklist = false,
  });
}

class PosInventoryProductMatch {
  final Product product;
  final String storeId;
  final String storeName;
  final int onHandMilliunits;

  const PosInventoryProductMatch({
    required this.product,
    required this.storeId,
    required this.storeName,
    required this.onHandMilliunits,
  });
}

abstract interface class PosInventoryRepository {
  Future<List<PosSellableStore>> getSellableStores();

  Future<List<PosInventoryProductMatch>> searchProducts({
    required String storeId,
    required String query,
    int limit = 20,
  });
}
