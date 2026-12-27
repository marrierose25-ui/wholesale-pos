/// The shop's optional print header: name, phone, address, TIN, footer note
/// and a small base64 PNG logo, and the shop's bank list. Every field is
/// optional. One row at most, always id `shop`.
class ShopProfile {
  final String id;
  final String? name;
  final String? phone;
  final String? address;
  final String? tin;
  final String? footerNote;
  final String? logoBase64;

  /// The banks the shop is paid through, as the owner typed them.
  final List<String> banks;
  final DateTime updatedAt;
  final String? updatedBy;

  const ShopProfile({
    this.id = 'shop',
    this.name,
    this.phone,
    this.address,
    this.tin,
    this.footerNote,
    this.logoBase64,
    this.banks = const [],
    required this.updatedAt,
    this.updatedBy,
  });

  ShopProfile copyWith({List<String>? banks}) => ShopProfile(
    id: id,
    name: name,
    phone: phone,
    address: address,
    tin: tin,
    footerNote: footerNote,
    logoBase64: logoBase64,
    banks: banks ?? this.banks,
    updatedAt: updatedAt,
    updatedBy: updatedBy,
  );

  /// Nothing to print in the header.
  bool get isEmpty =>
      (name ?? '').trim().isEmpty &&
      (phone ?? '').trim().isEmpty &&
      (address ?? '').trim().isEmpty &&
      (tin ?? '').trim().isEmpty &&
      (footerNote ?? '').trim().isEmpty &&
      (logoBase64 ?? '').trim().isEmpty;

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'phone': phone,
    'address': address,
    'tin': tin,
    'footer_note': footerNote,
    'logo_base64': logoBase64,
    'banks': banks.isEmpty ? null : banks.join('\n'),
    'updated_at': updatedAt.toIso8601String(),
    'updated_by': updatedBy,
  };

  factory ShopProfile.fromMap(Map<String, dynamic> map) => ShopProfile(
    id: (map['id'] as String?) ?? 'shop',
    name: map['name'] as String?,
    phone: map['phone'] as String?,
    address: map['address'] as String?,
    tin: map['tin'] as String?,
    footerNote: map['footer_note'] as String?,
    logoBase64: map['logo_base64'] as String?,
    banks: [
      for (final b in (map['banks'] as String? ?? '').split('\n'))
        if (b.trim().isNotEmpty) b.trim(),
    ],
    updatedAt:
        DateTime.tryParse(map['updated_at'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0),
    updatedBy: map['updated_by'] as String?,
  );
}
