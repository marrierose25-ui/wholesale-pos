import 'package:pos_contracts/pos_contracts.dart';
import 'package:uuid/uuid.dart';

import '../../api/cloud_api_client.dart';

import 'package:pos_core/catalog.dart';

/// Web/PWA [ProductRepository] over the `pos-api` Edge Function.
///
/// Implements the exact M1 interface the Saved Names screens depend on, so a
/// screen is agnostic to whether it is talking to local SQLite or the cloud.
/// Server rows reuse [Product.fromMap] because `pos_products` stores the same
/// column names the local `products` table does.
class CloudProductRepository implements ProductRepository {
  final CloudApiClient _api;

  CloudProductRepository(this._api);

  @override
  Future<String> ensureCode(String id) async {
    final product = await getById(id);
    if (product == null) throw Exception('Product not found.');
    final code = product.code;
    if (code.isNotEmpty) return code;
    // No server action mints codes; the UUID stand-in matches the native
    // engine's rule and rides the update like any other field.
    final generated = const Uuid().v4();
    final map = product.toMap()..['code'] = generated;
    await _api.call('update_product', {'product': map});
    return generated;
  }

  @override
  Never setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) => _unsupported();

  @override
  Never reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) => _unsupported();

  Never _unsupported() => throw UnsupportedError(
    'Stock ledger operations sync through the offline outbox; '
    'direct cloud access is not supported.',
  );

  @override
  Future<void> save(Product product) async {
    await _api.call('save_product', {'product': product.toMap()});
  }

  @override
  Future<void> update(Product product, {String? actorUserId}) async {
    // The server rescales stock itself for the signed-in user.
    await _api.call('update_product', {'product': product.toMap()});
  }

  @override
  Future<void> deactivate(String id) async {
    await _api.call('deactivate_product', {'id': id});
  }

  @override
  Future<void> reactivate(String id) async {
    await _api.call('reactivate_product', {'id': id});
  }

  @override
  Future<Product?> getById(String id) async {
    // No dedicated fetch action; a single saved name is rare, so scan both
    // buckets. Active names vastly outnumber deactivated ones.
    for (final product in [
      ...await getAllActive(),
      ...await getAllInactive(),
    ]) {
      if (product.id == id) return product;
    }
    return null;
  }

  @override
  Future<List<Product>> getAllActive() async {
    return _list({});
  }

  @override
  Future<List<Product>> getAllInactive() async {
    return _list({'inactive': true});
  }

  Future<List<Product>> _list(Map<String, dynamic> body) async {
    final json = await _api.call('list_products', body);
    final rows = json['products'];
    if (rows is! List) return const [];
    return rows.whereType<Map<String, dynamic>>().map(Product.fromMap).toList();
  }
}
