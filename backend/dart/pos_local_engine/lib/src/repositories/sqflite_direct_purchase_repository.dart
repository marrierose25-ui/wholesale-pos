import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'pending_direct_purchases.dart';
import 'stock_posting.dart';

/// SQLite [DirectPurchaseRepository].
///
/// [createPurchase] is the single atomic boundary for a direct purchase:
/// in ONE transaction it writes the purchase, its lines (with product
/// name/unit snapshots), a POSTED `stock_operations` header of kind
/// PURCHASE_RECEIPT, the immutable PURCHASE_RECEIPT movements, the
/// `store_inventory` balance updates, audit rows and the sync outbox
/// entry. Any failure rolls everything back — a purchase can never exist
/// without its stock having moved, and the purchase aggregate is the SOLE
/// outbox owner for that posting (no separate stock_operation event is
/// enqueued).
///
/// Idempotency: callers may pass [purchaseId]; a repeated post with the
/// same id returns the existing purchase. The confirm screen generates one
/// id per draft so retries and double-taps converge. Movement ids are
/// deterministic (`{operationId}:mv:{seq}`) so cloud replay converges.
class SqfliteDirectPurchaseRepository implements DirectPurchaseRepository {
  final Database _db;

  SqfliteDirectPurchaseRepository(this._db);

  static const _uuid = Uuid();
  final StockPosting _posting = StockPosting(_uuid);

  static const _paymentMethods = {'CASH', 'BANK', 'LOAN'};

  @override
  Future<DirectPurchase> createPurchase({
    required String storeId,
    required String paymentMethod,
    required List<DirectPurchaseLineInput> lines,
    String? notes,
    String? purchaseId,
    required String userId,
  }) async {
    if (lines.isEmpty) {
      throw Exception('A purchase needs at least one line.');
    }
    final method = paymentMethod.trim().toUpperCase();
    if (!_paymentMethods.contains(method)) {
      throw Exception('Unknown payment method.');
    }

    // Durable intent BEFORE the transaction opens: if the app dies between
    // commit and the UI acknowledgement, restart recovery can still tell a
    // committed purchase (same id exists) from one that never posted, and a
    // retry reuses this exact id and payload. The record is NOT cleared
    // here — it survives commit on purpose and is resolved by
    // [recoverPendingPurchases] or [discardPendingPurchase].
    final purchaseDbId = purchaseId ?? _uuid.v4();
    await PendingDirectPurchases.upsert(
      _db,
      PendingDirectPurchase(
        purchaseId: purchaseDbId,
        storeId: storeId,
        paymentMethod: method,
        notes: notes,
        userId: userId,
        lines: lines,
        // Explicit UTC: purchased_at/created_at and every derived stock
        // timestamp must name the same absolute instant the cloud's
        // timestamptz columns will store, regardless of device timezone.
        createdAt: DateTime.now().toUtc(),
      ),
    );

    return _db.transaction((txn) async {
      await requireFeature(txn, userId, feature: 'inventory');

      // Validate every line BEFORE writing anything: positive qty,
      // non-negative price, existing active product. The same product may
      // legitimately appear on several rows (bought at different prices),
      // so there is deliberately no duplicate-product rejection. Each
      // line's billed unit is resolved against the product's pack chain
      // here so the idempotent-replay check and the stock posting below
      // share one authoritative conversion.
      final products = <String, Map<String, Object?>>{};
      final billedUnits = <({int factor, String unit})>[];
      for (final input in lines) {
        if (input.quantityMilliunits <= 0) {
          throw Exception('Purchase quantities must be positive.');
        }
        if (input.unitCostMinorUnits < 0) {
          throw Exception('Purchase prices cannot be negative.');
        }
        var product = products[input.productId];
        if (product == null) {
          final rows = await txn.query(
            'products',
            columns: ['id', 'name', 'unit', 'pack_units_json', 'is_active'],
            where: 'id = ? AND is_active = 1',
            whereArgs: [input.productId],
            limit: 1,
          );
          if (rows.isEmpty) {
            throw Exception(
              'Product not found or inactive: ${input.productId}',
            );
          }
          product = rows.first;
          products[input.productId] = product;
        }
        billedUnits.add(_resolveBilledUnit(product, input));
      }

      // Idempotent replay: an existing purchase with this id returns
      // only when the COMPLETE request identity matches — header (store,
      // method, normalized notes, purchaser) plus every line in order
      // (product, quantity, unit cost, billed-unit factor). Anything else
      // is an idempotency conflict, never silent success.
      final existing = await _purchaseOrNull(txn, purchaseDbId);
      if (existing != null) {
        _requireIdenticalPurchase(
          existing,
          storeId: storeId,
          paymentMethod: method,
          notes: notes,
          userId: userId,
          lines: lines,
          billedUnits: billedUnits,
        );
        return existing;
      }

      await _posting.requireLiveStore(txn, storeId);

      // Explicit UTC so the stored instant matches the cloud timestamptz
      // representation exactly (no device-timezone offset ambiguity).
      final now = DateTime.now().toUtc();
      final nowIso = now.toIso8601String();
      final operationId = 'dp-$purchaseDbId';

      await txn.insert('direct_purchases', {
        'id': purchaseDbId,
        'store_id': storeId,
        'payment_method': method,
        'notes': _blankToNull(notes),
        'status': 'POSTED',
        'purchased_by': userId,
        'purchased_at': nowIso,
        'created_at': nowIso,
      });

      // Stock operation header — the purchase aggregate owns it.
      await txn.insert('stock_operations', {
        'id': operationId,
        'kind': 'PURCHASE_RECEIPT',
        'status': 'POSTED',
        'store_id': storeId,
        'to_store_id': null,
        'notes': 'direct purchase $purchaseDbId',
        'created_by': userId,
        'created_at': nowIso,
        'posted_at': nowIso,
      });

      var seq = 0;
      for (var i = 0; i < lines.length; i++) {
        final input = lines[i];
        final lineNo = i + 1;
        final product = products[input.productId]!;
        final billed = billedUnits[i];
        await txn.insert('direct_purchase_lines', {
          'id': _uuid.v4(),
          'purchase_id': purchaseDbId,
          'line_no': lineNo,
          'product_id': input.productId,
          // Snapshots: history must not depend on the catalogue keeping
          // its current name/unit forever. `unit` is the billed unit's
          // label; `unit_factor_milliunits` its chain conversion.
          'product_name': product['name'] as String,
          'unit': billed.unit,
          'quantity_milliunits': input.quantityMilliunits,
          'unit_cost_minor_units': input.unitCostMinorUnits,
          'unit_factor_milliunits': billed.factor,
        });

        // Stock posting through the shared primitive: creates the
        // destination stock row when needed and writes the immutable
        // PURCHASE_RECEIPT movement. The billed quantity converts to
        // smallest-unit stock milliunits through the snapshotted factor.
        final stockQty =
            (input.quantityMilliunits * billed.factor + 500) ~/ 1000;
        final stock = await _posting.stockRowOrCreate(
          txn,
          storeId,
          input.productId,
        );
        await _posting.applyBalanceDelta(
          txn,
          stock: stock,
          deltaMilliunits: stockQty,
          kind: 'PURCHASE_RECEIPT',
          quantityMilliunits: stockQty,
          operationId: operationId,
          seq: seq++,
          userId: userId,
          occurredAt: now,
          // The line's cost per smallest unit feeds the weighted average.
          inboundUnitCostMm: CostMath.costMmFromBilled(
            input.unitCostMinorUnits,
            billed.factor,
          ),
        );
      }

      await _posting.audit(
        txn,
        userId,
        'DIRECT_PURCHASE_POSTED',
        'purchase $purchaseDbId store $storeId method $method '
        'lines=${lines.length}',
      );
      await _enqueue(txn, purchaseDbId);
      return _requirePurchase(txn, purchaseDbId);
    });
  }

