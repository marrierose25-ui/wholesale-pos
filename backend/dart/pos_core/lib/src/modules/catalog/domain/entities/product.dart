import 'dart:convert';

import '../../../../shared/cost_math.dart';
import 'product_pack_unit.dart';

const Object _sentinel = Object();

class Product {
  final String id;
  final String name;
  final String code;
  final String? category;
  final String? weightText;
  final String? descriptionText;
  final String unit;

  /// Smaller units contained inside [unit], ordered biggest → smallest.
  /// [unit] itself is the biggest unit and the one prices are quoted per;
  /// every stored stock quantity is kept in milliunits of the smallest
  /// unit in the chain so fractional packs stay exact. Persisted as a
  /// JSON array in the `pack_units_json` column.
  final List<ProductPackUnit> packUnits;
  final int sellingPriceMinorUnits;
  final int? discountPriceMinorUnits;

  /// Purchase/cost price in minor units. Defaults to 0 for products created
  /// before the inventory foundation (and for saved-name rows that never
  /// carried a cost).
  final int boughtPriceMinorUnits;

  /// Workers' price per biggest unit in minor units. Stored on the product
  /// in Inventory and scaled to smaller sellable units by the unit chain.
  final int workersPriceMinorUnits;

  /// Weighted-average cost per smallest unit in milli-minor units
  /// (CostMath cost_mm scale), maintained by the stock posting paths and
  /// the server. NULL = unknown. Read-only for callers: the server is the
  /// authority and client product writes must not set it.
  final int? avgCostMm;

  /// Optional product photo as a base64 JPEG, compressed through the same
  /// pipeline as register proof photos. Null when the product has no image.
  final String? imageData;

  /// Stable UUID assigned when the image is first saved to product_images.
  /// Matches the composite PK (product_id, image_id) in the v34 schema.
  final String? imageId;
  final bool isActive;
  final DateTime createdAt;
  final DateTime updatedAt;

  Product({
    required this.id,
    required this.name,
    required this.code,
    this.category,
    this.weightText,
    this.descriptionText,
    required this.unit,
    this.packUnits = const [],
    required this.sellingPriceMinorUnits,
    this.discountPriceMinorUnits,
    this.boughtPriceMinorUnits = 0,
    this.workersPriceMinorUnits = 0,
    this.avgCostMm,
    this.imageData,
    this.imageId,
    this.isActive = true,
    required this.createdAt,
    required this.updatedAt,
  });

  Product copyWith({
    String? id,
    String? name,
    String? code,
    Object? category = _sentinel,
    Object? weightText = _sentinel,
    Object? descriptionText = _sentinel,
    String? unit,
    List<ProductPackUnit>? packUnits,
    int? sellingPriceMinorUnits,
    Object? discountPriceMinorUnits = _sentinel,
    int? boughtPriceMinorUnits,
    int? workersPriceMinorUnits,
    Object? avgCostMm = _sentinel,
    Object? imageData = _sentinel,
    Object? imageId = _sentinel,
    bool? isActive,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) => Product(
    id: id ?? this.id,
    name: name ?? this.name,
    code: code ?? this.code,
    category: category == _sentinel ? this.category : category as String?,
    weightText: weightText == _sentinel
        ? this.weightText
        : weightText as String?,
    descriptionText: descriptionText == _sentinel
        ? this.descriptionText
        : descriptionText as String?,
    unit: unit ?? this.unit,
    packUnits: packUnits ?? this.packUnits,
    sellingPriceMinorUnits:
        sellingPriceMinorUnits ?? this.sellingPriceMinorUnits,
    discountPriceMinorUnits: discountPriceMinorUnits == _sentinel ? this.discountPriceMinorUnits : discountPriceMinorUnits as int?,
    boughtPriceMinorUnits: boughtPriceMinorUnits ?? this.boughtPriceMinorUnits,
    workersPriceMinorUnits:
        workersPriceMinorUnits ?? this.workersPriceMinorUnits,
    avgCostMm: avgCostMm == _sentinel ? this.avgCostMm : avgCostMm as int?,
    imageData: imageData == _sentinel ? this.imageData : imageData as String?,
    imageId: imageId == _sentinel ? this.imageId : imageId as String?,
    isActive: isActive ?? this.isActive,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'name': name,
      'code': code,
      'category': category,
      'weight_text': weightText,
      'description_text': descriptionText,
      'unit': unit,
      'pack_units_json': packUnits.isEmpty
          ? null
          : jsonEncode([for (final u in packUnits) u.toMap()]),
      'selling_price_minor_units': sellingPriceMinorUnits,
      'discount_price_minor_units': discountPriceMinorUnits,
      'bought_price_minor_units': boughtPriceMinorUnits,
      'workers_price_minor_units': workersPriceMinorUnits,
      'avg_cost_mm': avgCostMm,
      'is_active': isActive ? 1 : 0,
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
      'image_id': imageId,
    };
  }

