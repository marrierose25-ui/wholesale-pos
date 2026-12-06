/// A product category — free-text label, persisted on the product row.
/// Categories are managed through the [AppBackend] catalog UI. The special
/// value `Other` may be deleted; its products are reassigned to null (unassigned)
/// without deleting the products themselves.

class ProductCategory {
  final String id;
  final String name;
  final bool archived;
  final DateTime createdAt;
  final DateTime? updatedAt;

  const ProductCategory({
    required this.id,
    required this.name,
    required this.archived,
    required this.createdAt,
    this.updatedAt,
  });

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'archived': archived ? 1 : 0,
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt?.toIso8601String(),
    };
  }

  factory ProductCategory.fromMap(Map<String, dynamic> map) => ProductCategory(
    id: map['id'] as String,
    name: map['name'] as String,
    archived: (map['archived'] as num).toInt() == 1,
    createdAt: DateTime.parse(map['created_at'] as String),
    updatedAt: map['updated_at'] == null
        ? null
        : DateTime.parse(map['updated_at'] as String),
  );
}
