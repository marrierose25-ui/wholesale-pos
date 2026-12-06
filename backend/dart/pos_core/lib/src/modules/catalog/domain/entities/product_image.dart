/// A single ordered product image. Products may have up to 5 images, indexed
/// by sort_order (0 = primary/hero, 1–4 = supplementary). The primary image
/// is preserved on rebuild; extra images beyond 5 are truncated.

class ProductImage {
  final String productId;
  final String
  imageId; // stable UUID; 'primary' for the existing JPEG on rebuild
  final int sortOrder; // 0 = primary, 1..4 = supplementary
  final String createdAt;
  final String? updatedAt;
  final String? imageData;

  const ProductImage({
    required this.productId,
    required this.imageId,
    required this.sortOrder,
    required this.createdAt,
    this.updatedAt,
    this.imageData,
  });

  Map<String, dynamic> toMap() {
    return {
      'product_id': productId,
      'image_id': imageId,
      'sort_order': sortOrder,
      'created_at': createdAt,
      'updated_at': updatedAt,
      'image_data': imageData,
    };
  }

  factory ProductImage.fromMap(Map<String, dynamic> map) => ProductImage(
    productId: map['product_id'] as String,
    imageId: map['image_id'] as String,
    sortOrder: (map['sort_order'] as num).toInt(),
    createdAt: map['created_at'] as String,
    updatedAt: map['updated_at'] as String?,
    imageData: map['image_data'] as String?,
  );
}
