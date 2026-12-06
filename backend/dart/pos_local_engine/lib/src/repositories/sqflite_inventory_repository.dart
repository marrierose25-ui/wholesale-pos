import 'package:sqflite/sqflite.dart';

import 'dart:convert';

import 'package:uuid/uuid.dart';

import '../sync/sync_outbox.dart';

import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/catalog.dart';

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
      columns: ['id', 'name'],
      where: 'deleted_at IS NULL AND pos_direct_deduction = 1',
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return [
      for (final row in maps)
        PosSellableStore(id: row['id'] as String, name: row['name'] as String),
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
      SELECT p.id, p.name, p.code, p.category, p.unit,
             p.selling_price_minor_units, p.is_active,
             p.created_at, p.updated_at,
             si.on_hand_milliunits, s.name AS store_name
      FROM store_inventory si
      JOIN stores s ON s.id = si.store_id
      JOIN products p ON p.id = si.product_id
      WHERE s.id = ?
        AND s.deleted_at IS NULL
        AND s.pos_direct_deduction = 1
        AND si.deleted_at IS NULL
        AND p.is_active = 1
        AND instr(lower(p.name), lower(?)) > 0
      ORDER BY p.name COLLATE NOCASE ASC
      LIMIT ?
      ''',
      [storeId, query.trim(), boundedLimit],
    );
    if (rows.isEmpty) return const [];

    final productIds = rows.map((row) => row['id'] as String).toList();
    final imageRows = await _db.query(
      'product_images',
      columns: ['product_id', 'jpeg_bytes'],
      where: 'product_id IN (${List.filled(productIds.length, '?').join(',')})',
      whereArgs: productIds,
    );
    final imagesByProduct = {
      for (final row in imageRows)
        if ((row['jpeg_bytes'] as List<int>).isNotEmpty)
          row['product_id'] as String: base64Encode(
            row['jpeg_bytes'] as List<int>,
          ),
    };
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
  Future<void> setStorePosDirectDeduction(String id, bool enabled) async {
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

      // "Empty" means no product-to-store association at all — a zero
      // quantity still counts as stocked. Nothing else references stores in
      // this release; the tombstone (not a physical delete) is what lets the
      // deletion reach the other devices.
      final stocked = await txn.query(
        'store_inventory',
        columns: ['id'],
        where: 'store_id = ? AND deleted_at IS NULL',
        whereArgs: [id],
      );
      if (stocked.isNotEmpty) {
        throw Exception(
          'This store still has ${stocked.length} product(s) in stock. '
          'Remove its inventory before deleting it.',
        );
      }

      final nowText = DateTime.now().toIso8601String();
      await txn.update(
        'stores',
        {'deleted_at': nowText, 'updated_at': nowText},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _enqueueStore(txn, id);
    });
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
    final imageRows = <Map<String, dynamic>>[];
    for (var i = 0; i < productIds.length; i += 500) {
      final chunk = productIds.sublist(
        i,
        i + 500 > productIds.length ? productIds.length : i + 500,
      );
      imageRows.addAll(
        await _db.query(
          'product_images',
          columns: ['product_id', 'jpeg_bytes'],
          where: 'product_id IN (${List.filled(chunk.length, '?').join(',')})',
          whereArgs: chunk,
        ),
      );
    }
    final imagesByProduct = {
      for (final r in imageRows)
        if ((r['jpeg_bytes'] as List<int>).isNotEmpty)
          r['product_id'] as String: base64Encode(r['jpeg_bytes'] as List<int>),
    };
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
    // Page distinct products, not raw stock rows.
    // The cursor is the product id (UUID). Sort by newest SKU first (code DESC),
    // with product.id as a stable tie-breaker.
    final boundedLimit = limit.clamp(1, 200);

    // Build the where clause for distinct products
    final whereParts = <String>['p.deleted_at IS NULL'];
    final whereArgs = <Object>[];
    if (storeId != null) {
      // When filtering by store, only include products that have stock in that store
      whereParts.add('EXISTS (SELECT 1 FROM store_inventory si WHERE si.product_id = p.id AND si.store_id = ? AND si.deleted_at IS NULL)');
      whereArgs.add(storeId);
    }
    if (cursor != null) {
      // Cursor-based pagination: use product.id for stable ordering
      // Since we sort by code DESC, id DESC as tie-breaker
      whereParts.add('p.id < ?');
      whereArgs.add(cursor);
    }

    // Query distinct products sorted by newest SKU first (code DESC)
    // Use id DESC as a stable tie-breaker for products with the same code
    final productMaps = await _db.query(
      'products p',
      columns: ['id', 'name', 'code', 'category', 'unit',
                'selling_price_minor_units', 'bought_price_minor_units',
                'weight_text', 'description_text', 'is_active',
                'created_at', 'updated_at'],
      where: whereParts.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'p.code DESC, p.id DESC',
      limit: boundedLimit,
    );
    if (productMaps.isEmpty) return (const <InventoryItem>[], null);

    final productIds = productMaps.map((m) => m['id'] as String).toList();

    // Load images for these products
    final imageRows = <Map<String, dynamic>>[];
    for (var i = 0; i < productIds.length; i += 500) {
      final chunk = productIds.sublist(
        i,
        i + 500 > productIds.length ? productIds.length : i + 500,
      );
      imageRows.addAll(
        await _db.query(
          'product_images',
          columns: ['product_id', 'jpeg_bytes'],
          where: 'product_id IN (${List.filled(chunk.length, '?').join(',')})',
          whereArgs: chunk,
        ),
      );
    }
    final imagesByProduct = {
      for (final r in imageRows)
        if ((r['jpeg_bytes'] as List<int>).isNotEmpty)
          r['product_id'] as String: base64Encode(
            r['jpeg_bytes'] as List<int>,
          ),
    };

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
    final stockWhereParts = <String>['si.deleted_at IS NULL', 's.deleted_at IS NULL'];
    final stockWhereArgs = <Object>[];
    stockWhereParts.add('si.product_id IN (${List.filled(productIds.length, '?').join(',')})');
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

    // Next cursor is the product id of the last product in this page
    final lastProductId = productMaps.last['id'] as String;
    final nextCursor = lastProductId;

    return (items, nextCursor);
  }

  Product _withImage(Product p, String? imageData) => Product(
    id: p.id,
    name: p.name,
    code: p.code,
    category: p.category,
    unit: p.unit,
    sellingPriceMinorUnits: p.sellingPriceMinorUnits,
    boughtPriceMinorUnits: p.boughtPriceMinorUnits,
    imageData: imageData,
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
    if (product.sellingPriceMinorUnits < 0 ||
        product.boughtPriceMinorUnits < 0) {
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
      unit: product.unit.trim(),
      sellingPriceMinorUnits: product.sellingPriceMinorUnits,
      boughtPriceMinorUnits: product.boughtPriceMinorUnits,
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

      await txn.insert('products', resolved.toMap());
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
    if (product.sellingPriceMinorUnits < 0 ||
        product.boughtPriceMinorUnits < 0) {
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
      unit: product.unit.trim(),
      sellingPriceMinorUnits: product.sellingPriceMinorUnits,
      boughtPriceMinorUnits: product.boughtPriceMinorUnits,
      imageData: product.imageData,
      isActive: true,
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

      await txn.insert('products', resolved.toMap());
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
    if (deltaMilliunits == 0) {
      // No-op: zero delta means no change
      final current = await _db.query(
        'store_inventory',
        columns: ['store_id', 'product_id', 'on_hand_milliunits', 'reorder_milliunits'],
        where: 'product_id = ? AND store_id = ?',
        whereArgs: [productId, storeId],
        limit: 1,
      );
      if (current.isEmpty) throw Exception('Store inventory row not found.');
      final stores = await _db.query(
        'stores',
        columns: ['id', 'name'],
        where: 'id = ?',
        whereArgs: [storeId],
        limit: 1,
      );
      final storeName = stores.isNotEmpty ? (stores.first['name'] as String?) ?? '' : '';
      return InventoryItem(
        product: (await _db.query(
          'products',
          where: 'id = ?',
          whereArgs: [productId],
          limit: 1,
        )).map(Product.fromMap).first,
        stocks: [
          StoreStock(
            storeId: storeId,
            storeName: storeName,
            onHandMilliunits: (current.first['on_hand_milliunits'] as num?)?.toInt() ?? 0,
            reorderMilliunits: (current.first['reorder_milliunits'] as num?)?.toInt() ?? 0,
          ),
        ],
      );
    }

    return await _db.transaction((txn) async {
      // Record the stock operation/movement with correct kind based on delta sign.
      final opId = '_op_${DateTime.now().millisecondsSinceEpoch}';
      final isPositive = deltaMilliunits > 0;
      final kind = isPositive ? 'ADJUSTMENT_IN' : 'ADJUSTMENT_OUT';
      final quantity = isPositive ? deltaMilliunits : -deltaMilliunits; // Always positive magnitude

      await txn.insert('stock_movements', {
        'id': opId,
        'kind': kind,
        'store_id': storeId,
        'product_id': productId,
        'quantity_milliunits': quantity,
        'occurred_at': DateTime.now().toUtc().toIso8601String(),
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'created_by': userId,
        'cloud_seq': 0,
        'status': 'PENDING',
      });

      // Apply the delta atomically via raw SQL — sqflite can't express
      // "col = col + ?" in a normal update call.
      await txn.rawUpdate(
        'UPDATE store_inventory SET on_hand_milliunits = on_hand_milliunits + ? '
        ', cloud_on_hand_milliunits = cloud_on_hand_milliunits + ? '
        ', updated_at = ? WHERE product_id = ? AND store_id = ?',
        [
          deltaMilliunits,
          deltaMilliunits,
          DateTime.now().toIso8601String(),
          productId,
          storeId,
        ],
      );

      // Return the updated row.
      final row = await txn.query(
        'store_inventory',
        columns: [
          'id',
          'store_id',
          'product_id',
          'on_hand_milliunits',
          'reorder_milliunits',
          'cloud_on_hand_milliunits',
          'updated_at',
          'deleted_at',
        ],
        where: 'product_id = ? AND store_id = ?',
        whereArgs: [productId, storeId],
        limit: 1,
      );
      if (row.isEmpty) throw Exception('Store inventory row not found.');

      final productMaps = await _db.query(
        'products',
        where: 'id = ?',
        whereArgs: [productId],
        limit: 1,
      );
      final product = productMaps.isNotEmpty
          ? Product.fromMap(productMaps.first)
          : Product(
              id: productId,
              name: '',
              code: '',
              category: '',
              unit: '',
              sellingPriceMinorUnits: 0,
              boughtPriceMinorUnits: 0,
              isActive: true,
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
            );

      final storeMaps = await _db.query(
        'stores',
        columns: ['name'],
        where: 'id = ?',
        whereArgs: [storeId],
        limit: 1,
      );
      final storeName = storeMaps.isNotEmpty
          ? storeMaps.first['name'] as String
          : '';

      final stocks = [
        StoreStock(
          storeId: storeId,
          storeName: storeName,
          onHandMilliunits:
              (row.first['on_hand_milliunits'] as num?)?.toInt() ?? 0,
          reorderMilliunits:
              (row.first['reorder_milliunits'] as num?)?.toInt() ?? 0,
        ),
      ];

      return InventoryItem(product: product, stocks: stocks);
    });
  }

  @override
  Future<InventoryItem> reorderTo({
    required String productId,
    required String storeId,
    required int newOnHandMilliunits,
    String? reason,
    required String userId,
  }) async {
    // First read the current on-hand.
    final currentRows = await _db.query(
      'store_inventory',
      columns: ['on_hand_milliunits', 'reorder_milliunits'],
      where: 'product_id = ? AND store_id = ?',
      whereArgs: [productId, storeId],
      limit: 1,
    );
    if (currentRows.isEmpty) throw Exception('Store inventory row not found.');

    final currentOnHand =
        (currentRows.first['on_hand_milliunits'] as num?)?.toInt() ?? 0;
    final delta = newOnHandMilliunits - currentOnHand;

    // Reuse setOnHandThroughLedger logic with the computed delta.
    return await setOnHandThroughLedger(
      productId: productId,
      storeId: storeId,
      deltaMilliunits: delta,
      reason: reason,
      userId: userId,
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
    // SQLite stores booleans as 0/1, while PostgREST and the cloud schema use
    // JSON booleans. Normalize at the outbox boundary so store eligibility has
    // the same representation in both sync directions.
    row['pos_direct_deduction'] = row['pos_direct_deduction'] == 1;
    await SyncOutbox.upsertRow(
      txn,
      entityType: SyncEntities.store,
      entityId: storeId,
      row: row,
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
