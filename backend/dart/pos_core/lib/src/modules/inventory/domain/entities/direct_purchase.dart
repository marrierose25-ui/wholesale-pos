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
///
/// Round 4 G1: a posted purchase CAN be edited once (an owner correction of
/// a mis-entered purchase) through `editPurchase` — the correction is a new
/// [PurchaseRevision] plus an ADJUSTMENT stock operation, never a rewrite
/// of history.
library;

import 'dart:convert';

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

  /// Round 4 G1: when the purchase was last corrected through
  /// `editPurchase` (null = never edited) and how many edits it has.
  /// Old rows read as never-edited / 0.
  final DateTime? editedAt;
  final int editCount;

  /// Round 6 M13: the void request and its decision. [voidStatus] is null,
  /// 'PENDING', 'APPROVED' or 'REJECTED'; [status] turns 'VOIDED' with an
  /// approval and the purchase then counts nowhere.
  final String? voidStatus;
  final String? voidRequestId;
  final String? voidReason;
  final String? voidRequestedBy;
  final DateTime? voidRequestedAt;
  final String? voidDecidedBy;
  final DateTime? voidDecidedAt;

  /// Display names, resolved when read and never stored.
  final String? purchasedByName;
  final String? voidRequestedByName;
  final String? voidDecidedByName;
  final List<DirectPurchaseLine> lines;

  bool get isVoided => status == 'VOIDED';
  bool get isVoidPending => !isVoided && voidStatus == 'PENDING';

  const DirectPurchase({
    required this.id,
    required this.storeId,
    required this.paymentMethod,
    this.notes,
    required this.status,
    required this.purchasedBy,
    required this.purchasedAt,
    required this.createdAt,
    this.editedAt,
    this.editCount = 0,
    this.voidStatus,
    this.voidRequestId,
    this.voidReason,
    this.voidRequestedBy,
    this.voidRequestedAt,
    this.voidDecidedBy,
    this.voidDecidedAt,
    this.purchasedByName,
    this.voidRequestedByName,
    this.voidDecidedByName,
    this.lines = const [],
  });

  /// Grand total in minor units across all lines, priced at each line's
  /// snapshotted unit cost.
  int get totalMinorUnits => lines.fold(
        0,
        (sum, l) => sum + l.lineTotalMinorUnits,
      );

  factory DirectPurchase.fromMap(
    Map<String, dynamic> map, {
    List<DirectPurchaseLine> lines = const [],
  }) => DirectPurchase(
        id: map['id'] as String,
        storeId: map['store_id'] as String,
        paymentMethod: map['payment_method'] as String,
        notes: map['notes'] as String?,
        status: (map['status'] as String?) ?? 'POSTED',
        purchasedBy: map['purchased_by'] as String,
        purchasedAt: DateTime.parse(map['purchased_at'] as String),
        createdAt: DateTime.parse(map['created_at'] as String),
        editedAt: map['edited_at'] == null
            ? null
            : DateTime.parse(map['edited_at'] as String),
        editCount: (map['edit_count'] as num?)?.toInt() ?? 0,
        voidStatus: map['void_status'] as String?,
        voidRequestId: map['void_request_id'] as String?,
        voidReason: map['void_reason'] as String?,
        voidRequestedBy: map['void_requested_by'] as String?,
        voidRequestedAt: DateTime.tryParse('${map['void_requested_at']}'),
        voidDecidedBy: map['void_decided_by'] as String?,
        voidDecidedAt: DateTime.tryParse('${map['void_decided_at']}'),
        purchasedByName: map['purchased_by_name'] as String?,
        voidRequestedByName: map['void_requested_by_name'] as String?,
        voidDecidedByName: map['void_decided_by_name'] as String?,
        lines: lines,
      );
}

/// Round 6 M13: can this purchase be taken back? Blocked only when its store
/// holds less of a product than the purchase brought.
class PurchaseVoidCheck {
  final List<PurchaseVoidLine> lines;

  /// The sales and fakturs that took the short products since the purchase,
  /// newest first. Empty when nothing is short.
  final List<PurchaseVoidTaker> takers;

  const PurchaseVoidCheck({required this.lines, this.takers = const []});

  bool get isBlocked => lines.any((l) => l.shortMilliunits > 0);

  factory PurchaseVoidCheck.fromMap(Map<String, dynamic> map) {
    List<Map<String, dynamic>> maps(Object? raw) => [
      for (final r in (raw as List? ?? const []))
        Map<String, dynamic>.from(r as Map),
    ];
    return PurchaseVoidCheck(
      lines: [for (final m in maps(map['lines'])) PurchaseVoidLine.fromMap(m)],
      takers: [
        for (final m in maps(map['takers'])) PurchaseVoidTaker.fromMap(m),
      ],
    );
  }
}

/// One product of the purchase. Quantities are smallest-unit milliunits;
/// [unit] and [unitFactorMilliunits] are the unit the purchase billed in.
class PurchaseVoidLine {
  final String productId;
  final String productName;
  final String unit;
  final int unitFactorMilliunits;
  final int boughtMilliunits;
  final int onHandMilliunits;

