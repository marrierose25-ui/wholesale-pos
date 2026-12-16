/// A POS credit customer: the party a sale's loan (credit) portion is
/// booked against, and the account repayments are collected on.
///
/// Distinct from the tenant `customers` table (the shop's own record) and
/// from `picklist_customers` (the warehouse delivery directory) — this is
/// the till-side receivables directory. [phone] is an optional contact
/// hint; matching is always by [id], never by name.
class PosCustomer {
  final String id;
  final String name;
  final String? phone;
  final String? notes;
  final int? customerNo;
  final DateTime createdAt;
  final DateTime? updatedAt;
  final DateTime? deletedAt;

  const PosCustomer({
    required this.id,
    required this.name,
    this.phone,
    this.notes,
    this.customerNo,
    required this.createdAt,
    this.updatedAt,
    this.deletedAt,
  });

  bool get isDeleted => deletedAt != null;

  /// Offline-created customers show "New" until the server assigns a number.
  String get numberLabel => customerNo == null
      ? 'New'
      : 'C-${customerNo!.toString().padLeft(4, '0')}';

  /// True when [query] matches this customer's number label or digits
  /// (for example "C-0005", "0005" and "5").
  bool matchesNumberQuery(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return true;
    if (numberLabel.toLowerCase().contains(q)) return true;
    final no = customerNo;
    return no != null && no.toString().contains(q);
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'phone': phone,
    'notes': notes,
    'customer_no': customerNo,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt?.toIso8601String(),
    'deleted_at': deletedAt?.toIso8601String(),
  };

  factory PosCustomer.fromMap(Map<String, dynamic> map) => PosCustomer(
    id: map['id'] as String,
    name: map['name'] as String,
    phone: map['phone'] as String?,
    notes: map['notes'] as String?,
    customerNo: (map['customer_no'] as num?)?.toInt(),
    createdAt: DateTime.parse(map['created_at'] as String),
    updatedAt: map['updated_at'] == null
        ? null
        : DateTime.parse(map['updated_at'] as String),
    deletedAt: map['deleted_at'] == null
        ? null
        : DateTime.parse(map['deleted_at'] as String),
  );
}