  @override
  Future<DirectPurchaseRecovery> recoverPendingPurchases() async {
    // Read-only classification: committed intents are RETURNED but their
    // records are kept until the caller acknowledges the outcome through
    // [discardPendingPurchase] — recovery itself must never delete a
    // committed intent before the user has been told.
    final intents = await PendingDirectPurchases.load(_db);
    if (intents.isEmpty) return const DirectPurchaseRecovery();
    final committed = <DirectPurchase>[];
    final pending = <PendingDirectPurchase>[];
    for (final intent in intents) {
      final purchase = await _purchaseOrNull(_db, intent.purchaseId);
      if (purchase == null) {
        pending.add(intent);
      } else {
        committed.add(purchase);
      }
    }
    return DirectPurchaseRecovery(committed: committed, pending: pending);
  }

  @override
  Future<void> discardPendingPurchase(String purchaseId) =>
      PendingDirectPurchases.remove(_db, purchaseId);

  @override
  Future<List<DirectPurchase>> getPurchases({
    String? storeId,
    int limit = 200,
    int offset = 0,
  }) async {
    final rows = await _db.query(
      'direct_purchases',
      where: storeId == null ? null : 'store_id = ?',
      whereArgs: storeId == null ? null : [storeId],
      orderBy: 'purchased_at DESC, id ASC',
      limit: limit,
      offset: offset,
    );
    return [for (final r in rows) await _hydrate(_db, r)];
  }

