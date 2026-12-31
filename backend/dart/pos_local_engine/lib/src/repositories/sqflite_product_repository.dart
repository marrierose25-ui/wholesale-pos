import 'feature_gate.dart';
import 'package:pos_core/users.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'ensure_product_category.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import 'sqflite_inventory_repository.dart';
import 'stock_posting.dart';
import 'audit_changes.dart';

class SqfliteProductRepository implements ProductRepository {
  final Database _db;

  SqfliteProductRepository(this._db);

  static const _uuid = Uuid();

  @override
  Future<void> save(Product product) async {
    await _db.transaction((txn) async {
      await _requireSave(txn, product, SyncOutbox.signedInUserId);
      await _ensureNameIsUnique(txn, product.name, excludeId: null);
      await ensureProductCategory(txn, product.category);
      await txn.insert('products', product.toMap());
      await AuditChanges.product(txn, null, product.toMap());
      await _enqueue(txn, product.id);
    });
  }

  static Future<void> _requireSave(
    DatabaseExecutor txn,
    Product next,
    String? userId,
  ) async {
    final row = await _row(txn, next.id);
    final old = row == null ? null : Product.fromMap(row);
    String prices(Product p) => [
      p.sellingPriceMinorUnits,
      p.discountPriceMinorUnits,
      p.boughtPriceMinorUnits,
      p.workersPriceMinorUnits,
      for (final u in p.packUnits) u.priceMinorUnits,
    ].join(',');
    String names(Product p) => [
      p.name,
      p.code,
      p.category,
      p.unit,
      for (final u in p.packUnits) '${u.unit} ${u.factorMilliunits}',
    ].join('|');
    await requireActions(
      txn,
      userId,
      rightsOfProductSave(
        isNew: old == null,
        priced: old != null && prices(old) != prices(next),
        named: old != null && names(old) != names(next),
        activeChanged: old != null && old.isActive != next.isActive,
      ),
    );
  }

  /// Updates name, default price and active flag. Used by the Saved Names
  /// screen for rename, price edits and deactivate/reactivate.
  @override
  Future<void> update(Product product, {String? actorUserId}) async {
    await _db.transaction((txn) async {
      await _requireSave(
        txn,
        product,
        actorUserId ?? SyncOutbox.signedInUserId,
      );
      await _ensureNameIsUnique(txn, product.name, excludeId: product.id);
      await ensureProductCategory(txn, product.category);
      final before = await _row(txn, product.id);
      await _rescaleStockForUnitChainChange(txn, product, actorUserId);
      // avg_cost_mm is derived state owned by the posting paths and the
      // server — a catalogue edit must never restate it.
      await txn.update(
        'products',
        product.toMap()..remove('avg_cost_mm'),
        where: 'id = ?',
        whereArgs: [product.id],
      );
      if (before != null) {
        await AuditChanges.product(
          txn,
          before,
          (await _row(txn, product.id))!,
          userId: actorUserId,
        );
      }
      await _enqueue(txn, product.id);
    });
  }

  /// Message shown when a unit-size change waits on an open stocktake.
  static const String unitChangeDuringStocktakeMessage =
      'Finish or cancel the open stocktake for this product before changing '
      'its unit sizes.';

