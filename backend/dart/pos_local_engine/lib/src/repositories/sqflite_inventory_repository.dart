import 'package:sqflite/sqflite.dart';

import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';
import 'ensure_product_category.dart';
import 'sqflite_stock_operations_repository.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/catalog.dart';
import 'audit_changes.dart';

/// SQLite [InventoryRepository]: stores and per-store product stock.
///
/// Every write runs in one transaction that also enqueues the sync outbox,
/// so a store or stock record can never be saved locally without queueing
/// its cloud copy — and a failure rolls the whole write back.
class SqfliteInventoryRepository
    implements
        InventoryRepository,
        PosInventoryRepository,
        StorePosConfigurationRepository {
  final Database _db;

  SqfliteInventoryRepository(this._db);

  static const _uuid = Uuid();

  // ------------------------------------------------------------------
  // Stores
  // ------------------------------------------------------------------

  @override
  Future<List<Store>> getStores() async {
    final maps = await _db.query(
      'stores',
      where: 'deleted_at IS NULL',
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return maps.map(Store.fromMap).toList();
  }

  @override
  Future<List<PosSellableStore>> getSellableStores() async {
    final maps = await _db.query(
      'stores',
      columns: ['id', 'name', 'auto_picklist'],
      where: 'deleted_at IS NULL AND pos_direct_deduction = 1',
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return [
      for (final row in maps)
        PosSellableStore(
          id: row['id'] as String,
          name: row['name'] as String,
          autoPicklist: row['auto_picklist'] == 1,
        ),
    ];
  }

  @override
  Future<List<PosInventoryProductMatch>> searchProducts({
    required String storeId,
    required String query,
    int limit = 20,
  }) async {
    final boundedLimit = limit.clamp(1, 50);
    final rows = await _db.rawQuery(
      '''
      SELECT p.id, p.name, p.code, p.category, p.unit, p.pack_units_json,
             p.selling_price_minor_units, p.discount_price_minor_units,
             p.workers_price_minor_units, p.is_active,
             p.created_at, p.updated_at,
             si.on_hand_milliunits, s.name AS store_name
      FROM store_inventory si
      JOIN stores s ON s.id = si.store_id
      JOIN products p ON p.id = si.product_id
      WHERE s.id = ?1
        AND s.deleted_at IS NULL
        AND s.pos_direct_deduction = 1
        AND si.deleted_at IS NULL
        AND p.is_active = 1
        AND (instr(lower(p.name), lower(?2)) > 0
          OR instr(lower(p.code), lower(?2)) > 0)
      ORDER BY p.name COLLATE NOCASE ASC
      LIMIT ?3
      ''',
      [storeId, query.trim(), boundedLimit],
    );
    if (rows.isEmpty) return const [];

    final productIds = rows.map((row) => row['id'] as String).toList();
    final imageRows = await _db.query(
      'product_images',
      columns: ['product_id', 'sort_order', 'image_id', 'jpeg_bytes'],
      where: 'product_id IN (${List.filled(productIds.length, '?').join(',')})',
      whereArgs: productIds,
      orderBy: 'sort_order ASC, image_id ASC',
    );
    final imagesByProduct = <String, String>{};
    for (final row in imageRows) {
      final bytes = row['jpeg_bytes'] as List<int>? ?? const <int>[];
      if (bytes.isNotEmpty) {
        imagesByProduct.putIfAbsent(
          row['product_id'] as String,
          () => base64Encode(bytes),
        );
      }
    }
    return [
      for (final row in rows)
        PosInventoryProductMatch(
          product: _withImage(
            Product.fromMap(row),
            imagesByProduct[row['id'] as String],
          ),
          storeId: storeId,
          storeName: row['store_name'] as String,
          onHandMilliunits: (row['on_hand_milliunits'] as num?)?.toInt() ?? 0,
        ),
    ];
  }

  @override
  Future<void> createStore(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw Exception('A store name is required.');
    }
    final now = DateTime.now();
    final store = Store(
      id: _uuid.v4(),
      name: trimmed,
      createdAt: now,
      updatedAt: now,
    );
    await _db.transaction((txn) async {
      await _ensureStoreNameUnique(txn, trimmed);
      await txn.insert('stores', store.toMap());
      await _enqueueStore(txn, store.id);
    });
  }

  @override
  Future<void> renameStore(String id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw Exception('A store name is required.');
    }
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'stores',
        columns: ['id', 'name'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw Exception('Store not found.');
      if (((rows.first['name'] as String?) ?? '').trim() == trimmed) return;
      final dup = await txn.query(
        'stores',
        columns: ['id'],
        where:
            'LOWER(TRIM(name)) = LOWER(TRIM(?)) AND deleted_at IS NULL '
            'AND id <> ?',
        whereArgs: [trimmed, id],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw Exception('A store named "$trimmed" already exists.');
      }
      await txn.update(
        'stores',
        {'name': trimmed, 'updated_at': DateTime.now().toIso8601String()},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueueStore(txn, id);
    });
  }

  @override
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {
    throw Exception(
      'Owner authorization is required to change a store POS setting.',
    );
  }

  @override
  Future<void> setStoreAutoPicklist(String id, bool enabled) async {
    throw Exception(
      'Owner authorization is required to change a store POS setting.',
    );
  }

  @override
  Future<void> setStorePosDirectDeductionAsOwner(
    String id,
    bool enabled, {
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      final actor = await txn.query(
        'users',
        columns: const ['role', 'is_active'],
        where: 'id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (actor.isEmpty ||
          actor.single['role'] != 'OWNER' ||
          actor.single['is_active'] != 1) {
        throw Exception('Only an active owner can classify a POS store.');
      }
      final rows = await txn.query(
        'stores',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw Exception('Store not found.');
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'stores',
        {'pos_direct_deduction': enabled ? 1 : 0, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueueStore(txn, id);
    });
  }

  @override
  Future<void> setStoreAutoPicklistAsOwner(
    String id,
    bool enabled, {
    required String userId,
  }) async {
    await _db.transaction((txn) async {
      final actor = await txn.query(
        'users',
        columns: const ['role', 'is_active'],
        where: 'id = ?',
        whereArgs: [userId],
        limit: 1,
      );
      if (actor.isEmpty ||
          actor.single['role'] != 'OWNER' ||
          actor.single['is_active'] != 1) {
        throw Exception('Only an active owner can classify a POS store.');
      }
      final rows = await txn.query(
        'stores',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw Exception('Store not found.');
      final now = DateTime.now().toIso8601String();
      await txn.update(
        'stores',
        {'auto_picklist': enabled ? 1 : 0, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueueStore(txn, id);
    });
  }

  /// Case-insensitive, whitespace-insensitive duplicate check against live
  /// stores. The `stores_name_unique` index is the hard backstop for races;
  /// this check exists to return a friendly message first.
  static Future<void> _ensureStoreNameUnique(
    DatabaseExecutor txn,
    String name,
  ) async {
    final rows = await txn.query(
      'stores',
      columns: ['id'],
      where: 'LOWER(TRIM(name)) = LOWER(TRIM(?)) AND deleted_at IS NULL',
      whereArgs: [name],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      throw Exception('A store named "$name" already exists.');
    }
  }

  @override
  Future<void> deleteStore(String id) async {
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'stores',
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [id],
        limit: 1,
      );
      if (rows.isEmpty) throw Exception('Store not found.');

      // A store is deletable when every product's on-hand at that store is
      // zero — zero-stock rows are cleaned up together with the store.
      final zeroStockCheck = await txn.rawQuery(
        '''
        SELECT COUNT(*) AS c
        FROM store_inventory
        WHERE store_id = ? AND deleted_at IS NULL AND on_hand_milliunits != 0
        ''',
        [id],
      );
      final nonZero = zeroStockCheck.single['c'] as int;
      if (nonZero > 0) {
        throw Exception(
          'This store still has stock. Remove all inventory before deleting it.',
        );
      }

      final waiting = await _storeWaiting(txn, id);
      if (waiting != null) throw Exception(waiting);

      final nowText = DateTime.now().toIso8601String();
      // Soft-delete the store.
      await txn.update(
        'stores',
        {'deleted_at': nowText, 'updated_at': nowText},
        where: 'id = ?',
        whereArgs: [id],
      );
      // Clean up all zero-stock rows for this store (they contribute nothing
      // and would otherwise leave ghost data).
      await txn.update(
        'store_inventory',
        {'deleted_at': nowText, 'updated_at': nowText},
        where: 'store_id = ? AND deleted_at IS NULL',
        whereArgs: [id],
      );
      await _enqueueStore(txn, id);
    });
  }

  Future<String?> _storeWaiting(DatabaseExecutor txn, String storeId) async {
    final customers = (await txn.rawQuery('''
      SELECT COUNT(DISTINCT customer_id) AS n FROM (
        SELECT COALESCE(s.customer_id, s.id) AS customer_id
        FROM sales s JOIN sale_items i ON i.sale_id = s.id
        WHERE s.status = 'COMPLETED' AND s.collect_later = 1 AND i.stock_store_id = ?
          AND (COALESCE(i.billing_quantity_milliunits, 0) * COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000
            > (SELECT COALESCE(SUM(CASE WHEN p.kind = 'UNDO_PICKUP' THEN -p.quantity_milliunits ELSE p.quantity_milliunits END), 0) FROM sale_pickups p WHERE p.sale_item_id = i.id)
        UNION
        SELECT o.customer_id FROM bulk_orders o JOIN bulk_order_lines l ON l.order_id = o.id
        WHERE o.archived_at IS NOT NULL AND o.store_id = ? AND l.deleted_at IS NULL
          AND EXISTS (SELECT 1 FROM bulk_order_takes t WHERE t.line_id = l.id AND t.kind = 'LATER')
          AND l.quantity_milliunits - l.cancelled_milliunits > (
            SELECT COALESCE(SUM(CASE t.kind WHEN 'TAKE' THEN t.quantity_milliunits
              WHEN 'RETURN' THEN -t.quantity_milliunits ELSE 0 END), 0)
            FROM bulk_order_takes t WHERE t.line_id = l.id)
      )
    ''', [storeId, storeId])).single['n'] as int;
    if (customers > 0) {
      return customers == 1 ? '1 customer still has ቀሪ እቃ from this store.'
          : '$customers customers still have ቀሪ እቃ from this store.';
    }
    final fakturs = (await txn.rawQuery('''
      SELECT COUNT(DISTINCT o.id) AS n FROM bulk_orders o
      JOIN bulk_order_lines l ON l.order_id = o.id
      WHERE o.status = 'OPEN' AND o.archived_at IS NULL AND o.store_id = ? AND l.deleted_at IS NULL
    ''', [storeId])).single['n'] as int;
    if (fakturs > 0) {
      return fakturs == 1 ? '1 faktur that is not finished uses this store.'
          : '$fakturs fakturs that are not finished use this store.';
    }
    final lists = await txn.rawQuery('''
      SELECT 1 FROM picklist_items i JOIN picklists p ON p.id = i.picklist_id
      LEFT JOIN sale_items s ON s.id = i.sale_item_id
      WHERE i.deleted_at IS NULL AND p.deleted_at IS NULL AND i.requested_qty > i.taken_qty
        AND (i.pickup_store_id = ? OR s.stock_store_id = ?) LIMIT 1
    ''', [storeId, storeId]);
    return lists.isEmpty ? null : 'A Warehouse list still has goods to give from this store.';
  }

  // ------------------------------------------------------------------
  // Inventory reads
  // ------------------------------------------------------------------

  @override
  Future<List<InventoryItem>> getInventory({String? storeId}) async {
    // Live stock records, joined to their store for the display name. For a
    // single-store view the stock row is filtered to that store; for "All
    // stores" every record rides along and the item aggregates them.
    final stockMaps = await _db.query(
      'store_inventory si JOIN stores s ON s.id = si.store_id',
      columns: [
        'si.id',
        'si.store_id',
        'si.product_id',
        'si.on_hand_milliunits',
        'si.reorder_milliunits',
        's.name AS store_name',
      ],
      where:
          'si.deleted_at IS NULL AND s.deleted_at IS NULL'
          '${storeId != null ? ' AND si.store_id = ?' : ''}',
      whereArgs: storeId != null ? [storeId] : null,
      orderBy: 's.name COLLATE NOCASE ASC',
    );
    if (stockMaps.isEmpty) return const [];

    final productIds = stockMaps
        .map((m) => m['product_id'] as String)
        .toSet()
        .toList();
    // Chunk the IN list so a large catalogue never hits SQLite's variable
    // limit; product catalogues here are small, but the bound is cheap.
    final productMaps = <Map<String, dynamic>>[];
    for (var i = 0; i < productIds.length; i += 500) {
      final chunk = productIds.sublist(
        i,
        i + 500 > productIds.length ? productIds.length : i + 500,
      );
      final placeholders = List.filled(chunk.length, '?').join(',');
      productMaps.addAll(
        await _db.query(
          'products',
          where: 'is_active = 1 AND id IN ($placeholders)',
          whereArgs: chunk,
        ),
      );
    }
    // Photos are BLOBs in product_images — hydrate them only for the
    // inventory list (the one screen that renders avatars), so catalogue and
    // sync reads never pay for image bytes.
    final imagesByProduct = await _loadPrimaryImages(productIds);
    final productsById = {
      for (final m in productMaps)
        m['id'] as String: _withImage(
          Product.fromMap(m),
          imagesByProduct[m['id'] as String],
        ),
    };

    final stocksByProduct = <String, List<StoreStock>>{};
    for (final m in stockMaps) {
      final productId = m['product_id'] as String;
      if (!productsById.containsKey(productId)) continue;
      (stocksByProduct[productId] ??= []).add(
        StoreStock(
          storeId: m['store_id'] as String,
          storeName: m['store_name'] as String,
          onHandMilliunits: (m['on_hand_milliunits'] as num?)?.toInt() ?? 0,
          reorderMilliunits: (m['reorder_milliunits'] as num?)?.toInt() ?? 0,
        ),
      );
    }

    final items =
        [
          for (final entry in stocksByProduct.entries)
            InventoryItem(
              product: productsById[entry.key]!,
              stocks: entry.value,
            ),
        ]..sort(
          (a, b) => a.product.name.toLowerCase().compareTo(
            b.product.name.toLowerCase(),
          ),
        );
    return items;
  }

  @override
  Future<(List<InventoryItem>, String?)> getInventoryPage({
    String? storeId,
    int limit = 20,
    String? cursor,
  }) async {
    // Page by the compound lower-case name/id order. The id tie-breaker also
    // handles duplicate names. Cursors are opaque hex-encoded JSON tuples.
    final boundedLimit = limit.clamp(1, 200);
    String? cursorName;
    String? cursorId;
    if (cursor != null) {
      try {
        final decoded = jsonDecode(utf8.decode(_decodeHexCursor(cursor)));
        if (decoded is! List ||
            decoded.length != 2 ||
            decoded[0] is! String ||
            decoded[1] is! String ||
            (decoded[0] as String).isEmpty ||
            (decoded[1] as String).isEmpty) {
          throw const FormatException('Invalid inventory cursor.');
        }
        cursorName = decoded[0] as String;
        cursorId = decoded[1] as String;
      } catch (_) {
        throw ArgumentError('Inventory page cursor is invalid.');
      }
    }

    // Build the where clause for distinct products. Products have no
    // deleted_at column — visibility is governed by is_active, which the
    // screen filters client-side.
    final whereParts = <String>[];
    final whereArgs = <Object>[];
    // Every listed product must have at least one live stock row.
    if (storeId == null) {
      whereParts.add(
        'EXISTS (SELECT 1 FROM store_inventory si WHERE si.product_id = p.id AND si.deleted_at IS NULL)',
      );
    } else {
      whereParts.add(
        'EXISTS (SELECT 1 FROM store_inventory si WHERE si.product_id = p.id AND si.store_id = ? AND si.deleted_at IS NULL)',
      );
      whereArgs.add(storeId);
    }
    if (cursorName != null && cursorId != null) {
      whereParts.add(
        '(LOWER(p.name) COLLATE BINARY > ? OR '
        '(LOWER(p.name) COLLATE BINARY = ? AND p.id COLLATE BINARY > ?))',
      );
      whereArgs.addAll([cursorName, cursorName, cursorId]);
    }
    final productMaps = List<Map<String, Object?>>.from(
      await _db.query(
        'products p',
        columns: [
          'id',
          'name',
          'code',
          'category',
          'unit',
          'pack_units_json',
          'selling_price_minor_units',
          'discount_price_minor_units',
          'bought_price_minor_units',
          'workers_price_minor_units',
          'avg_cost_mm',
          'weight_text',
          'description_text',
          'is_active',
          'created_at',
          'updated_at',
        ],
        where: whereParts.join(' AND '),
        whereArgs: whereArgs.isEmpty ? null : whereArgs,
        orderBy: 'LOWER(p.name) COLLATE BINARY ASC, p.id COLLATE BINARY ASC',
        limit: boundedLimit + 1,
      ),
    );
    if (productMaps.isEmpty) return (const <InventoryItem>[], null);
    final hasMore = productMaps.length > boundedLimit;
    if (hasMore) productMaps.removeLast();

    final productIds = productMaps.map((m) => m['id'] as String).toList();

    // Load images for these products
    final imagesByProduct = await _loadPrimaryImages(productIds);

    // Hydrate products with images
    final productsById = {
      for (final m in productMaps)
        m['id'] as String: _withImage(
          Product.fromMap(m),
          imagesByProduct[m['id'] as String],
        ),
    };

    // Now load ALL stock rows for these products (not limited by page size)
    // This ensures each product appears exactly once with all its stores
    final stockWhereParts = <String>[
      'si.deleted_at IS NULL',
      's.deleted_at IS NULL',
    ];
    final stockWhereArgs = <Object>[];
    stockWhereParts.add(
      'si.product_id IN (${List.filled(productIds.length, '?').join(',')})',
    );
    stockWhereArgs.addAll(productIds);
    if (storeId != null) {
      stockWhereParts.add('si.store_id = ?');
      stockWhereArgs.add(storeId);
    }

    final stockMaps = await _db.query(
      'store_inventory si JOIN stores s ON s.id = si.store_id',
      columns: [
        'si.product_id',
        'si.store_id',
        'si.on_hand_milliunits',
        'si.reorder_milliunits',
        's.name AS store_name',
      ],
      where: stockWhereParts.join(' AND '),
      whereArgs: stockWhereArgs,
      orderBy: 's.name COLLATE NOCASE ASC',
    );

    // Group stocks by product
    final stocksByProduct = <String, List<StoreStock>>{};
    for (final m in stockMaps) {
      final productId = m['product_id'] as String;
      if (!productsById.containsKey(productId)) continue;
      (stocksByProduct[productId] ??= []).add(
        StoreStock(
          storeId: m['store_id'] as String,
          storeName: m['store_name'] as String,
          onHandMilliunits: (m['on_hand_milliunits'] as num?)?.toInt() ?? 0,
          reorderMilliunits: (m['reorder_milliunits'] as num?)?.toInt() ?? 0,
        ),
      );
    }

    // Build inventory items, preserving the sort order from the product query
    final items = <InventoryItem>[];
    for (final m in productMaps) {
      final productId = m['id'] as String;
      final product = productsById[productId];
      if (product != null) {
        items.add(
          InventoryItem(
            product: product,
            stocks: stocksByProduct[productId] ?? const [],
          ),
        );
      }
    }

    // Only return a continuation token when an additional row exists.
    final last = productMaps.last;
    final nextCursor = hasMore
        ? _encodeHexCursor(
            jsonEncode([
              (last['name'] as String).toLowerCase(),
              last['id'] as String,
            ]),
          )
        : null;

    return (items, nextCursor);
  }

  Future<Map<String, String>> _loadPrimaryImages(
    List<String> productIds,
  ) async {
    final result = <String, String>{};
    for (var i = 0; i < productIds.length; i += 500) {
      final chunk = productIds.sublist(
        i,
        i + 500 > productIds.length ? productIds.length : i + 500,
      );
      final rows = await _db.query(
        'product_images',
        columns: const ['product_id', 'sort_order', 'image_id', 'jpeg_bytes'],
        where: 'product_id IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
        orderBy: 'sort_order ASC, image_id ASC',
      );
      for (final row in rows) {
        final bytes = row['jpeg_bytes'] as List<int>? ?? const <int>[];
        if (bytes.isEmpty) continue;
        result.putIfAbsent(
          row['product_id'] as String,
          () => base64Encode(bytes),
        );
      }
    }
    return result;
  }

  Product _withImage(Product p, String? imageData) => Product(
    id: p.id,
    name: p.name,
    code: p.code,
    category: p.category,
    weightText: p.weightText,
    descriptionText: p.descriptionText,
    unit: p.unit,
    packUnits: p.packUnits,
    sellingPriceMinorUnits: p.sellingPriceMinorUnits,
    discountPriceMinorUnits: p.discountPriceMinorUnits,
    boughtPriceMinorUnits: p.boughtPriceMinorUnits,
    workersPriceMinorUnits: p.workersPriceMinorUnits,
    avgCostMm: p.avgCostMm,
    imageData: imageData,
    imageId: p.imageId,
    isActive: p.isActive,
    createdAt: p.createdAt,
    updatedAt: p.updatedAt,
  );

  // ------------------------------------------------------------------
  // Product creation (atomic)
  // ------------------------------------------------------------------

  @override
  Future<void> createProductWithStock({
    required Product product,
    required String storeId,
    required int onHandMilliunits,
    required int reorderMilliunits,
  }) async {
    final name = product.name.trim();
    if (name.isEmpty) throw Exception('A product name is required.');
    if (product.unit.trim().isEmpty) {
      throw Exception('A unit is required.');
    }
    if ((product.discountPriceMinorUnits ?? 0) > product.sellingPriceMinorUnits) throw Exception('The discount price is above the selling price.');
    if (product.sellingPriceMinorUnits < 0 ||
        product.boughtPriceMinorUnits < 0 ||
        product.workersPriceMinorUnits < 0) {
      throw Exception('Prices cannot be negative.');
    }
    if (onHandMilliunits < 0 || reorderMilliunits < 0) {
      throw Exception('Quantities cannot be negative.');
    }

    final now = DateTime.now();
    // `code` is the catalogue's UNIQUE NOT NULL column; the wizard has no
    // barcode field, so the id is the stable stand-in (same convention the
    // sync applier uses for cloud rows without a code).
    final id = product.id.isEmpty ? _uuid.v4() : product.id;
    final resolved = Product(
      id: id,
      name: name,
      code: product.code.isEmpty ? id : product.code,
      category: product.category,
      weightText: product.weightText,
      descriptionText: product.descriptionText,
      unit: product.unit.trim(),
      packUnits: product.packUnits,
      sellingPriceMinorUnits: product.sellingPriceMinorUnits,
      discountPriceMinorUnits: product.discountPriceMinorUnits,
      boughtPriceMinorUnits: product.boughtPriceMinorUnits,
      workersPriceMinorUnits: product.workersPriceMinorUnits,
      imageData: product.imageData,
      isActive: true,
      createdAt: now,
      updatedAt: now,
    );

    // Deterministic relationship identity: the pair IS the identity, so two
    // devices recording stock for the same product+store converge on one
    // canonical row instead of inventing competing UUIDs.
    final stock = StoreInventory(
      id: 'si_${storeId}_${resolved.id}',
      storeId: storeId,
      productId: resolved.id,
      onHandMilliunits: onHandMilliunits,
      reorderMilliunits: reorderMilliunits,
      createdAt: now,
      updatedAt: now,
    );

    await _db.transaction((txn) async {
      // Same case-insensitive uniqueness rule SqfliteProductRepository
      // enforces, checked inside the transaction so a concurrent create
      // cannot slip a duplicate past it (the DB has no name UNIQUE index by
      // design — `code` is the unique key).
      final dup = await txn.query(
        'products',
        columns: ['id'],
        where: 'LOWER(TRIM(name)) = LOWER(TRIM(?))',
        whereArgs: [name],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw Exception('A product named "$name" already exists.');
      }
      // The store must exist and be live — inventory without a store is
      // exactly what the wizard forbids.
      final storeRows = await txn.query(
        'stores',
        columns: ['id'],
        where: 'id = ? AND deleted_at IS NULL',
        whereArgs: [storeId],
        limit: 1,
      );
      if (storeRows.isEmpty) {
        throw Exception('The selected store no longer exists.');
      }

      await ensureProductCategory(txn, resolved.category);
      await txn.insert('products', resolved.toMap());
      await AuditChanges.product(txn, null, resolved.toMap());
      await _seedProductAverageCost(txn, resolved);
      // Photo bytes live in product_images (BLOB), never on the product row —
      // same split as cash_movement_photos. imageData arrives as base64 and
      // is bounded by the same budget the proof-photo pipeline guarantees;
      // the server enforces the identical cap, so reject early and atomically.
      if (resolved.imageData != null && resolved.imageData!.isNotEmpty) {
        if (resolved.imageData!.length > 400000) {
          throw Exception('Product image is too large.');
        }
        // The composite PK (product_id, image_id) needs a stable image id;
        // the product row's imageId column carries it for re-reads.
        final imageId = resolved.imageId ?? _uuid.v4();
        await txn.update(
          'products',
          {'image_id': imageId},
          where: 'id = ?',
          whereArgs: [resolved.id],
        );
        await txn.insert('product_images', {
          'product_id': resolved.id,
          'image_id': imageId,
          'sort_order': 0, // primary image
          'jpeg_bytes': base64Decode(resolved.imageData!),
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
        // The image rides its own sync entity so product payloads never
        // carry bytes; the image id is the stable entity identity.
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.productImage,
          entityId: '${resolved.id}:${imageId}',
          payload: {
            SyncEntities.payloadKeys[SyncEntities.productImage]!: {
              'product_id': resolved.id,
              'image_id': imageId,
              'image_data': resolved.imageData,
              'created_at': now.toIso8601String(),
              'updated_at': now.toIso8601String(),
              'deleted_at': null,
            },
          },
        );
      }
      await txn.insert('store_inventory', {
        ...stock.toMap(),
        'cloud_on_hand_milliunits': onHandMilliunits,
      });

      // Queue the product first, then its stock record: the server applies
      // master data before dependents anyway, but keeping the order honest
      // costs nothing. The image entry above lands between them.
      await _enqueueProduct(txn, resolved.id);
      await _enqueueInventory(txn, stock.id);
    });
  }

  @override
  Future<void> createProductWithStockMulti({
    required Product product,
    required List<MultiStoreStock> storeStocks,
  }) async {
    final name = product.name.trim();
    if (name.isEmpty) throw Exception('A product name is required.');
    if (product.unit.trim().isEmpty) {
      throw Exception('A unit is required.');
    }
    if ((product.discountPriceMinorUnits ?? 0) > product.sellingPriceMinorUnits) throw Exception('The discount price is above the selling price.');
    if (product.sellingPriceMinorUnits < 0 ||
        product.boughtPriceMinorUnits < 0 ||
        product.workersPriceMinorUnits < 0) {
      throw Exception('Prices cannot be negative.');
    }
    for (final storeStock in storeStocks) {
      if (storeStock.onHandMilliunits < 0 || storeStock.reorderMilliunits < 0) {
        throw Exception('Quantities cannot be negative.');
      }
    }
    final now = DateTime.now();
    // `code` is the catalogue's UNIQUE NOT NULL column; the wizard has no
    // barcode field, so the id is the stable stand-in (same convention the
    // sync applier uses for cloud rows without a code).
    final id = product.id.isEmpty ? _uuid.v4() : product.id;
    final resolved = Product(
      id: id,
      name: name,
      code: product.code.isEmpty ? id : product.code,
      category: product.category,
      weightText: product.weightText,
      descriptionText: product.descriptionText,
      unit: product.unit.trim(),
      packUnits: product.packUnits,
      sellingPriceMinorUnits: product.sellingPriceMinorUnits,
      discountPriceMinorUnits: product.discountPriceMinorUnits,
      boughtPriceMinorUnits: product.boughtPriceMinorUnits,
      workersPriceMinorUnits: product.workersPriceMinorUnits,
      imageData: product.imageData,
      imageId: product.imageId,
      isActive: product.isActive,
      createdAt: now,
      updatedAt: now,
    );

    await _db.transaction((txn) async {
      // Same case-insensitive uniqueness rule SqfliteProductRepository
      // enforces, checked inside the transaction so a concurrent create
      // cannot slip a duplicate past it.
      final dup = await txn.query(
        'products',
        columns: ['id'],
        where: 'LOWER(TRIM(name)) = LOWER(TRIM(?))',
        whereArgs: [name],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw Exception('A product named "$name" already exists.');
      }
      // INV-05: every target store must be live, exactly like the
      // single-store path. Opening stock stays a direct balance (with
      // cloud_on_hand set to match), not a ledger movement: under the
      // current projection model an unsynced local movement is added on top
      // of cloud_on_hand, so a ledger write here would double the stock
      // after the next pull.
      for (final storeStock in storeStocks) {
        final storeRows = await txn.query(
          'stores',
          columns: ['id'],
          where: 'id = ? AND deleted_at IS NULL',
          whereArgs: [storeStock.storeId],
          limit: 1,
        );
        if (storeRows.isEmpty) {
          throw Exception('The selected store no longer exists.');
        }
      }

      await ensureProductCategory(txn, resolved.category);
      await txn.insert('products', resolved.toMap());
      await AuditChanges.product(txn, null, resolved.toMap());
      await _seedProductAverageCost(txn, resolved);
      // Photo bytes live in product_images (BLOB), never on the product row.
      if (resolved.imageData != null && resolved.imageData!.isNotEmpty) {
        if (resolved.imageData!.length > 400000) {
          throw Exception('Product image is too large.');
        }
        final imageId = resolved.imageId ?? _uuid.v4();
        await txn.update(
          'products',
          {'image_id': imageId},
          where: 'id = ?',
          whereArgs: [resolved.id],
        );
        await txn.insert('product_images', {
          'product_id': resolved.id,
          'image_id': imageId,
          'sort_order': 0, // primary image
          'jpeg_bytes': base64Decode(resolved.imageData!),
          'created_at': now.toIso8601String(),
          'updated_at': now.toIso8601String(),
        });
        await SyncOutbox.upsert(
          txn,
          entityType: SyncEntities.productImage,
          entityId: imageId,
          payload: {
            SyncEntities.payloadKeys[SyncEntities.productImage]!: {
              'product_id': resolved.id,
              'image_id': imageId,
              'image_data': resolved.imageData,
              'created_at': now.toIso8601String(),
              'updated_at': now.toIso8601String(),
              'deleted_at': null,
            },
          },
        );
      }

      // Insert one store_inventory row per store in the multi-store list.
      for (final storeStock in storeStocks) {
        final stock = StoreInventory(
          id: 'si_${storeStock.storeId}_${resolved.id}',
          storeId: storeStock.storeId,
          productId: resolved.id,
          onHandMilliunits: storeStock.onHandMilliunits,
          reorderMilliunits: storeStock.reorderMilliunits,
          createdAt: now,
          updatedAt: now,
        );
        await txn.insert('store_inventory', {
          ...stock.toMap(),
          'cloud_on_hand_milliunits': storeStock.onHandMilliunits,
        });
      }

      // Queue the product first, then its stock records: the server applies
      // master data before dependents anyway, but keeping the order honest
      // costs nothing.
      await _enqueueProduct(txn, resolved.id);
      for (final storeStock in storeStocks) {
        await _enqueueInventory(txn, 'si_${storeStock.storeId}_${resolved.id}');
      }
    });
  }

  @override
  Future<InventoryItem> setOnHandThroughLedger({
    required String productId,
    required String storeId,
    required int deltaMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (deltaMilliunits != 0) {
      await SqfliteStockOperationsRepository(_db).postAdjustment(
        storeId: storeId,
        productId: productId,
        deltaMilliunits: deltaMilliunits,
        reason: reason,
        userId: userId,
      );
    }
    return _readInventoryItem(productId, storeId);
  }

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async {
    if (newOnHandMilliunits < 0) {
      throw Exception('On-hand quantity cannot be negative.');
    }
    await SqfliteStockOperationsRepository(_db).setOnHandTo(
      storeId: storeId,
      productId: productId,
      newOnHandMilliunits: newOnHandMilliunits,
      reason: reason,
      userId: userId,
    );
    return _readInventoryItem(productId, storeId);
  }

  static List<int> _decodeHexCursor(String value) {
    if (value.isEmpty ||
        value.length > 2048 ||
        value.length.isOdd ||
        !RegExp(r'^[0-9a-f]+$', caseSensitive: false).hasMatch(value)) {
      throw const FormatException('Invalid cursor.');
    }
    return [
      for (var i = 0; i < value.length; i += 2)
        int.parse(value.substring(i, i + 2), radix: 16),
    ];
  }

  static String _encodeHexCursor(String value) => utf8
      .encode(value)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  Future<InventoryItem> _readInventoryItem(
    String productId,
    String storeId,
  ) async {
    // INV-03: products have no deleted_at column (deactivation is
    // is_active), so filtering on it made this read-back throw after the
    // adjustment had already committed.
    final products = await _db.query(
      'products',
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    if (products.isEmpty) throw Exception('Product not found.');
    final stocks = await _db.query(
      'store_inventory',
      where: 'product_id = ? AND store_id = ? AND deleted_at IS NULL',
      whereArgs: [productId, storeId],
      limit: 1,
    );
    if (stocks.isEmpty) throw Exception('Store inventory row not found.');
    final stores = await _db.query(
      'stores',
      columns: ['name'],
      where: 'id = ? AND deleted_at IS NULL',
      whereArgs: [storeId],
      limit: 1,
    );
    return InventoryItem(
      product: Product.fromMap(products.first),
      stocks: [
        StoreStock(
          storeId: storeId,
          storeName: stores.isEmpty ? '' : stores.first['name'] as String,
          onHandMilliunits: (stocks.first['on_hand_milliunits'] as num).toInt(),
          reorderMilliunits: (stocks.first['reorder_milliunits'] as num)
              .toInt(),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------
  // Outbox
  // ------------------------------------------------------------------

  static Future<void> _enqueueStore(
    DatabaseExecutor txn,
    String storeId,
  ) async {
    final rows = await txn.query(
      'stores',
      where: 'id = ?',
      whereArgs: [storeId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final row = Map<String, Object?>.from(rows.first);
    // SQLite stores booleans as 0/1; cloud JSON uses booleans.
    row['pos_direct_deduction'] = row['pos_direct_deduction'] == 1;
    if (row.containsKey('auto_picklist')) {
      row['auto_picklist'] = row['auto_picklist'] == 1;
    }
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.store,
      entityId: storeId,
      row: row,
    );
  }

  /// Seeds `avg_cost_mm` on a freshly created product from its bought
  /// price, converted to a per-smallest-unit cost through the unit chain. A
  /// bought price of 0 means unknown, so the column stays NULL.
  static Future<void> _seedProductAverageCost(
    DatabaseExecutor txn,
    Product product,
  ) async {
    final bought = product.boughtPriceMinorUnits;
    if (bought <= 0) return;
    final biggestFactor = Product.unitFactorMilliunitsForChain(
      0,
      product.packUnits,
    );
    if (biggestFactor <= 0) return;
    await txn.update(
      'products',
      {'avg_cost_mm': CostMath.costMmFromBilled(bought, biggestFactor)},
      where: 'id = ?',
      whereArgs: [product.id],
    );
  }

  static Future<void> _enqueueProduct(
    DatabaseExecutor txn,
    String productId,
  ) async {
    final rows = await txn.query(
      'products',
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.product,
      entityId: productId,
      row: rows.first,
    );
  }

  static Future<void> _enqueueInventory(
    DatabaseExecutor txn,
    String inventoryId,
  ) async {
    final rows = await txn.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: [inventoryId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final row = Map<String, Object?>.from(rows.first)
      ..remove('cloud_on_hand_milliunits');
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.storeInventory,
      entityId: inventoryId,
      row: row,
    );
  }
}

/// POS-facing compatibility name for the finalized SQLite implementation.
///
/// The cashier UI was published against this constructor name while the
/// backend repository was still being integrated. This subclass keeps that
/// wiring on the same tested lookup and stock implementation instead of a
/// temporary empty repository stub.
class SqflitePosInventoryRepository extends SqfliteInventoryRepository {
  SqflitePosInventoryRepository(Database db) : super(db);
}
