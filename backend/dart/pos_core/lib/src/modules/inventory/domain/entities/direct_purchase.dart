/// Direct Purchase domain: an immediate buy-and-stock transaction that
/// skips the purchase-order lifecycle entirely.
///
/// A [DirectPurchase] is immutable once posted: its stock effect lives in
/// the linked stock operation's PURCHASE_RECEIPT movements, written in the
/// same transaction as the purchase rows. Money is integer minor units and
/// quantities are integer milliunits — never floating point.
///
/// Unlike [PurchaseReceipt], a direct purchase has no supplier and no
/// order: the buyer picks the receiving store, pays by a recorded method
/// (CASH / BANK / LOAN, the same vocabulary sales use) and the stock lands
/// in one atomic commit.
library;

/// One immutable direct-purchase transaction. [storeId] is where the stock
/// landed; [paymentMethod] records how it was settled; [status] is 'POSTED'
/// for every purchase this release can create (kept as a column so future
/// history screens have a stable field to render).
class DirectPurchase {
  final String id;
  final String storeId;
  final String paymentMethod;
  final String? notes;
  final String status;
  final String purchasedBy;
  final DateTime purchasedAt;
  final DateTime createdAt;
  final List<DirectPurchaseLine> lines;

  const DirectPurchase({
    required this.id,
    required this.storeId,
    required this.paymentMethod,
    this.notes,
    required this.status,
    required this.purchasedBy,
    required this.purchasedAt,
    required this.createdAt,
    this.lines = const [],
  });

  /// Grand total in minor units across all lines, priced at each line's
  /// snapshotted unit cost.
  int get totalMinorUnits => lines.fold(
        0,
        (sum, l) => sum + l.lineTotalMinorUnits,
      );

  factory DirectPurchase.fromMap(Map<String, dynamic> map) => DirectPurchase(
        id: map['id'] as String,
        storeId: map['store_id'] as String,
        paymentMethod: map['payment_method'] as String,
        notes: map['notes'] as String?,
        status: (map['status'] as String?) ?? 'POSTED',
        purchasedBy: map['purchased_by'] as String,
        purchasedAt: DateTime.parse(map['purchased_at'] as String),
        createdAt: DateTime.parse(map['created_at'] as String),
      );
}

/// One purchased product line. [productName] and [unit] are snapshots taken
/// at post time so purchase history still renders correctly after the
/// catalogue product is renamed or re-unitized.
class DirectPurchaseLine {
  final String id;
  final String purchaseId;
  final int lineNo;
  final String productId;
  final String productName;
  final String unit;
  final int quantityMilliunits;
  final int unitCostMinorUnits;

  /// Smallest-unit milliunits per 1000 billed-unit milliunits, snapshotted
  /// at post time (same semantics as `sale_items.unit_factor_milliunits`).
  /// Null on rows written before multi-unit purchasing existed — those were
  /// always billed in the product's biggest unit.
  final int? unitFactorMilliunits;

  const DirectPurchaseLine({
    required this.id,
    required this.purchaseId,
    required this.lineNo,
    required this.productId,
    required this.productName,
    required this.unit,
    required this.quantityMilliunits,
    required this.unitCostMinorUnits,
    this.unitFactorMilliunits,
  });

  /// Line total in minor units: milliunits x minor-units-per-unit / 1000,
  /// rounded half-up — the same exact integer convention as
  /// MoneyUtils.tryLineTotalMinorUnits (reimplemented here because pos_core
  /// sits below pos_contracts in the dependency graph).
  int get lineTotalMinorUnits =>
      (quantityMilliunits * unitCostMinorUnits + 500) ~/ 1000;

  factory DirectPurchaseLine.fromMap(Map<String, dynamic> map) =>
      DirectPurchaseLine(
        id: map['id'] as String,
        purchaseId: map['purchase_id'] as String,
        lineNo: (map['line_no'] as num).toInt(),
        productId: map['product_id'] as String,
        productName: map['product_name'] as String,
        unit: map['unit'] as String,
        quantityMilliunits: (map['quantity_milliunits'] as num).toInt(),
        unitCostMinorUnits: (map['unit_cost_minor_units'] as num).toInt(),
        unitFactorMilliunits: (map['unit_factor_milliunits'] as num?)
            ?.toInt(),
      );
}

/// Caller-supplied purchase input: which product, how much of it, and the
/// unit price paid. The unit and product-name snapshots are resolved by the
/// repository from the catalogue at post time — never trusted from the UI.
class DirectPurchaseLineInput {
  final String productId;
  final int quantityMilliunits;
  final int unitCostMinorUnits;