  factory Product.fromMap(Map<String, dynamic> map) {
    // `selling_price_minor_units` is bigint and `is_active` is a 0/1 integer in
    // both SQLite and Postgres, but the web JSON decoder can present either as a
    // `double`. Read through `num` so a cloud-hydrated saved name never throws.
    return Product(
      id: map['id'] as String,
      name: map['name'] as String,
      code: map['code'] as String? ?? '',
      category: map['category'] as String?,
      weightText: map['weight_text'] as String?,
      descriptionText: map['description_text'] as String?,
      unit: map['unit'] as String? ?? '',
      packUnits: _parsePackUnits(map['pack_units_json']),
      sellingPriceMinorUnits:
          (map['selling_price_minor_units'] as num?)?.toInt() ?? 0,
      discountPriceMinorUnits: (map['discount_price_minor_units'] as num?)?.toInt(),
      boughtPriceMinorUnits:
          (map['bought_price_minor_units'] as num?)?.toInt() ?? 0,
      workersPriceMinorUnits:
          (map['workers_price_minor_units'] as num?)?.toInt() ?? 0,
      avgCostMm: (map['avg_cost_mm'] as num?)?.toInt(),
      imageData: map['image_data'] as String?,
      imageId: map['image_id'] as String?,
      isActive: ((map['is_active'] as num?)?.toInt() ?? 1) == 1,
      createdAt: DateTime.parse(map['created_at'] as String),
      updatedAt: DateTime.parse(
        (map['updated_at'] as String?) ?? map['created_at'] as String,
      ),
    );
  }

  /// Number of sellable units: [unit] plus every entry in [packUnits].
  int get unitOptionCount => packUnits.length + 1;

  /// Label of sellable unit [index]: 0 is [unit] (biggest), indexes
  /// 1..n map onto [packUnits] in order (smallest last).
  String unitLabelAt(int index) =>
      index <= 0 ? unit : packUnits[index - 1].unit;

  /// Label of the unit directly above sellable unit [index], or null for
  /// the biggest unit itself.
  String? parentUnitLabelAt(int index) =>
      index <= 0 ? null : unitLabelAt(index - 1);

  /// Label of the smallest unit — the one every stored quantity is
  /// counted in.
  String get stockUnit => packUnits.isEmpty ? unit : packUnits.last.unit;

  /// `unit_factor_milliunits` for a quantity billed in sellable unit
  /// [index]: smallest-unit milliunits deducted per 1000 billed
  /// milliunits. The smallest unit always yields 1000; bigger units
  /// yield proportionally more (a carton of 12 pieces → 12000).
  ///
  /// Equivalently, this is the number of smallest-unit milliunits in one
  /// whole unit at [index], which is what stock-entry fields multiply by
  /// to reach stored milliunits.
  int unitFactorMilliunitsAt(int index) =>
      unitFactorMilliunitsForChain(index, packUnits);

  /// Chain math shared with repositories that only hold the raw
  /// `pack_units_json` value: [index] 0 is the biggest unit, indexes
  /// 1..n map onto [packUnits] in order.
  static int unitFactorMilliunitsForChain(
    int index,
    List<ProductPackUnit> packUnits,
  ) {
    final count = packUnits.length + 1;
    if (count <= 1) return 1000;
    final clamped = index.clamp(0, count - 1);
    // Walk up from the smallest unit: each level multiplies by how many
    // of it fit inside the unit above (factorMilliunits / 1000).
    var factor = 1000;
    for (var k = count - 1; k > clamped; k--) {
      // MU-06: a tiny factor (0.0001) would round a level to 0 and make
      // every bigger unit worth nothing; clamp each level to at least 1.
      factor = (factor * packUnits[k - 1].factorMilliunits + 500) ~/ 1000;
      if (factor < 1) factor = 1;
    }
    return factor;
  }

  /// Sell price per sellable unit [index] in minor units. Index 0 is
  /// [unit] (the biggest unit, quoted at [sellingPriceMinorUnits]);
  /// indexes 1..n use the pack unit's configured
  /// [ProductPackUnit.priceMinorUnits] when set, otherwise a proportional
  /// share of the biggest-unit price derived through the unit chain.
  int priceForUnitIndex(int index) {
    final count = unitOptionCount;
    if (count <= 1) return sellingPriceMinorUnits;
    final clamped = index.clamp(0, count - 1);
    if (clamped == 0) return sellingPriceMinorUnits;
    final configured = packUnits[clamped - 1].priceMinorUnits;
    if (configured != null) return configured;
    final perBilled = unitFactorMilliunitsAt(clamped);
    final perBiggest = unitFactorMilliunitsAt(0);
    if (perBiggest == 0) return 0;
    return (sellingPriceMinorUnits * perBilled + perBiggest ~/ 2) ~/ perBiggest;
  }