  /// Owner decision 2026-12-13 (replaces an older lock): the unit sizes of
  /// a stocked product may change, and the count in the BIGGEST unit stays
  /// the same. Stock is stored in smallest-unit milliunits, so when the
  /// biggest unit's total factor changes (12 to 24 Piece per Carton) every
  /// store's balance is rescaled by new/old with half-up rounding: 60 Piece
  /// (5 Carton) becomes 120 Piece (still 5 Carton). Each change is a posted
  /// ADJUSTMENT through the stock ledger, queued for sync with the product,
  /// so the movement history adds up and other devices converge. Reorder
  /// thresholds are rescaled the same way. A relabel, or a reshuffle that
  /// keeps the total (2x6 to 3x4), moves nothing. An open (DRAFT) stocktake
  /// counted in the old units must be finished or cancelled first.
  static Future<void> _rescaleStockForUnitChainChange(
    DatabaseExecutor txn,
    Product product,
    String? actorUserId,
  ) async {
    final rows = await txn.query(
      'products',
      columns: ['pack_units_json'],
      where: 'id = ?',
      whereArgs: [product.id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final oldTotal = Product.unitFactorMilliunitsForChain(
      0,
      Product.packUnitsFromJson(rows.single['pack_units_json']),
    );
    final newTotal = Product.unitFactorMilliunitsForChain(0, product.packUnits);
    if (oldTotal == newTotal || oldTotal <= 0 || newTotal <= 0) return;

    final draft = await txn.rawQuery(
      'SELECT 1 FROM stocktake_lines l '
      'JOIN stock_operations o ON o.id = l.operation_id '
      "WHERE l.product_id = ? AND o.status = 'DRAFT' LIMIT 1",
      [product.id],
    );
    if (draft.isNotEmpty) throw StateError(unitChangeDuringStocktakeMessage);

    // The average cost is per SMALLEST unit, so it rescales inversely to
    // the stock quantities: when the biggest unit's factor moves
    // oldTotal -> newTotal, stock multiplies by newTotal/oldTotal and the
    // cost per smallest unit multiplies by oldTotal/newTotal, keeping the
    // stock's total value identical.
    final productRows = await txn.query(
      'products',
      columns: ['avg_cost_mm'],
      where: 'id = ?',
      whereArgs: [product.id],
      limit: 1,
    );
    final avgCost = productRows.isEmpty
        ? null
        : (productRows.first['avg_cost_mm'] as num?)?.toInt();
    if (avgCost != null) {
      await txn.update(
        'products',
        {'avg_cost_mm': rescaleMilliunits(avgCost, newTotal, oldTotal)},
        where: 'id = ?',
        whereArgs: [product.id],
      );
    }

    final stocks = await txn.query(
      'store_inventory',
      where: 'product_id = ? AND deleted_at IS NULL',
      whereArgs: [product.id],
      orderBy: 'store_id ASC',
    );
    if (stocks.isEmpty) return;
    int rescale(int v) => rescaleMilliunits(v, oldTotal, newTotal);

    String? actor;
    Future<String> actorId() async {
      if (actor != null) return actor!;
      if (actorUserId != null && actorUserId.isNotEmpty) {
        return actor = actorUserId;
      }
      final owners = await txn.query(
        'users',
        columns: ['id'],
        where: "role = 'OWNER' AND deleted_at IS NULL",
        orderBy: 'created_at ASC',
        limit: 1,
      );
      if (owners.isEmpty) {
        throw StateError('Sign in again before changing unit sizes.');
      }
      return actor = owners.single['id'] as String;
    }

    final posting = StockPosting(_uuid);
    final now = DateTime.now();
    final nowText = now.toIso8601String();
    String units(int m) =>
        m % 1000 == 0 ? '${m ~/ 1000}' : (m / 1000).toString();
    final note = 'Unit size change: ${units(oldTotal)} to ${units(newTotal)} '
        'smallest units per ${product.unit}; ${product.unit} count kept.';
    for (final stock in stocks) {
      final onHand = (stock['on_hand_milliunits'] as num).toInt();
      final reorder = (stock['reorder_milliunits'] as num?)?.toInt() ?? 0;
      final delta = rescale(onHand) - onHand;
      if (delta != 0) {
        final userId = await actorId();
        final opId = _uuid.v4();
        await txn.insert('stock_operations', {
          'id': opId,
          'kind': 'ADJUSTMENT',
          'status': 'POSTED',
          'store_id': stock['store_id'],
          'to_store_id': null,
          'notes': note,
          'created_by': userId,
          'created_at': nowText,
          'posted_at': nowText,
        });
        await posting.applyBalanceDelta(
          txn,
          stock: stock,
          deltaMilliunits: delta,
          kind: delta > 0 ? 'ADJUSTMENT_IN' : 'ADJUSTMENT_OUT',
          quantityMilliunits: delta.abs(),
          operationId: opId,
          seq: 0,
          userId: userId,
          occurredAt: now,
        );
        await posting.audit(
          txn,
          userId,
          'STOCK_UNIT_RESCALE',
          '${product.id} @ ${stock['store_id']} delta=$delta',
        );
        await posting.enqueueOperation(txn, opId);
      }
      final newReorder = rescale(reorder);
      if (newReorder != reorder) {
        await txn.update(
          'store_inventory',
          {'reorder_milliunits': newReorder, 'updated_at': nowText},
          where: 'id = ?',
          whereArgs: [stock['id']],
        );
        final row = Map<String, Object?>.from((await txn.query(
          'store_inventory',
          where: 'id = ?',
          whereArgs: [stock['id']],
          limit: 1,
        )).single)
          ..remove('cloud_on_hand_milliunits');
        await SyncOutbox.upsertRow(
          txn,
          entityType: SyncEntities.storeInventory,
          entityId: stock['id'] as String,
          row: row,
        );
      }
    }
  }

  /// Rescales a smallest-unit quantity when the biggest unit's total factor
  /// moves from [oldTotal] to [newTotal], keeping the biggest-unit count
  /// (half-up, the same rounding as every other unit conversion).
  static int rescaleMilliunits(int value, int oldTotal, int newTotal) {
    if (value == 0 || oldTotal == newTotal) return value;
    final negative = value < 0;
    final scaled = (value.abs() * newTotal * 2 + oldTotal) ~/ (oldTotal * 2);
    return negative ? -scaled : scaled;
  }

  /// Queues the saved name for the cloud, inside the caller's transaction.
  ///
  /// The row is read back rather than serialised from the argument so what gets
  /// pushed is exactly what committed — including the `updated_at` the server
  /// compares against when two devices have edited the same name. A product is
  /// master data, not ledger: the newest payload wins, so a rename or a price
  /// edit re-stages the entity instead of being dropped as a duplicate.
  static Future<void> _enqueue(DatabaseExecutor txn, String id) async {
    final rows = await txn.query(
      'products',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.product,
      entityId: id,
      row: rows.first,
    );
  }

  /// Saved names are POS search shortcuts, so two products sharing a name make
  /// tapping ambiguous. Enforce uniqueness here (case-insensitive, trimmed)
  /// rather than with a raw UNIQUE index, which would fail the migration on
  /// any duplicates that already exist and fights the "code is the unique key"
  /// design. Blocks against every product, active or not, so a deactivated
  /// name can be reactivated instead of recreated.
  Future<void> _ensureNameIsUnique(
    DatabaseExecutor executor,
    String name, {
    String? excludeId,
  }) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return; // empty names are rejected by the form.
    final maps = await executor.query(
      'products',
      columns: ['id'],
      where:
          'LOWER(TRIM(name)) = LOWER(TRIM(?))'
          '${excludeId != null ? ' AND id <> ?' : ''}',
      whereArgs: excludeId != null ? [trimmed, excludeId] : [trimmed],
      limit: 1,
    );
    if (maps.isNotEmpty) {
      throw Exception(
        'A saved name "$trimmed" already exists. Names must be unique.',
      );
    }
  }

  @override
  Future<void> deactivate(String id) =>
      _setActive(id, false);

  @override
  Future<void> reactivate(String id) =>
      _setActive(id, true);

  Future<void> _setActive(String id, bool active) =>
      _db.transaction((txn) async {
        await requireAction(txn, SyncOutbox.signedInUserId, 'item_delete');
        final before = await _row(txn, id);
        await txn.update(
          'products',
          {
            'is_active': active ? 1 : 0,
            'updated_at': DateTime.now().toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        if (before != null) {
          await AuditChanges.product(
            txn,
            before,
            (await _row(txn, id))!,
          );
        }
        await _enqueue(txn, id);
      });

  static Future<Map<String, Object?>?> _row(
    DatabaseExecutor txn,
    String id,
  ) async => (await txn.query(
    'products',
    where: 'id = ?',
    whereArgs: [id],
  )).firstOrNull;

  @override
  Future<Product?> getById(String id) async {
    final maps = await _db.query(
      'products',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );

    if (maps.isEmpty) return null;
    return Product.fromMap(maps.first);
  }

  @override
  Future<String> ensureCode(String id) async {
    final maps = await _db.query(
      'products',
      columns: ['code'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (maps.isEmpty) throw Exception('Product not found.');
    final existing = maps.first['code'] as String?;
    if (existing != null && existing.isNotEmpty) return existing;
    // Products created before the inventory foundation carry no SKU; a UUID
    // is the stable stand-in, matching the sync applier's rule for cloud
    // rows without a code.
    final code = _uuid.v4();
    await _db.transaction((txn) async {
      await txn.update(
        'products',
        {'code': code, 'updated_at': DateTime.now().toIso8601String()},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueue(txn, id);
    });
    return code;
  }

  @override
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) {
    return SqfliteInventoryRepository(_db).setOnHandThroughLedger(
      productId: productId,
      storeId: storeId,
      deltaMilliunits: deltaMilliunits,
      reason: reason,
      userId: userId,
    );
  }

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) {
    return SqfliteInventoryRepository(_db).reorderTo(
      productId: productId,
      storeId: storeId,
      newOnHandMilliunits: newOnHandMilliunits,
      reason: reason,
      userId: userId,
    );
  }

  @override
  Future<List<Product>> getAllActive() async {
    final maps = await _db.query(
      'products',
      where: 'is_active = ?',
      whereArgs: [1],
      orderBy: 'name ASC',
    );

    return maps.map((map) => Product.fromMap(map)).toList();
  }

  /// Deactivated names are kept for history; the Saved Names screen can
  /// bring them back instead of recreating them.
  @override
  Future<List<Product>> getAllInactive() async {
    final maps = await _db.query(
      'products',
      where: 'is_active = ?',
      whereArgs: [0],
      orderBy: 'name ASC',
    );

    return maps.map((map) => Product.fromMap(map)).toList();
  }
}