  @override
  Future<DirectPurchase?> getPurchase(String id) async {
    final rows = await _db.query(
      'direct_purchases',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _hydrate(_db, rows.first);
  }

  @override
  Future<List<DirectPurchaseLine>> getPurchaseLines(
    String purchaseId,
  ) async {
    final rows = await _db.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: [purchaseId],
      orderBy: 'line_no ASC',
    );
    return [for (final r in rows) DirectPurchaseLine.fromMap(r)];
  }

  @override
  Future<int?> lastUnitCostPerSmallestUnitMm(String productId) async {
    // The newest line wins across BOTH ledgers. Direct purchases order by
    // purchased_at then created_at; posted receipts by received_at then
    // created_at (a receipt line always bills the biggest unit, and a
    // NULL unit_factor_milliunits means the same — both resolve through
    // the product's chain, fetched lazily only when needed).
    final dpRows = await _db.rawQuery(
      'SELECT l.unit_cost_minor_units AS cost, '
      'l.unit_factor_milliunits AS factor, '
      'p.purchased_at AS occurred_at, p.created_at AS created_at '
      'FROM direct_purchase_lines l '
      'JOIN direct_purchases p ON p.id = l.purchase_id '
      'WHERE l.product_id = ? '
      'ORDER BY p.purchased_at DESC, p.created_at DESC, l.line_no DESC '
      'LIMIT 1',
      [productId],
    );
    final rcRows = await _db.rawQuery(
      'SELECT l.unit_cost_minor_units AS cost, '
      'r.received_at AS occurred_at, r.created_at AS created_at '
      'FROM purchase_receipt_lines l '
      'JOIN purchase_receipts r ON r.id = l.receipt_id '
      'WHERE l.product_id = ? '
      'ORDER BY r.received_at DESC, r.created_at DESC, l.rowid DESC '
      'LIMIT 1',
      [productId],
    );

    Map<String, Object?>? best;
    var bestOccurred = _epoch;
    var bestCreated = _epoch;
    for (final row in [
      if (dpRows.isNotEmpty) {...dpRows.first, 'has_factor': true},
      if (rcRows.isNotEmpty) {...rcRows.first, 'has_factor': false},
    ]) {
      final occurred = _instant(row['occurred_at'] as String?);
      final created = _instant(row['created_at'] as String?);
      // Direct purchases are listed first, so an exact timestamp tie
      // keeps them — deterministic, matching the contract's ordering.
      final newer = best == null ||
          occurred.isAfter(bestOccurred) ||
          (occurred.isAtSameMomentAs(bestOccurred) &&
              created.isAfter(bestCreated));
      if (newer) {
        best = row;
        bestOccurred = occurred;
        bestCreated = created;
      }
    }
    if (best == null) return null;

    var factor = best['factor'] == null ? null : (best['factor'] as num).toInt();
    if (factor == null || !(best['has_factor'] as bool)) {
      factor = await _biggestUnitFactorMilliunits(productId);
      if (factor == null) return null;
    }
    return CostMath.costMmFromBilled(
      (best['cost'] as num).toInt(),
      factor,
    );
  }

  static final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(
    0,
    isUtc: true,
  );

  /// ISO-8601 business timestamps; unparseable values sort oldest rather
  /// than failing the lookup (they can only come from legacy rows).
  static DateTime _instant(String? raw) =>
      DateTime.tryParse(raw ?? '')?.toUtc() ?? _epoch;

