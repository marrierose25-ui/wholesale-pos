import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

import 'sqflite_inventory_repository.dart';

class SqfliteProductRepository implements ProductRepository {
  final Database _db;

  SqfliteProductRepository(this._db);

  static const _uuid = Uuid();

  @override
  Future<void> save(Product product) async {
    await _db.transaction((txn) async {
      await _ensureNameIsUnique(txn, product.name, excludeId: null);
      await txn.insert('products', product.toMap());
      await _enqueue(txn, product.id);
    });
  }

  /// Updates name, default price and active flag. Used by the Saved Names
  /// screen for rename, price edits and deactivate/reactivate.
  @override
  Future<void> update(Product product) async {
    await _db.transaction((txn) async {
      await _ensureNameIsUnique(txn, product.name, excludeId: product.id);
      await _refuseUnitChainChangeWithStock(txn, product);
      await txn.update(
        'products',
        product.toMap(),
        where: 'id = ?',
        whereArgs: [product.id],
      );
      await _enqueue(txn, product.id);
    });
  }

  /// Message shown when a unit-size change is refused (MU-02).
  static const String unitChainLockedMessage =
      'This product already has stock or transaction history, so its unit '
      'sizes cannot be changed.';

  /// MU-02: a product's conversion chain (how many of each unit fit in the
  /// one above) may not change once stock or movement history exists,
  /// because every stored quantity is in smallest-unit milliunits and would
  /// silently mean a different amount. Relabelling a unit without changing
  /// a factor stays allowed, matching the product wizard's rule. Checked in
  /// the same transaction as the write, so the UI check is not the only gate.
  static Future<void> _refuseUnitChainChangeWithStock(
    DatabaseExecutor txn,
    Product product,
  ) async {
    final rows = await txn.query(
      'products',
      columns: ['pack_units_json'],
      where: 'id = ?',
      whereArgs: [product.id],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final before = [
      for (final unit in Product.packUnitsFromJson(rows.single['pack_units_json']))
        unit.factorMilliunits,
    ];
    final after = [for (final unit in product.packUnits) unit.factorMilliunits];
    final same = before.length == after.length &&
        Iterable<int>.generate(before.length).every(
          (i) => before[i] == after[i],
        );
    if (same) return;
    final stock = await txn.rawQuery(
      'SELECT 1 FROM store_inventory '
      'WHERE product_id = ? AND on_hand_milliunits <> 0 LIMIT 1',
      [product.id],
    );
    final moves = stock.isNotEmpty
        ? stock
        : await txn.rawQuery(
            'SELECT 1 FROM stock_movements WHERE product_id = ? LIMIT 1',
            [product.id],
          );
    if (moves.isNotEmpty) throw StateError(unitChainLockedMessage);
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
  Future<void> deactivate(String id) async {
    await _db.transaction((txn) async {
      await txn.update(
        'products',
        {'is_active': 0, 'updated_at': DateTime.now().toIso8601String()},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueue(txn, id);
    });
  }

  @override
  Future<void> reactivate(String id) async {
    await _db.transaction((txn) async {
      await txn.update(
        'products',
        {'is_active': 1, 'updated_at': DateTime.now().toIso8601String()},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueue(txn, id);
    });
  }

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
