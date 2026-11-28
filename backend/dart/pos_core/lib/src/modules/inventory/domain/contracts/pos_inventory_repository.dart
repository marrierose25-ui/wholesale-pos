import '../../../catalog/domain/entities/product.dart';

class PosSellableStore {
  final String id;
  final String name;

  const PosSellableStore({required this.id, required this.name});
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
