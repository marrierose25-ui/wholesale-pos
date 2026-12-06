import 'package:pos_core/catalog.dart';

abstract class ProductImageRepository {
  /// Replaces the complete ordered image set. Implementations enforce the
  /// five-image limit and represent removals as sync-safe tombstones.
  /// Sort order must be contiguous beginning at zero.
  Future<void> replaceImages({
    required String productId,
    required List<ProductImage> images,
  });

  /// Returns the image record for [productId], or null if none exists.
  Future<ProductImage?> getImage(String productId);

  /// Lists all images for [productId], sorted by sortOrder.
  Future<List<ProductImage>> listImages(String productId);

  /// Deletes one image using its composite product/image identity.
  Future<void> deleteImage({
    required String productId,
    required String imageId,
  });

  /// Reorders images: moves the image at [fromSortOrder] to [toSortOrder].
  Future<void> reorderImages({
    required String productId,
    required int fromSortOrder,
    required int toSortOrder,
  });
}
