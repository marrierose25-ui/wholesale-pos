import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/users.dart';

import '../sync/sync_outbox.dart';
import 'feature_gate.dart';
import 'pending_direct_purchases.dart';
import '../sync/pending_owner_actions.dart';
import 'rows_by_parent.dart';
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

  /// Biggest-unit chain factor for a product row (pack_units_json based);
  /// 1000 when the chain is unreadable — the historic implicit factor.
  static int _biggestFactor(Map<String, Object?> product) {
    final packs = Product.packUnitsFromJson(product['pack_units_json']);
    return Product.unitFactorMilliunitsForChain(0, packs);
  }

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

    // A refused person must not leave an unfinished purchase behind.
    await requireAction(_db, userId, 'purchase_add');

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
      await requireAction(txn, userId, 'purchase_add');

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
            columns: [
              'id',
              'name',
              'unit',
              'pack_units_json',
              'is_active',
              'workers_price_minor_units',
            ],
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
      // The workers' pay ledger accumulates per line — snapshot the
      // product's biggest-unit workers' price scaled to the billed unit,
      // store it on the line and total one PURCHASE entry for the whole
      // purchase.
      var workersSum = 0;
      for (var i = 0; i < lines.length; i++) {
        final input = lines[i];
        final lineNo = i + 1;
        final product = products[input.productId]!;
        final billed = billedUnits[i];
        final workersSnapshot = input.workersPriceMinorUnits ??
            (product['workers_price_minor_units'] == null
                ? 0
                : CostMath.scaleByRatio(
                    (product['workers_price_minor_units'] as num).toInt(),
                    billed.factor,
                    _biggestFactor(product),
                  ));
        workersSum += MoneyUtils.tryLineTotalMinorUnits(
              workersSnapshot,
              input.quantityMilliunits,
            ) ??
            0;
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
          'workers_price_minor_units': workersSnapshot,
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

      // One PURCHASE entry per purchase (deterministic id so the
      // device row and the server row converge); none when the sum is 0.
      if (workersSum > 0) {
        final payEntry = {
          'id': 'wp:purchase:$purchaseDbId',
          'kind': 'PURCHASE',
          'source_id': purchaseDbId,
          'amount_minor_units': workersSum,
          'note': 'Purchase ${_purchaseRef(purchaseDbId)}',
          'created_by': userId,
          'created_at': nowIso,
        };
        await txn.insert('workers_pay_entries', payEntry);
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.workersPayEntry,
          entityId: payEntry['id'] as String,
          payload: {'workers_pay_entry': payEntry},
        );
      }

      final postedShort = purchaseDbId.length <= 6
          ? purchaseDbId
          : purchaseDbId.substring(0, 6);
      await _posting.audit(
        txn,
        userId,
        'DIRECT_PURCHASE_POSTED',
        'Recorded direct purchase #${postedShort.toUpperCase()} '
        'by $method (${lines.length} items).',
      );
      await enqueueAggregate(txn, purchaseDbId);
      return _requirePurchase(txn, purchaseDbId);
    });
  }

  /// Corrects a mis-entered purchase. One transaction: stock
  /// deltas (H-d), explicit average-cost recompute, replaced lines, the
  /// revision row, the workers' pay adjustment and the outbox entry — all
  /// or nothing. Hardenings H-a..H-f.
  @override
  Future<DirectPurchase> editPurchase({
    required String purchaseId,
    required List<DirectPurchaseLineInput> lines,
    String? storeId,
    String? notes,
    required int expectedEditCount,
    required String userId,
  }) async {
    if (lines.isEmpty) {
      throw Exception('A purchase needs at least one line.');
    }
    return _db.transaction((txn) async {
      // H-a: stale-edit guard + H-c: a purchase still in the
      // pending-recovery state (never POSTED) cannot be edited.
      final headers = await txn.query(
        'direct_purchases',
        where: 'id = ?',
        whereArgs: [purchaseId],
        limit: 1,
      );
      if (headers.isEmpty) throw Exception('Purchase not found.');
      final header = headers.first;
      if (header['void_status'] == 'PENDING') {
        throw Exception('A void is waiting for this purchase.');
      }
      if (header['status'] != 'POSTED') {
        throw Exception('This purchase cannot be edited.');
      }
      final editCount = (header['edit_count'] as num?)?.toInt() ?? 0;
      if (editCount != expectedEditCount) {
        throw Exception(
          'This purchase was changed on another device. '
          'Close it and open it again.',
        );
      }
      final oldStoreId = header['store_id'] as String;
      final newStoreId = storeId ?? oldStoreId;
      if (newStoreId != oldStoreId) {
        await _posting.requireLiveStore(txn, newStoreId);
      }

      // H-c: validate every input and recompute each billed unit from the
      // product's CURRENT unit chain — never trusted from the client.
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
            columns: [
              'id',
              'name',
              'unit',
              'pack_units_json',
              'is_active',
              'workers_price_minor_units',
            ],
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

      final oldLineRows = await txn.query(
        'direct_purchase_lines',
        where: 'purchase_id = ?',
        whereArgs: [purchaseId],
        orderBy: 'line_no ASC',
      );
      if (oldLineRows.isEmpty) {
        throw Exception('This purchase cannot be edited.');
      }

      // Old-line smallest-unit conversions. A NULL stored factor means the
      // product's biggest unit at post time; the current chain's biggest
      // factor is the best available stand-in.
      int? biggestFactorOf(String productId) {
        final packs = Product.packUnitsFromJson(
          products[productId]?['pack_units_json'],
        );
        return Product.unitFactorMilliunitsForChain(0, packs);
      }

      final oldRows = [
        for (final row in oldLineRows)
          (
            row: row,
            productId: row['product_id'] as String,
            qtySmallest: _toSmallest(
              (row['quantity_milliunits'] as num).toInt(),
              (row['unit_factor_milliunits'] as num?)?.toInt() ??
                  biggestFactorOf(row['product_id'] as String) ??
                  1000,
            ),
            costMm: CostMath.costMmFromBilled(
              (row['unit_cost_minor_units'] as num).toInt(),
              (row['unit_factor_milliunits'] as num?)?.toInt() ??
                  biggestFactorOf(row['product_id'] as String) ??
                  1000,
            ),
            workersPrice:
                (row['workers_price_minor_units'] as num?)?.toInt() ?? 0,
          ),
      ];
      final newRows = [
        for (var i = 0; i < lines.length; i++)
          (
            input: lines[i],
            product: products[lines[i].productId]!,
            billed: billedUnits[i],
            qtySmallest: _toSmallest(
              lines[i].quantityMilliunits,
              billedUnits[i].factor,
            ),
            costMm: CostMath.costMmFromBilled(
              lines[i].unitCostMinorUnits,
              billedUnits[i].factor,
            ),
          ),
      ];

      Map<String, int> quantityOf(Iterable<(String, int)> rows) {
        final sum = <String, int>{};
        for (final (productId, quantity) in rows) {
          sum[productId] = (sum[productId] ?? 0) + quantity;
        }
        return sum;
      }

      int money(int quantity, int cost) => (quantity * cost + 500) ~/ 1000;
      await requireActions(
        txn,
        userId,
        rightsOfPurchaseEdit(
          oldQuantity: quantityOf([
            for (final r in oldRows) (r.productId, r.qtySmallest),
          ]),
          newQuantity: quantityOf([
            for (final r in newRows) (r.input.productId, r.qtySmallest),
          ]),
          oldTotal: oldLineRows.fold(
            0,
            (sum, r) =>
                sum +
                money(
                  (r['quantity_milliunits'] as num).toInt(),
                  (r['unit_cost_minor_units'] as num).toInt(),
                ),
          ),
          newTotal: lines.fold(
            0,
            (sum, l) =>
                sum + money(l.quantityMilliunits, l.unitCostMinorUnits),
          ),
          changed:
              newStoreId != oldStoreId ||
              (notes != null && notes != (header['notes'] as String? ?? '')),
        ),
      );

      // Step 1: per product+store deltas in smallest-unit milliunits.
      final deltas = <String, int>{};
      final productNames = <String, String>{};
      String key(String storeId, String productId) => '$storeId|$productId';
      for (final old in oldRows) {
        final k = key(oldStoreId, old.productId);
        deltas[k] = (deltas[k] ?? 0) - old.qtySmallest;
        productNames[old.productId] =
            old.row['product_name'] as String? ??
            products[old.productId]?['name'] as String? ??
            old.productId;
      }
      for (final newR in newRows) {
        final k = key(newStoreId, newR.input.productId);
        deltas[k] = (deltas[k] ?? 0) + newR.qtySmallest;
        productNames[newR.input.productId] =
            newR.product['name'] as String? ?? newR.input.productId;
      }

      // Step 2: an edit that would make stock negative is BLOCKED.
      final storeNames = <String, String>{};
      for (final entry in deltas.entries) {
        if (entry.value >= 0) continue;
        final parts = entry.key.split('|');
        final deltaStoreId = parts[0];
        final deltaProductId = parts[1];
        final stockRows = await txn.query(
          'store_inventory',
          columns: ['on_hand_milliunits'],
          where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
          whereArgs: [deltaStoreId, deltaProductId],
          limit: 1,
        );
        final onHand = (stockRows.firstOrNull?['on_hand_milliunits'] as num?)
                ?.toInt() ??
            0;
        if (onHand + entry.value < 0) {
          if (!storeNames.containsKey(deltaStoreId)) {
            final storeRows = await txn.query(
              'stores',
              columns: ['name'],
              where: 'id = ?',
              whereArgs: [deltaStoreId],
              limit: 1,
            );
            storeNames[deltaStoreId] =
                (storeRows.firstOrNull?['name'] as String?) ?? deltaStoreId;
          }
          throw Exception(
            'This change would make ${productNames[deltaProductId]} negative '
            'in ${storeNames[deltaStoreId]}.',
          );
        }
      }

      // Capture the pre-edit position: total on-hand per touched product
      // (ALL stores) and the current average — both read BEFORE any delta
      // posts, exactly what the explicit step-4 formula consumes.
      final touchedProductIds = <String>{
        for (final k in deltas.keys) k.split('|')[1],
      };
      final onHandBefore = <String, int>{};
      final avgBefore = <String, int?>{};
      for (final productId in touchedProductIds) {
        final totals = await txn.rawQuery(
          'SELECT COALESCE(SUM(on_hand_milliunits), 0) AS total '
          'FROM store_inventory WHERE product_id = ? AND deleted_at IS NULL',
          [productId],
        );
        onHandBefore[productId] = (totals.first['total'] as num).toInt();
        final productRows = await txn.query(
          'products',
          columns: ['avg_cost_mm'],
          where: 'id = ?',
          whereArgs: [productId],
          limit: 1,
        );
        avgBefore[productId] =
            (productRows.firstOrNull?['avg_cost_mm'] as num?)?.toInt();
      }

      // Steps 3 + old/new aggregates for the step-4 formula and the workers pay.
      final revisionId = _uuid.v4();
      final now = DateTime.now().toUtc();
      final nowIso = now.toIso8601String();
      await txn.insert('stock_operations', {
        'id': revisionId,
        'kind': 'ADJUSTMENT',
        'status': 'POSTED',
        'store_id': newStoreId,
        'to_store_id': null,
        'notes': 'Purchase edit $purchaseId',
        'created_by': userId,
        'created_at': nowIso,
        'posted_at': nowIso,
        'source_kind': 'PURCHASE_EDIT',
        'source_id': revisionId,
      });
      var seq = 0;
      final appliedKeys = <String>[];
      // Read every touched store+product's on-hand before the
      // edit posts, so the self-check only verifies what this edit did.
      final onHandBeforeByKey = <String, int>{};
      for (final k in deltas.keys) {
        final parts = k.split('|');
        final rows = await txn.query(
          'store_inventory',
          columns: ['on_hand_milliunits'],
          where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
          whereArgs: [parts[0], parts[1]],
          limit: 1,
        );
        onHandBeforeByKey[k] =
            (rows.firstOrNull?['on_hand_milliunits'] as num?)?.toInt() ?? 0;
      }
      for (final entry in deltas.entries) {
        if (entry.value == 0) continue;
        final parts = entry.key.split('|');
        final deltaStoreId = parts[0];
        final deltaProductId = parts[1];
        final stock = await _posting.stockRow(txn, deltaStoreId, deltaProductId);
        // PURCHASE_EDIT is NOT cost-bearing: no inbound cost is passed, so
        // the posting stamps the current average and recomputes nothing by
        // itself — step 4 below owns the average.
        await _posting.applyBalanceDelta(
          txn,
          stock: stock,
          deltaMilliunits: entry.value,
          kind:
              entry.value > 0 ? 'ADJUSTMENT_IN' : 'ADJUSTMENT_OUT',
          quantityMilliunits: entry.value.abs(),
          operationId: revisionId,
          seq: seq++,
          userId: userId,
          occurredAt: now,
        );
        appliedKeys.add(entry.key);
      }

      // Step 4: explicit average-cost recompute per touched product.
      //   A = average before, H = total on-hand before (ALL stores),
      //   oldQ/oldC and newQ/newC = the old/new lines' smallest-unit
      //   quantities and per-smallest-unit costs for the product,
      //   H2 = H - oldQ + newQ; newAvg = round_half_up(
      //       (A*H - oldC*oldQ + newC*newQ) / H2), kept only when > 0.
      final newCostByProduct = <String, int>{};
      for (final productId in touchedProductIds) {
        final a = avgBefore[productId];
        if (a == null) continue;
        var oldQ = 0;
        var oldCostQty = 0;
        var newQ = 0;
        var newCostQty = 0;
        for (final old in oldRows) {
          if (old.productId != productId) continue;
          oldQ += old.qtySmallest;
          oldCostQty += old.costMm * old.qtySmallest;
        }
        for (final newR in newRows) {
          if (newR.input.productId != productId) continue;
          newQ += newR.qtySmallest;
          newCostQty += newR.costMm * newR.qtySmallest;
        }
        final h = onHandBefore[productId] ?? 0;
        final h2 = h - oldQ + newQ;
        final newAvg = h2 > 0
            ? CostMath.scaleByRatio(
                a * h - oldCostQty + newCostQty,
                1,
                h2,
              )
            : a;
        if (newAvg > 0 && newAvg != a) {
          await txn.update(
            'products',
            {'avg_cost_mm': newAvg},
            where: 'id = ?',
            whereArgs: [productId],
          );
        }
        // Stamp the edit's movements: ADJUSTMENT_IN rows carry the new
        // lines' weighted per-smallest-unit cost, ADJUSTMENT_OUT rows the
        // average before the edit.
        final newCostMm = newQ > 0
            ? CostMath.scaleByRatio(newCostQty, 1, newQ)
            : a;
        if (newCostMm > 0) {
          await txn.rawUpdate(
            'UPDATE stock_movements SET unit_cost_mm = ? '
            'WHERE operation_id = ? AND product_id = ? '
            "AND kind = 'ADJUSTMENT_IN'",
            [newCostMm, revisionId, productId],
          );
        }
        await txn.rawUpdate(
          'UPDATE stock_movements SET unit_cost_mm = ? '
          'WHERE operation_id = ? AND product_id = ? '
          "AND kind = 'ADJUSTMENT_OUT'",
          [a, revisionId, productId],
        );
        newCostByProduct[productId] = newCostMm;
      }

      // Step 5: replace the lines with NEW ids (no table has a foreign key
      // to direct_purchase_lines.id; the new ids travel in the payload).
      await txn.delete(
        'direct_purchase_lines',
        where: 'purchase_id = ?',
        whereArgs: [purchaseId],
      );
      final newLineMaps = <Map<String, Object?>>[];
      for (var i = 0; i < newRows.length; i++) {
        final newR = newRows[i];
        final biggestFactor = biggestFactorOf(newR.input.productId) ?? 1000;
        // Workers' price per billed unit, scaled from the product's
        // CURRENT biggest-unit price — the product's current price wins
        // over the caller's hint only when the hint is absent.
        final workersSnapshot = newR.input.workersPriceMinorUnits ??
            (newR.product['workers_price_minor_units'] == null
                ? 0
                : CostMath.scaleByRatio(
                    (newR.product['workers_price_minor_units'] as num)
                        .toInt(),
                    newR.billed.factor,
                    biggestFactor,
                  ));
        final map = <String, Object?>{
          'id': _uuid.v4(),
          'purchase_id': purchaseId,
          'line_no': i + 1,
          'product_id': newR.input.productId,
          'product_name': newR.product['name'] as String,
          'unit': newR.billed.unit,
          'quantity_milliunits': newR.input.quantityMilliunits,
          'unit_cost_minor_units': newR.input.unitCostMinorUnits,
          'unit_factor_milliunits': newR.billed.factor,
          'workers_price_minor_units': workersSnapshot,
        };
        newLineMaps.add(map);
        await txn.insert('direct_purchase_lines', map);
      }

      // Step 6: revision row, header stamps, workers' pay adjustment and
      // the outbox entries — one commit (H-d).
      final revisionNo = editCount + 1;
      await txn.insert('purchase_revisions', {
        'id': revisionId,
        'purchase_id': purchaseId,
        'revision_no': revisionNo,
        'old_lines_json': jsonEncode(oldLineRows),
        'new_lines_json': jsonEncode(newLineMaps),
        'old_store_id': oldStoreId,
        'new_store_id': newStoreId,
        'edited_by': userId,
        'created_at': nowIso,
      });
      await txn.update(
        'direct_purchases',
        {
          'edited_at': nowIso,
          'edit_count': revisionNo,
          'store_id': newStoreId,
          'notes': _blankToNull(notes),
        },
        where: 'id = ?',
        whereArgs: [purchaseId],
      );

      // The workers' pay adjustment. New lines take the
      // product's CURRENT workers' price (snapshotted above); old lines
      // keep their snapshot (NULL = 0). amount = newSum - oldSum.
      final newSum = [
        for (final map in newLineMaps)
          ((map['workers_price_minor_units'] as int) *
                  (map['quantity_milliunits'] as int) +
              500) ~/
          1000,
      ].fold(0, (a, b) => a + b);
      final oldSum = [
        for (final old in oldRows)
          (old.workersPrice * (old.row['quantity_milliunits'] as num).toInt() +
              500) ~/
          1000,
      ].fold(0, (a, b) => a + b);
      final payDelta = newSum - oldSum;
      if (payDelta != 0) {
        final payEntry = {
          'id': 'wp:pedit:$revisionId',
          'kind': 'PURCHASE_EDIT',
          'source_id': revisionId,
          'amount_minor_units': payDelta,
          'note': 'Purchase edit ${_purchaseRef(purchaseId)}',
          'created_by': userId,
          'created_at': nowIso,
        };
        await txn.insert('workers_pay_entries', payEntry);
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.workersPayEntry,
          entityId: payEntry['id'] as String,
          payload: {'workers_pay_entry': payEntry},
        );
      }

      // H-e self-check: only verify what this edit did —
      // on-hand after must equal on-hand before + delta and stay >= 0.
      // Older drift in stock_movements no longer fails a valid edit.
      for (final k in appliedKeys) {
        final parts = k.split('|');
        final checkStoreId = parts[0];
        final checkProductId = parts[1];
        final stockRows = await txn.query(
          'store_inventory',
          columns: ['on_hand_milliunits'],
          where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
          whereArgs: [checkStoreId, checkProductId],
          limit: 1,
        );
        final onHandAfter =
            (stockRows.firstOrNull?['on_hand_milliunits'] as num?)
                ?.toInt() ??
            0;
        final before = onHandBeforeByKey[k] ?? 0;
        final delta = deltas[k] ?? 0;
        if (onHandAfter < 0) {
          String productName = productNames[checkProductId] ?? checkProductId;
          var storeName = checkStoreId;
          final storeRows = await txn.query(
            'stores',
            columns: ['name'],
            where: 'id = ?',
            whereArgs: [checkStoreId],
            limit: 1,
          );
          storeName =
              (storeRows.firstOrNull?['name'] as String?) ?? checkStoreId;
          throw Exception(
            'This change would make $productName negative in $storeName.',
          );
        }
        if (onHandAfter != before + delta) {
          throw Exception('Stock check failed; nothing was changed.');
        }
      }

      // H-f audit.
      final newTotal = newRows.fold<int>(
        0,
        (sum, r) =>
            sum +
            (r.input.quantityMilliunits * r.input.unitCostMinorUnits + 500) ~/
            1000,
      );
      final oldTotal = oldRows.fold<int>(
        0,
        (sum, r) =>
            sum +
            ((r.row['unit_cost_minor_units'] as num).toInt() *
                    (r.row['quantity_milliunits'] as num).toInt() +
                500) ~/
            1000,
      );
      final editedShort = purchaseId.length <= 6
          ? purchaseId
          : purchaseId.substring(0, 6);
      await _posting.audit(
        txn,
        userId,
        'PURCHASE_EDITED',
        'Edited purchase #${editedShort.toUpperCase()} (revision $revisionNo): '
        '${MoneyUtils.formatBr(oldTotal)} -> ${MoneyUtils.formatBr(newTotal)}.',
      );

      await SyncOutbox.upsert(
        txn,
        entityType: SyncEntities.purchaseEdit,
        entityId: revisionId,
        payload: {
          'revision_id': revisionId,
          'purchase_id': purchaseId,
          'revision_no': revisionNo,
          'store_id': newStoreId,
          if (notes != null) 'notes': notes,
          'expected_edit_count': editCount,
          'lines': [
            for (final map in newLineMaps)
              {
                'id': map['id'],
                'product_id': map['product_id'],
                'unit': map['unit'],
                'unit_factor_milliunits': map['unit_factor_milliunits'],
                'quantity_milliunits': map['quantity_milliunits'],
                'unit_cost_minor_units': map['unit_cost_minor_units'],
                'workers_price_minor_units':
                    map['workers_price_minor_units'],
              },
          ],
        },
      );
      return _requirePurchase(txn, purchaseId);
    });
  }

  // ------------------------------------------------------------------
  // Void
  // ------------------------------------------------------------------

  @override
  Future<PurchaseVoidCheck> purchaseVoidCheck(String purchaseId) =>
      _db.transaction((txn) async {
        final header = await _headerOf(txn, purchaseId);
        return _voidCheck(txn, header);
      });

  @override
  Future<List<DirectPurchase>> pendingPurchaseVoids() async {
    final rows = await _db.query(
      'direct_purchases',
      where: "status = 'POSTED' AND void_status = 'PENDING'",
      orderBy: 'void_requested_at ASC, id ASC',
    );
    return _hydrateAll(_db, rows);
  }

  @override
  Future<void> requestPurchaseVoid(
    String purchaseId, {
    required String reason,
    required String userId,
  }) async {
    final why = _voidReason(reason);
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'purchase_void', askIsEnough: true);
      final header = await _headerOf(txn, purchaseId);
      _requireNotVoided(header);
      if (header['void_status'] == 'PENDING') {
        throw Exception('A void is already waiting for this purchase.');
      }
      final check = await _voidCheck(txn, header);
      if (check.isBlocked) throw PurchaseVoidBlocked(check);
      final requestId = _uuid.v4();
      final now = DateTime.now().toUtc().toIso8601String();
      await txn.update(
        'direct_purchases',
        {
          'void_status': 'PENDING',
          'void_request_id': requestId,
          'void_reason': why,
          'void_requested_by': userId,
          'void_requested_at': now,
          'void_decided_by': null,
          'void_decided_at': null,
        },
        where: 'id = ?',
        whereArgs: [purchaseId],
      );
      await _posting.audit(
        txn,
        userId,
        'PURCHASE_VOID_REQUESTED',
        'Asked to void purchase ${_purchaseRef(purchaseId)}. Reason: $why',
      );
      await enqueueVoidRequest(txn, await _headerOf(txn, purchaseId));
    });
  }

  /// Queues the waiting request on [purchase] (a `direct_purchases` row).
  static Future<void> enqueueVoidRequest(
    DatabaseExecutor txn,
    Map<String, Object?> purchase,
  ) => SyncOutbox.upsert(
    txn,
    entityType: SyncEntities.purchaseVoidRequest,
    entityId: purchase['void_request_id'] as String,
    payload: {
      'purchase_void_request': {
        'id': purchase['void_request_id'],
        'purchase_id': purchase['id'],
        'reason': purchase['void_reason'],
        'requested_by': purchase['void_requested_by'],
        'requested_at': purchase['void_requested_at'],
      },
    },
  );

  @override
  Future<void> voidPurchase(
    String purchaseId, {
    required String reason,
    required String userId,
  }) async {
    final why = _voidReason(reason);
    await _db.transaction((txn) async {
      await requireAction(txn, userId, 'purchase_void');
      final header = await _headerOf(txn, purchaseId);
      _requireNotVoided(header);
      await _applyVoid(txn, header, reason: why, userId: userId);
      await PendingOwnerActions.record(
        txn,
        kind: PendingOwnerActions.voidPurchase,
        targetId: purchaseId,
        localUserId: userId,
        reason: why,
      );
    });
  }

  @override
  Future<void> approvePurchaseVoid(
    String requestId, {
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      final header = await _waitingRequest(txn, requestId);
      await requireDecision(
        txn,
        userId,
        'purchase_void',
        requestedBy: header['void_requested_by'] as String?,
      );
      await _applyVoid(
        txn,
        header,
        reason: header['void_reason'] as String? ?? '',
        userId: userId,
      );
      await PendingOwnerActions.record(
        txn,
        kind: PendingOwnerActions.approvePurchaseVoid,
        targetId: requestId,
        localUserId: userId,
      );
    });
  }

  @override
  Future<void> rejectPurchaseVoid(
    String requestId, {
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      await requireDecision(txn, userId, 'purchase_void');
      final header = await _waitingRequest(txn, requestId);
      final purchaseId = header['id'] as String;
      await txn.update(
        'direct_purchases',
        {
          'void_status': 'REJECTED',
          'void_decided_by': userId,
          'void_decided_at': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [purchaseId],
      );
      await _posting.audit(
        txn,
        userId,
        'PURCHASE_VOID_REJECTED',
        'Kept purchase ${_purchaseRef(purchaseId)}. '
        'Reason given: ${header['void_reason']}',
      );
      await PendingOwnerActions.record(
        txn,
        kind: PendingOwnerActions.rejectPurchaseVoid,
        targetId: requestId,
        localUserId: userId,
      );
    });
  }

  /// Stock out, average cost, workers' pay, header and audit in the caller's
  /// transaction. The stock and pay rows are not queued: the server writes
  /// the same ids when it confirms the owner, and the pull matches them.
  Future<void> _applyVoid(
    Transaction txn,
    Map<String, Object?> header, {
    required String reason,
    required String userId,
  }) async {
    final purchaseId = header['id'] as String;
    final storeId = header['store_id'] as String;
    final check = await _voidCheck(txn, header);
    if (check.isBlocked) throw PurchaseVoidBlocked(check);
    final now = DateTime.now().toUtc();
    final nowIso = now.toIso8601String();
    final operationId = 'pv-$purchaseId';
    await txn.insert('stock_operations', {
      'id': operationId,
      'kind': 'ADJUSTMENT',
      'status': 'POSTED',
      'store_id': storeId,
      'to_store_id': null,
      'notes': 'Purchase void ${_purchaseRef(purchaseId)}',
      'created_by': userId,
      'created_at': nowIso,
      'posted_at': nowIso,
      'source_kind': 'PURCHASE_VOID',
      'source_id': purchaseId,
    });
    final lineRows = await txn.query(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: [purchaseId],
    );
    var seq = 1;
    // Sorted by product id: the server numbers its movements the same way.
    final products = [...check.lines]
      ..sort((a, b) => a.productId.compareTo(b.productId));
    for (final line in products) {
      final totals = await txn.rawQuery(
        'SELECT (SELECT avg_cost_mm FROM products WHERE id = ?1) AS avg, '
        'COALESCE(SUM(on_hand_milliunits), 0) AS total FROM store_inventory '
        'WHERE product_id = ?1 AND deleted_at IS NULL',
        [line.productId],
      );
      final average = (totals.first['avg'] as num?)?.toInt();
      final onHand = (totals.first['total'] as num).toInt();
      await _posting.applyBalanceDelta(
        txn,
        stock: await _posting.stockRow(txn, storeId, line.productId),
        deltaMilliunits: -line.boughtMilliunits,
        kind: 'ADJUSTMENT_OUT',
        quantityMilliunits: line.boughtMilliunits,
        operationId: operationId,
        seq: seq++,
        userId: userId,
        occurredAt: now,
      );
      final left = onHand - line.boughtMilliunits;
      if (average == null || left <= 0) continue;
      var boughtValue = 0;
      for (final row in lineRows) {
        if (row['product_id'] != line.productId) continue;
        final factor =
            (row['unit_factor_milliunits'] as num?)?.toInt() ??
            line.unitFactorMilliunits;
        boughtValue +=
            CostMath.costMmFromBilled(
              (row['unit_cost_minor_units'] as num).toInt(),
              factor,
            ) *
            _toSmallest((row['quantity_milliunits'] as num).toInt(), factor);
      }
      final value = average * onHand - boughtValue;
      if (value <= 0) continue;
      final newAverage = CostMath.scaleByRatio(value, 1, left);
      if (newAverage > 0) {
        await txn.update(
          'products',
          {'avg_cost_mm': newAverage},
          where: 'id = ?',
          whereArgs: [line.productId],
        );
      }
    }
    final pay = await txn.rawQuery(
      'SELECT COALESCE(SUM(amount_minor_units), 0) AS total '
      'FROM workers_pay_entries '
      "WHERE (kind = 'PURCHASE' AND source_id = ?1) "
      "OR (kind = 'PURCHASE_EDIT' AND source_id IN "
      '(SELECT id FROM purchase_revisions WHERE purchase_id = ?1))',
      [purchaseId],
    );
    final paid = (pay.first['total'] as num).toInt();
    if (paid != 0) {
      await txn.insert('workers_pay_entries', {
        'id': 'wp:pvoid:$purchaseId',
        'kind': 'PURCHASE_EDIT',
        'source_id': purchaseId,
        'amount_minor_units': -paid,
        'note': 'Purchase void ${_purchaseRef(purchaseId)}',
        'created_by': userId,
        'created_at': nowIso,
      });
    }
    await txn.update(
      'direct_purchases',
      {
        'status': 'VOIDED',
        'void_status': 'APPROVED',
        'void_reason': reason,
        'void_requested_by': header['void_status'] == 'PENDING'
            ? header['void_requested_by']
            : userId,
        'void_requested_at': header['void_status'] == 'PENDING'
            ? header['void_requested_at']
            : nowIso,
        'void_decided_by': userId,
        'void_decided_at': nowIso,
      },
      where: 'id = ?',
      whereArgs: [purchaseId],
    );
    final total = lineRows.fold<int>(
      0,
      (sum, r) => sum + DirectPurchaseLine.fromMap(r).lineTotalMinorUnits,
    );
    await _posting.audit(
      txn,
      userId,
      'PURCHASE_VOIDED',
      'Purchase ${_purchaseRef(purchaseId)} of ${MoneyUtils.formatBr(total)} '
      'voided. Reason: $reason',
    );
  }

  Future<PurchaseVoidCheck> _voidCheck(
    DatabaseExecutor txn,
    Map<String, Object?> header,
  ) async {
    final storeId = header['store_id'] as String;
    final rows = await txn.rawQuery(
      'SELECT l.*, p.pack_units_json, COALESCE((SELECT s.on_hand_milliunits '
      'FROM store_inventory s WHERE s.store_id = ?1 '
      'AND s.product_id = l.product_id AND s.deleted_at IS NULL), 0) AS on_hand '
      'FROM direct_purchase_lines l LEFT JOIN products p ON p.id = l.product_id '
      'WHERE l.purchase_id = ?2 ORDER BY l.line_no',
      [storeId, header['id']],
    );
    final byProduct = <String, PurchaseVoidLine>{};
    for (final r in rows) {
      final productId = r['product_id'] as String;
      final factor =
          (r['unit_factor_milliunits'] as num?)?.toInt() ?? _biggestFactor(r);
      final first = byProduct[productId];
      byProduct[productId] = PurchaseVoidLine(
        productId: productId,
        productName: r['product_name'] as String,
        unit: first?.unit ?? r['unit'] as String,
        unitFactorMilliunits: first?.unitFactorMilliunits ?? factor,
        boughtMilliunits:
            (first?.boughtMilliunits ?? 0) +
            _toSmallest((r['quantity_milliunits'] as num).toInt(), factor),
        onHandMilliunits: (r['on_hand'] as num).toInt(),
      );
    }
    final lines = byProduct.values.toList();
    final short = [
      for (final l in lines)
        if (l.shortMilliunits > 0) l.productId,
    ];
    if (short.isEmpty) return PurchaseVoidCheck(lines: lines);
    final marks = List.filled(short.length, '?').join(',');
    final taken = await txn.rawQuery(
      "SELECT 'SALE' AS kind, s.id AS id, s.receipt_number AS reference, "
      "COALESCE(c.name, 'Berari') AS customer_name, "
      's.created_at AS created_at, i.product_id AS product_id, '
      'i.product_name_snapshot AS product_name, '
      '(COALESCE(i.billing_quantity_milliunits, 0) - COALESCE((SELECT '
      "SUM(k.quantity_milliunits) FROM sale_pickups k WHERE k.kind = 'CANCEL' "
      'AND k.sale_item_id = i.id), 0)) * COALESCE(i.unit_factor_milliunits, '
      '1000) / 1000 AS quantity_milliunits '
      'FROM sale_items i JOIN sales s ON s.id = i.sale_id '
      'LEFT JOIN pos_customers c ON c.id = s.customer_id '
      "WHERE s.status = 'COMPLETED' AND i.stock_store_id = ? "
      'AND i.product_id IN ($marks) '
      'UNION ALL '
      "SELECT 'FAKTUR', o.id, CASE WHEN o.order_no IS NULL "
      "THEN 'F-' || upper(substr(o.id, 1, 6)) "
      "ELSE printf('F-%05d', o.order_no) END, c.name, o.created_at, "
      'l.product_id, '
      'l.product_name_snapshot, (l.quantity_milliunits - '
      'l.cancelled_milliunits) * l.unit_factor_milliunits / 1000 '
      'FROM bulk_order_lines l JOIN bulk_orders o ON o.id = l.order_id '
      'JOIN pos_customers c ON c.id = o.customer_id '
      "WHERE o.status = 'OPEN' AND l.deleted_at IS NULL AND o.store_id = ? "
      'AND l.product_id IN ($marks)',
      [storeId, ...short, storeId, ...short],
    );
    // Local and UTC texts are mixed in these columns, so compare instants.
    final since = _instant(header['purchased_at'] as String?);
    final takers =
        [
            for (final r in taken)
              if ((r['quantity_milliunits'] as num) > 0 &&
                  !_instant(r['created_at'] as String?).isBefore(since))
                PurchaseVoidTaker.fromMap(r),
          ]
          ..sort(
            (a, b) => b.createdAt.toUtc().compareTo(a.createdAt.toUtc()),
          );
    return PurchaseVoidCheck(lines: lines, takers: takers.take(20).toList());
  }

  Future<Map<String, Object?>> _headerOf(
    DatabaseExecutor txn,
    String purchaseId,
  ) async {
    final rows = await txn.query(
      'direct_purchases',
      where: 'id = ?',
      whereArgs: [purchaseId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Purchase not found.');
    return rows.first;
  }

  Future<Map<String, Object?>> _waitingRequest(
    DatabaseExecutor txn,
    String requestId,
  ) async {
    final rows = await txn.query(
      'direct_purchases',
      where: 'void_request_id = ?',
      whereArgs: [requestId],
      limit: 1,
    );
    if (rows.isEmpty) throw Exception('Void request not found.');
    if (rows.first['status'] == 'VOIDED' ||
        rows.first['void_status'] != 'PENDING') {
      throw Exception('This void request has already been decided.');
    }
    return rows.first;
  }

  static void _requireNotVoided(Map<String, Object?> header) {
    if (header['status'] == 'VOIDED') {
      throw Exception('This purchase is already voided.');
    }
  }

  static String _voidReason(String reason) {
    final why = reason.trim();
    if (why.isEmpty || why.length > 240) {
      throw Exception('A void reason of 1 to 240 characters is required.');
    }
    return why;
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
    return _hydrateAll(_db, rows);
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
  Future<List<PurchaseRevision>> getPurchaseRevisions(
    String purchaseId,
  ) async {
    final rows = await _db.query(
      'purchase_revisions',
      where: 'purchase_id = ?',
      whereArgs: [purchaseId],
      orderBy: 'revision_no ASC',
    );
    return [
      for (final r in rows)
        PurchaseRevision(
          id: r['id'] as String,
          purchaseId: r['purchase_id'] as String,
          revisionNo: (r['revision_no'] as num).toInt(),
          oldLinesJson: r['old_lines_json'] as String,
          newLinesJson: r['new_lines_json'] as String,
          oldStoreId: r['old_store_id'] as String?,
          newStoreId: r['new_store_id'] as String?,
          editedBy: r['edited_by'] as String,
          createdAt: DateTime.parse(r['created_at'] as String),
        ),
    ];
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
      "WHERE l.product_id = ? AND p.status <> 'VOIDED' "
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
  /// Public for the owner-action reconciler, which re-queues a purchase after
  /// a restore emptied the outbox.
  static Future<void> enqueueAggregate(
    DatabaseExecutor txn,
    String purchaseId,
  ) async {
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
        // A void never travels as purchase data: the server only
        // takes it from the owner through pos-api.
        'direct_purchase': {
          ...purchases.first,
          'status': 'POSTED',
        }..removeWhere((column, _) => column.startsWith('void_')),
        'direct_purchase_lines': lines,
        'stock_operation': ops.isEmpty ? null : ops.first,
        'stock_movements': movements,
      },
    );
  }

  Future<DirectPurchase> _hydrate(
    DatabaseExecutor executor,
    Map<String, Object?> row,
  ) async => (await _hydrateAll(executor, [row])).single;

  Future<List<DirectPurchase>> _hydrateAll(
    DatabaseExecutor executor,
    List<Map<String, Object?>> rows,
  ) async {
    if (rows.isEmpty) return const [];
    final names = {
      for (final u in await executor.query(
        'users',
        columns: ['id', 'username'],
      ))
        u['id']: u['username'],
    };
    final lines = await rowsByParent(
      executor,
      rows.map((r) => r['id']),
      column: 'purchase_id',
      sql: (marks) =>
          'SELECT * FROM direct_purchase_lines WHERE purchase_id IN ($marks) '
          'ORDER BY line_no ASC',
    );
    return [
      for (final row in rows)
        DirectPurchase.fromMap(
          {
            ...row,
            for (final by in const [
              'purchased_by',
              'void_requested_by',
              'void_decided_by',
            ])
              '${by}_name': names[row[by]],
          },
          lines: [
            for (final r in lines[row['id']] ?? const [])
              DirectPurchaseLine.fromMap(r),
          ],
        ),
    ];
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

  /// Smallest-unit milliunits behind a billed quantity at [factorMilli]:
  /// the same half-up rounding createPurchase posts stock with.
  static int _toSmallest(int qtyMilli, int factorMilli) =>
      (qtyMilli * factorMilli + 500) ~/ 1000;

  /// The readable purchase reference used in notes and audits.
  static String _purchaseRef(String id) =>
      'DP-${(id.length <= 8 ? id : id.substring(0, 8)).toUpperCase()}';

  static String? _blankToNull(String? v) {
    final t = v?.trim();
    return (t == null || t.isEmpty) ? null : t;
  }
}
