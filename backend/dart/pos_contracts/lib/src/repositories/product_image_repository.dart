import 'package:pos_core/catalog.dart';

abstract class ProductImageRepository {
  /// Saves an image for [productId]. [imageId] is a stable UUID assigned by the
  /// caller; sortOrder 0 is the primary/hero image. When a product already has
  /// 5 images, the oldest supplementary image (sortOrder > 0) is evicted.
  Future<void> saveImage({
    required String productId,
    required String imageId,
    required int sortOrder,
    required String createdAt,
  });

  /// Returns the image record for [productId], or null if none exists.
  Future<ProductImage?> getImage(String productId);

  /// Lists all images for [productId], sorted by sortOrder.
  Future<List<ProductImage>> listImages(String productId);

  /// Deletes an image by [imageId]. The primary image (sortOrder=0) can only
  /// be deleted if the product has supplementary images to reorder.
  Future<void> deleteImage(String imageId);

  /// Reorders images: moves the image at [fromSortOrder] to [toSortOrder].
  Future<void> reorderImages({
    required String productId,
    required int fromSortOrder,
    required int toSortOrder,
  });
}
