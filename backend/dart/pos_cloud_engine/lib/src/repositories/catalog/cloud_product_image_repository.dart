import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';

import '../../api/cloud_api_client.dart';

class CloudProductImageRepository implements ProductImageRepository {
  final CloudApiClient _api;
  CloudProductImageRepository(this._api);

  @override
  Future<void> replaceImages({
    required String productId,
    required List<ProductImage> images,
  }) async {
    await _api.call('replace_product_images', {
      'product_id': productId,
      'images': [
        for (final image in images)
          {
            'image_id': image.imageId,
            'sort_order': image.sortOrder,
            'image_data': image.imageData,
            'created_at': image.createdAt,
          },
      ],
    });
  }

  @override
  Future<ProductImage?> getImage(String productId) async {
    final images = await listImages(productId);
    return images.isEmpty ? null : images.first;
  }

  @override
  Future<List<ProductImage>> listImages(String productId) async {
    final result = await _api.call('list_product_images', {
      'product_id': productId,
    });
    final raw = result['images'];
    if (raw is! List) return const [];
    return [
      for (final row in raw)
        if (row is Map)
          ProductImage(
            productId: row['product_id'] as String? ?? productId,
            imageId: row['image_id'] as String,
            sortOrder: (row['sort_order'] as num?)?.toInt() ?? 0,
            createdAt: row['created_at'] as String? ?? '',
            updatedAt: row['updated_at'] as String?,
            imageData: row['image_data'] as String?,
          ),
    ];
  }

  @override
  Future<void> deleteImage({
    required String productId,
    required String imageId,
  }) async {
    final remaining = (await listImages(productId))
        .where((image) => image.imageId != imageId)
        .toList();
    await replaceImages(
      productId: productId,
      images: [
        for (var i = 0; i < remaining.length; i++)
          ProductImage(
            productId: productId,
            imageId: remaining[i].imageId,
            sortOrder: i,
            createdAt: remaining[i].createdAt,
            updatedAt: remaining[i].updatedAt,
            imageData: remaining[i].imageData,
          ),
      ],
    );
  }

  @override
  Future<void> reorderImages({
    required String productId,
    required int fromSortOrder,
    required int toSortOrder,
  }) async {
    final images = await listImages(productId);
    if (fromSortOrder < 0 || fromSortOrder >= images.length ||
        toSortOrder < 0 || toSortOrder >= images.length) return;
    final moved = images.removeAt(fromSortOrder);
    images.insert(toSortOrder, moved);
    await replaceImages(
      productId: productId,
      images: [
        for (var i = 0; i < images.length; i++)
          ProductImage(
            productId: productId,
            imageId: images[i].imageId,
            sortOrder: i,
            createdAt: images[i].createdAt,
            updatedAt: images[i].updatedAt,
            imageData: images[i].imageData,
          ),
      ],
    );
  }
}