  /// Optional billed-unit selector: smallest-unit milliunits per 1000
  /// billed-unit milliunits, matching one of the product's configured unit
  /// chain factors. Null bills in the product's biggest unit — the
  /// historical default.
  final int? unitFactorMilliunits;

  const DirectPurchaseLineInput({
    required this.productId,
    required this.quantityMilliunits,
    required this.unitCostMinorUnits,
    this.unitFactorMilliunits,
  });

  Map<String, dynamic> toJson() => {
        'product_id': productId,
        'quantity_milliunits': quantityMilliunits,
        'unit_cost_minor_units': unitCostMinorUnits,
        if (unitFactorMilliunits != null)
          'unit_factor_milliunits': unitFactorMilliunits,
      };

  static DirectPurchaseLineInput? fromJson(Map<String, dynamic> json) {
    final productId = json['product_id'];
    final qty = json['quantity_milliunits'];
    final cost = json['unit_cost_minor_units'];
    final factor = json['unit_factor_milliunits'];
    if (productId is! String ||
        productId.isEmpty ||
        qty is! int ||
        cost is! int ||
        (factor != null && factor is! int)) {
      return null;
    }
    return DirectPurchaseLineInput(
      productId: productId,
      quantityMilliunits: qty,
      unitCostMinorUnits: cost,
      unitFactorMilliunits: factor as int?,
    );
  }
}

/// A durably recorded direct-purchase intent: the exact
/// [DirectPurchaseRepository.createPurchase] request, persisted BEFORE the
/// first submit attempt so an application restart can still recognize or
/// retry it. [purchaseId] is the idempotency key — a retry through
/// `createPurchase` with this intent converges on the same transaction.
class PendingDirectPurchase {
  final String purchaseId;
  final String storeId;
  final String paymentMethod;
  final String? notes;
  final String userId;
  final List<DirectPurchaseLineInput> lines;
  final DateTime createdAt;

  const PendingDirectPurchase({
    required this.purchaseId,
    required this.storeId,
    required this.paymentMethod,
    required this.userId,
    required this.lines,
    required this.createdAt,
    this.notes,
  });

  Map<String, dynamic> toJson() => {
        'purchase_id': purchaseId,
        'store_id': storeId,
        'payment_method': paymentMethod,
        if (notes != null) 'notes': notes,
        'user_id': userId,
        'lines': [for (final l in lines) l.toJson()],
        'created_at': createdAt.toIso8601String(),
      };

  static PendingDirectPurchase? fromJson(Map<String, dynamic> json) {
    try {
      final purchaseId = json['purchase_id'];
      final storeId = json['store_id'];
      final method = json['payment_method'];
      final userId = json['user_id'];
      final created = json['created_at'];
      final notes = json['notes'];
      final rawLines = json['lines'];
      if (purchaseId is! String ||
          purchaseId.isEmpty ||
          storeId is! String ||
          storeId.isEmpty ||
          method is! String ||
          method.isEmpty ||
          userId is! String ||
          userId.isEmpty ||
          created is! String ||
          (notes != null && notes is! String) ||
          rawLines is! List ||
          rawLines.isEmpty) {
        return null;
      }
      final parsed = DateTime.tryParse(created);
      if (parsed == null) return null;
      final lines = <DirectPurchaseLineInput>[];
      for (final item in rawLines) {
        final line = item is Map<String, dynamic>
            ? DirectPurchaseLineInput.fromJson(item)
            : null;
        if (line == null) return null;
        lines.add(line);
      }
      return PendingDirectPurchase(
        purchaseId: purchaseId,
        storeId: storeId,
        paymentMethod: method,
        notes: notes as String?,
        userId: userId,
        lines: lines,
        createdAt: parsed,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Outcome of [DirectPurchaseRepository.recoverPendingPurchases]: every
/// durable intent resolved against committed state.
class DirectPurchaseRecovery {
  /// Intents whose purchase already committed — recognized as done, their
  /// records dropped. Exactly one transaction exists per entry.
  final List<DirectPurchase> committed;

  /// Intents whose transaction never committed — safe to retry through
  /// `createPurchase` with the same purchaseId and payload.
  final List<PendingDirectPurchase> pending;

  const DirectPurchaseRecovery({
    this.committed = const [],
    this.pending = const [],
  });
}