  /// Workers' price per sellable unit [index]. Index 0 is the biggest
  /// unit and carries [workersPriceMinorUnits]; smaller units take their
  /// proportional share of the same chain with round-half-up.
  int workersPriceForUnitIndex(int index) {
    if (unitOptionCount <= 1) return workersPriceMinorUnits;
    final clamped = index.clamp(0, unitOptionCount - 1);
    if (clamped == 0) return workersPriceMinorUnits;
    final perBiggest = unitFactorMilliunitsAt(0);
    if (perBiggest <= 0) return 0;
    return CostMath.scaleByRatio(
      workersPriceMinorUnits,
      unitFactorMilliunitsAt(clamped),
      perBiggest,
    );
  }

  /// Parses a `pack_units_json` column value tolerantly — repositories
  /// that work on raw rows use this instead of [Product.fromMap].
  static List<ProductPackUnit> packUnitsFromJson(Object? raw) =>
      _parsePackUnits(raw);

  /// Whole-unit breakdown of a stored stock quantity, biggest → smallest.
  /// Bigger units take as many whole units as fit; the smallest unit
  /// absorbs the remainder and may be fractional (e.g. 15.5 pieces).
  /// Each entry's `milliunits` is the amount expressed in that unit.
  /// A zero quantity yields a single zero entry in the stock unit.
  List<({int milliunits, String unit})> decomposeStock(int smallestMilliunits) {
    final negative = smallestMilliunits < 0;
    var remaining = smallestMilliunits.abs();
    final parts = <({int milliunits, String unit})>[];
    for (var i = 0; i < unitOptionCount - 1; i++) {
      final perUnit = unitFactorMilliunitsAt(i);
      if (perUnit <= 0) continue;
      final count = remaining ~/ perUnit;
      if (count > 0) {
        parts.add((milliunits: count * 1000, unit: unitLabelAt(i)));
        remaining -= count * perUnit;
      }
    }
    if (remaining > 0 || parts.isEmpty) {
      parts.add((milliunits: remaining, unit: stockUnit));
    }
    if (negative) {
      return [for (final p in parts) (milliunits: -p.milliunits, unit: p.unit)];
    }
    return parts;
  }

  /// "1 Carton + 3.5 Pieces" style breakdown of a stored stock quantity.
  /// Single-unit products render as a plain "30 kg".
  String formatStockBreakdown(int smallestMilliunits) {
    if (unitOptionCount == 1) {
      return '${_milliToString(smallestMilliunits)} $unit';
    }
    final negative = smallestMilliunits < 0;
    final magnitude = negative ? -smallestMilliunits : smallestMilliunits;
    final parts = [
      for (final p in decomposeStock(magnitude))
        '${_milliToString(p.milliunits)} ${p.unit}',
    ];
    final text = parts.join(' + ');
    if (!negative) return text;
    return parts.length == 1 ? '-$text' : '-($text)';
  }

  /// Milliunits → short decimal ("1.5"), trailing zeros dropped. Mirrors
  /// `MoneyUtils.milliunitsToString` in pos_contracts, which pos_core
  /// cannot depend on.
  static String _milliToString(int milliunits) {
    final isNegative = milliunits < 0;
    final absValue = milliunits.abs();
    final whole = absValue ~/ 1000;
    var fraction = (absValue % 1000).toString().padLeft(3, '0');
    while (fraction.length > 1 && fraction.endsWith('0')) {
      fraction = fraction.substring(0, fraction.length - 1);
    }
    final formatted = fraction == '0' ? '$whole' : '$whole.$fraction';
    return isNegative ? '-$formatted' : formatted;
  }

  /// Tolerant reader: a malformed or absent JSON blob yields no pack units
  /// rather than failing the whole product hydration.
  static List<ProductPackUnit> _parsePackUnits(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final entry in decoded)
          if (entry is Map<String, dynamic> &&
              (entry['unit'] as String? ?? '').trim().isNotEmpty &&
              ((entry['factor_milliunits'] as num?)?.toInt() ?? 0) > 0)
            ProductPackUnit.fromMap(entry),
      ];
    } catch (_) {
      return const [];
    }
  }
}