  /// The product's biggest-unit factor in smallest-unit milliunits —
  /// what a NULL `unit_factor_milliunits` and every receipt line mean.
  Future<int?> _biggestUnitFactorMilliunits(String productId) async {
    final rows = await _db.query(
      'products',
      columns: ['pack_units_json'],
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return Product.unitFactorMilliunitsForChain(
      0,
      Product.packUnitsFromJson(rows.first['pack_units_json']),
    );
  }

  /// Resolves which configured unit [input] bills in. A null
  /// `unitFactorMilliunits` means the product's biggest unit (the
  /// historical default); an explicit factor must equal one of the
  /// product's chain factors — matched from the smallest unit upward so
  /// equal factor values can never alias a larger unit. Returns the
  /// resolved factor plus the billed unit's display label for the
  /// line snapshot.
  static ({int factor, String unit}) _resolveBilledUnit(
    Map<String, Object?> product,
    DirectPurchaseLineInput input,
  ) {
    final packs = Product.packUnitsFromJson(product['pack_units_json']);
    final count = packs.length + 1;
    int factorAt(int i) =>
        Product.unitFactorMilliunitsForChain(i, packs);
    final requested = input.unitFactorMilliunits;
    if (requested == null) {
      return (factor: factorAt(0), unit: product['unit'] as String);
    }
    for (var i = count - 1; i >= 0; i--) {
      if (factorAt(i) == requested) {
        return (
          factor: requested,
          unit: i == 0 ? product['unit'] as String : packs[i - 1].unit,
        );
      }
    }
    throw Exception('Unknown unit for product: ${input.productId}');
  }

  // ------------------------------------------------------------------
  // Internals
  // ------------------------------------------------------------------

  Future<DirectPurchase?> _purchaseOrNull(
    DatabaseExecutor txn,
    String id,
  ) async {
    final rows = await txn.query(
      'direct_purchases',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _hydrate(txn, rows.first);
  }

  Future<DirectPurchase> _requirePurchase(
    DatabaseExecutor txn,
    String id,
  ) async {
    final purchase = await _purchaseOrNull(txn, id);
    if (purchase == null) throw Exception('Purchase not found.');
    return purchase;
  }

  /// The purchase aggregate is the SOLE outbox owner for its stock posting:
  /// the payload carries the purchase, its lines, the stock-operation
  /// header and the movements it produced — never a second
  /// stock_operation event.
  Future<void> _enqueue(DatabaseExecutor txn, String purchaseId) async {
    final purchases = await txn.query(
      'direct_purchases',
      where: 'id = ?',
      whereArgs: [purchaseId],
      limit: 1,
    );
    if (purchases.isEmpty) return;
    final lines = await txn.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: [purchaseId],
      orderBy: 'line_no ASC',
    );
    final operationId = 'dp-$purchaseId';
    final ops = await txn.query(
      'stock_operations',
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    final movements = await txn.query(
      'stock_movements',
      where: 'operation_id = ?',
      whereArgs: [operationId],
      orderBy: 'rowid ASC',
    );
    await SyncOutbox.upsert(
      txn,
      entityType: SyncEntities.directPurchase,
      entityId: purchaseId,
      payload: {
        'direct_purchase': purchases.first,
        'direct_purchase_lines': lines,
        'stock_operation': ops.isEmpty ? null : ops.first,
        'stock_movements': movements,
      },
    );
  }

  Future<DirectPurchase> _hydrate(
    DatabaseExecutor executor,
    Map<String, Object?> row,
  ) async {
    final purchase = DirectPurchase.fromMap(row);
    final lineRows = await executor.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: [purchase.id],
      orderBy: 'line_no ASC',
    );
    return DirectPurchase(
      id: purchase.id,
      storeId: purchase.storeId,
      paymentMethod: purchase.paymentMethod,
      notes: purchase.notes,
      status: purchase.status,
      purchasedBy: purchase.purchasedBy,
      purchasedAt: purchase.purchasedAt,
      createdAt: purchase.createdAt,
      lines: [for (final l in lineRows) DirectPurchaseLine.fromMap(l)],
    );
  }

  /// Complete purchase-identity check for idempotent replay. Purchase
  /// identity is the original REQUEST, not database bookkeeping:
  ///   * header: store, payment method, notes (trimmed, empty == null on
  ///     both sides via [_blankToNull]) and purchaser;
  ///   * lines: compared POSITIONALLY — `line_no` order is persisted
  ///     business identity, so a reordered line set conflicts — on
  ///     product id, quantity and unit cost per position.
  /// `purchased_at`/`created_at` are generated at post time and are not
  /// request fields; product-name/unit snapshots are derived from the
  /// catalogue at post time and are not part of the request either (the
  /// cloud apply validates the snapshot fields its payload carries).
  static void _requireIdenticalPurchase(
    DirectPurchase existing, {
    required String storeId,
    required String paymentMethod,
    required String? notes,
    required String userId,
    required List<DirectPurchaseLineInput> lines,
    required List<({int factor, String unit})> billedUnits,
  }) {
    final sameHeader = existing.storeId == storeId &&
        existing.paymentMethod == paymentMethod &&
        _blankToNull(existing.notes) == _blankToNull(notes) &&
        existing.purchasedBy == userId;
    var sameLines = existing.lines.length == lines.length;
    if (sameLines) {
      for (var i = 0; i < lines.length; i++) {
        final e = existing.lines[i];
        final n = lines[i];
        // Rows written before multi-unit purchasing carry a NULL factor;
        // their billed unit was always the biggest, so the factor is not
        // part of their recorded identity.
        final storedFactor = e.unitFactorMilliunits;
        if (e.productId != n.productId ||
            e.quantityMilliunits != n.quantityMilliunits ||
            e.unitCostMinorUnits != n.unitCostMinorUnits ||
            (storedFactor != null && storedFactor != billedUnits[i].factor)) {
          sameLines = false;
          break;
        }
      }
    }
    if (!sameHeader || !sameLines) {
      throw Exception('Purchase id belongs to a different transaction.');
    }
  }

  static String? _blankToNull(String? v) {
    final t = v?.trim();
    return (t == null || t.isEmpty) ? null : t;
  }
}