  const PurchaseVoidLine({
    required this.productId,
    required this.productName,
    required this.unit,
    required this.unitFactorMilliunits,
    required this.boughtMilliunits,
    required this.onHandMilliunits,
  });

  int get shortMilliunits => boughtMilliunits > onHandMilliunits
      ? boughtMilliunits - onHandMilliunits
      : 0;

  factory PurchaseVoidLine.fromMap(Map<String, dynamic> m) => PurchaseVoidLine(
    productId: m['product_id'] as String,
    productName: m['product_name'] as String,
    unit: m['unit'] as String,
    unitFactorMilliunits: (m['unit_factor_milliunits'] as num).toInt(),
    boughtMilliunits: (m['bought_milliunits'] as num).toInt(),
    onHandMilliunits: (m['on_hand_milliunits'] as num).toInt(),
  );
}

class PurchaseVoidTaker {
  /// 'SALE' or 'FAKTUR'.
  final String kind;
  final String id;

  /// The receipt number or the faktur number (F-00012).
  final String reference;
  final String customerName;
  final DateTime createdAt;
  final String productId;
  final String productName;

  /// Smallest-unit milliunits still with the customer.
  final int quantityMilliunits;

  const PurchaseVoidTaker({
    required this.kind,
    required this.id,
    required this.reference,
    required this.customerName,
    required this.createdAt,
    required this.productId,
    required this.productName,
    required this.quantityMilliunits,
  });

  factory PurchaseVoidTaker.fromMap(Map<String, dynamic> m) =>
      PurchaseVoidTaker(
        kind: m['kind'] as String,
        id: m['id'] as String,
        reference: m['reference'] as String,
        customerName: m['customer_name'] as String,
        createdAt: DateTime.parse(m['created_at'] as String),
        productId: m['product_id'] as String,
        productName: m['product_name'] as String,
        quantityMilliunits: (m['quantity_milliunits'] as num).toInt(),
      );
}

/// Thrown by every void path when goods of the purchase have already left.
class PurchaseVoidBlocked implements Exception {
  final PurchaseVoidCheck check;
  const PurchaseVoidBlocked(this.check);

  @override
  String toString() {
    final short = check.lines.firstWhere((l) => l.shortMilliunits > 0);
    return "This purchase can't be voided. Some of its ${short.productName} "
        'is already sold.';
  }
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

  /// Round 4 H1: the workers' price per BILLED unit of this line,
  /// snapshotted at post/edit time. Null on old rows — treated as 0.
  final int? workersPriceMinorUnits;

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
    this.workersPriceMinorUnits,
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
        workersPriceMinorUnits: (map['workers_price_minor_units'] as num?)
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

  /// Optional workers' price per billed unit. When null the repository
  /// snapshots the product's CURRENT workers' price scaled to the billed
  /// unit at post/edit time (Round 4 H1).
  final int? workersPriceMinorUnits;

  const DirectPurchaseLineInput({
    required this.productId,
    required this.quantityMilliunits,
    required this.unitCostMinorUnits,
    this.unitFactorMilliunits,
    this.workersPriceMinorUnits,
  });

  Map<String, dynamic> toJson() => {
        'product_id': productId,
        'quantity_milliunits': quantityMilliunits,
        'unit_cost_minor_units': unitCostMinorUnits,
        if (unitFactorMilliunits != null)
          'unit_factor_milliunits': unitFactorMilliunits,
        if (workersPriceMinorUnits != null)
          'workers_price_minor_units': workersPriceMinorUnits,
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

/// Round 4 G1: one immutable purchase-edit revision. The old and new line
/// sets are stored as JSON row maps (the same shape `direct_purchase_lines`
/// rows serialize to), so the "Changes" tab can render old -> new per line
/// even after the product has been renamed. [revisionNo] counts edits of
/// the purchase (1 = first edit).
class PurchaseRevision {
  final String id;
  final String purchaseId;
  final int revisionNo;
  final String oldLinesJson;
  final String newLinesJson;
  final String? oldStoreId;
  final String? newStoreId;
  final String editedBy;
  final DateTime createdAt;

  const PurchaseRevision({
    required this.id,
    required this.purchaseId,
    required this.revisionNo,
    required this.oldLinesJson,
    required this.newLinesJson,
    this.oldStoreId,
    this.newStoreId,
    required this.editedBy,
    required this.createdAt,
  });

  /// The stored line row maps, parsed. Unparseable JSON yields an empty
  /// list rather than throwing — history must still render.
  List<Map<String, dynamic>> oldLines() => _lines(oldLinesJson);
  List<Map<String, dynamic>> newLines() => _lines(newLinesJson);

  static List<Map<String, dynamic>> _lines(String json) {
    try {
      final decoded = jsonDecode(json);
      return decoded is List
          ? [for (final e in decoded) if (e is Map) Map<String, dynamic>.from(e)]
          : const [];
    } catch (_) {
      return const [];
    }
  }
}
