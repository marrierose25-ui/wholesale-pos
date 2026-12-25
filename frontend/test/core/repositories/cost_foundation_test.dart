import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart'
    show sqfliteFfiInit;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

import '../../helpers/sale_fixtures.dart';

/// DataExporter writes through path_provider; point it at a temp dir.
class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

/// Task 1.2 cost foundation: weighted-average cost maintenance across
/// every stock posting path, the sale cost snapshot, unit-chain rescale,
/// the v44→v45 seed, backup round-trip and server-wins pull.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late DirectPurchaseRepository purchases;
  late SupplierRepository suppliers;
  late PurchaseOrderRepository orders;
  late PurchaseReceiptRepository receipts;
  late StockOperationsRepository ops;
  late SaleRepository sales;
  late ProductRepository products;
  late SqfliteInventoryRepository inventory;

  const ownerId = 'u-owner';
  const cashierId = 'user-1';

  Future<void> seedGraph() async {
    final now = DateTime.now().toIso8601String();
    for (final u in [ownerId, cashierId]) {
      await db.insert('users', {
        'id': u,
        'username': u,
        'password_hash': 'x',
        'salt': 'y',
        'role': 'OWNER',
        'is_active': 1,
        'created_at': now,
      });
    }
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': cashierId,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    for (final s in [('store-a', 'Main'), ('store-b', 'Branch')]) {
      await db.insert('stores', {
        'id': s.$1,
        'name': s.$2,
        'pos_direct_deduction': 1,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
      });
    }
  }

  /// Inserts a product plus its `store_inventory` rows. [avgCostMm] presets
  /// the derived average directly — purchase paths are what maintain it in
  /// production, tests that are not about purchases start from a known
  /// value.
  Future<void> seedProduct({
    required String id,
    String name = 'Product',
    String unit = 'Pc',
    int boughtPrice = 0,
    List<ProductPackUnit> packUnits = const [],
    Map<String, int> stock = const {'store-a': 0},
    int? avgCostMm,
  }) async {
    final now = DateTime.now().toIso8601String();
    await db.insert('products', {
      'id': id,
      'name': name,
      'code': id.toUpperCase(),
      'unit': unit,
      'pack_units_json': packUnits.isEmpty
          ? null
          : jsonEncode([for (final u in packUnits) u.toMap()]),
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': boughtPrice,
      'avg_cost_mm': avgCostMm,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    for (final entry in stock.entries) {
      await db.insert('store_inventory', {
        'id': 'si-$id-${entry.key}',
        'store_id': entry.key,
        'product_id': id,
        'on_hand_milliunits': entry.value,
        'cloud_on_hand_milliunits': entry.value,
        'reorder_milliunits': 0,
        'movement_sync_seq': 0,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
      });
    }
  }

  Future<int?> avgCost(String productId) async {
    final rows = await db.query(
      'products',
      columns: ['avg_cost_mm'],
      where: 'id = ?',
      whereArgs: [productId],
      limit: 1,
    );
    return (rows.single['avg_cost_mm'] as num?)?.toInt();
  }

  Future<int> onHand(String storeId, String productId) async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [storeId, productId],
    );
    if (rows.isEmpty) return -1;
    return rows.fold<int>(
      0,
      (sum, r) => sum + (r['on_hand_milliunits'] as num).toInt(),
    );
  }

  Future<List<Map<String, Object?>>> movementsFor(String productId) async {
    final rows = await db.query(
      'stock_movements',
      where: 'product_id = ?',
      whereArgs: [productId],
      orderBy: 'rowid ASC',
    );
    return rows;
  }

  Sale buildSale({
    required String id,
    required List<SaleItem> items,
    int totalMinorUnits = 10000,
  }) {
    return Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: cashierId,
      deviceId: 'device-1',
      shiftId: 'shift-1',
      subtotalMinorUnits: totalMinorUnits,
      discountMinorUnits: 0,
      totalMinorUnits: totalMinorUnits,
      amountPaidMinorUnits: totalMinorUnits,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: items,
    );
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await seedGraph();
    purchases = SqfliteDirectPurchaseRepository(db);
    suppliers = SqfliteSupplierRepository(db);
    orders = SqflitePurchaseOrderRepository(db);
    receipts = SqflitePurchaseReceiptRepository(db);
    ops = SqfliteStockOperationsRepository(db);
    sales = SqfliteSaleRepository(db);
    products = SqfliteProductRepository(db);
    inventory = SqfliteInventoryRepository(db);
  });

  tearDown(() async => db.close());

  group('purchase posting maintains the average', () {
    test('direct purchases blend the average and stamp movements', () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 0});

      // 10 Pc @ 5.00 → cost_mm 500,000; empty stock takes the line cost.
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'cash',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 10000,
            unitCostMinorUnits: 500,
          ),
        ],
        userId: ownerId,
      );
      expect(await avgCost('prod-1'), 500000);

      // +10 Pc @ 7.00 → (10*500000 + 10*700000) / 20 = 600,000.
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'cash',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 10000,
            unitCostMinorUnits: 700,
          ),
        ],
        userId: ownerId,
      );
      expect(await avgCost('prod-1'), 600000);
      expect(await onHand('store-a', 'prod-1'), 20000);

      final movements = await movementsFor('prod-1');
      expect(movements, hasLength(2));
      expect(movements[0]['kind'], 'PURCHASE_RECEIPT');
      expect(movements[0]['unit_cost_mm'], 500000);
      expect(movements[1]['unit_cost_mm'], 700000);
    });

    test('a posted receipt blends at the order line cost', () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 20000}, avgCostMm: 600000);

      final supplierId = (await suppliers.createSupplier(
        name: 'Acme',
        userId: ownerId,
      ))
          .id;
      final order = await orders.createOrder(
        supplierId: supplierId,
        storeId: 'store-a',
        lines: const [
          PurchaseOrderLineInput(
            productId: 'prod-1',
            orderedMilliunits: 5000,
            unitCostMinorUnits: 900,
          ),
        ],
        userId: ownerId,
      );
      await orders.submitOrder(id: order.id, userId: ownerId);
      final lineId = (await orders.getOrder(order.id)).lines.single.id;
      await receipts.postReceipt(
        orderId: order.id,
        storeId: 'store-a',
        lines: [ReceiptLineInput(orderLineId: lineId, quantityMilliunits: 5000)],
        userId: ownerId,
      );

      // (20000*600000 + 5000*900000) / 25000 = 660,000.
      expect(await avgCost('prod-1'), 660000);
      expect(await onHand('store-a', 'prod-1'), 25000);
      final movements = await movementsFor('prod-1');
      expect(movements.single['kind'], 'PURCHASE_RECEIPT');
      expect(movements.single['unit_cost_mm'], 900000);
    });
  });

  group('sale snapshot and void restoration', () {
    test('saveSale freezes avg_cost_mm on the line and the deduction',
        () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 100000}, avgCostMm: 660000);

      await sales.saveSale(
        buildSale(
          id: 'sale-1',
          items: [
            sellableSaleItem(
              id: 'item-1',
              saleId: 'sale-1',
              productId: 'prod-1',
              stockStoreId: 'store-a',
              billingQuantityMilliunits: 1000,
              unitPriceMinorUnits: 10000,
              lineTotalMinorUnits: 10000,
            ),
          ],
        ),
      );

      final item = (await db.query('sale_items')).single;
      expect(item['unit_cost_mm'], 660000);
      final deduction = (await movementsFor('prod-1')).single;
      expect(deduction['kind'], 'SALE_DEDUCTION');
      expect(deduction['unit_cost_mm'], 660000);
      expect(await onHand('store-a', 'prod-1'), 99000);
      expect(await avgCost('prod-1'), 660000);
    });

    test('void restocks at the snapshot cost and re-blends the average',
        () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 100000}, avgCostMm: 660000);

      await sales.saveSale(
        buildSale(
          id: 'sale-1',
          items: [
            sellableSaleItem(
              id: 'item-1',
              saleId: 'sale-1',
              productId: 'prod-1',
              stockStoreId: 'store-a',
              billingQuantityMilliunits: 1000,
              unitPriceMinorUnits: 10000,
              lineTotalMinorUnits: 10000,
            ),
          ],
        ),
      );
      // The average moves after the sale: +10 Pc @ 8.00.
      await purchases.createPurchase(
        storeId: 'store-a',
        paymentMethod: 'cash',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-1',
            quantityMilliunits: 10000,
            unitCostMinorUnits: 800,
          ),
        ],
        userId: ownerId,
      );
      final avgAfterPurchase = await avgCost('prod-1');
      expect(await onHand('store-a', 'prod-1'), 109000);

      await sales.voidSale('sale-1', cashierId, 'wrong item');

      // The returned unit comes back at the 660,000 snapshot, not the
      // current 672,844-ish average the purchase produced.
      final expected = CostMath.newAverage(
        109000,
        avgAfterPurchase!,
        1000,
        660000,
      );
      expect(await avgCost('prod-1'), expected);
      expect(await onHand('store-a', 'prod-1'), 110000);
      final restore = (await movementsFor('prod-1')).last;
      expect(restore['kind'], 'VOID_RESTORATION');
      expect(restore['unit_cost_mm'], 660000);
    });
  });

  group('non-purchase movements stamp but never change the average', () {
    test('adjustment out stamps the current average', () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 10000}, avgCostMm: 660000);

      await ops.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: -4000,
        reason: 'damaged',
        userId: ownerId,
      );

      final movement = (await movementsFor('prod-1')).single;
      expect(movement['kind'], 'ADJUSTMENT_OUT');
      expect(movement['unit_cost_mm'], 660000);
      expect(await avgCost('prod-1'), 660000);
      expect(await onHand('store-a', 'prod-1'), 6000);
    });

    test('adjustment in and stocktake in stamp the average', () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 10000}, avgCostMm: 660000);

      await ops.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: 5000,
        reason: 'found stock',
        userId: ownerId,
      );
      var movement = (await movementsFor('prod-1')).single;
      expect(movement['kind'], 'ADJUSTMENT_IN');
      expect(movement['unit_cost_mm'], 660000);
      expect(await avgCost('prod-1'), 660000);

      final draft = await ops.startStocktake(
        storeId: 'store-a',
        countedMilliunits: {'prod-1': 16000},
        userId: ownerId,
      );
      await ops.confirmStocktake(operationId: draft.id, userId: ownerId);

      final movements = await movementsFor('prod-1');
      expect(movements.last['kind'], 'STOCKTAKE_IN');
      expect(movements.last['unit_cost_mm'], 660000);
      expect(await avgCost('prod-1'), 660000);
      expect(await onHand('store-a', 'prod-1'), 16000);
    });

    test('a transfer stamps both legs and leaves the average untouched',
        () async {
      await seedProduct(id: 'prod-1', stock: {'store-a': 10000}, avgCostMm: 660000);

      await ops.transfer(
        fromStoreId: 'store-a',
        toStoreId: 'store-b',
        productId: 'prod-1',
        quantityMilliunits: 3000,
        reason: 'rebalancing',
        userId: ownerId,
      );

      final movements = await movementsFor('prod-1');
      expect(movements, hasLength(2));
      expect(movements[0]['kind'], 'TRANSFER_OUT');
      expect(movements[1]['kind'], 'TRANSFER_IN');
      expect(movements[0]['unit_cost_mm'], 660000);
      expect(movements[1]['unit_cost_mm'], 660000);
      expect(await avgCost('prod-1'), 660000);
      expect(await onHand('store-a', 'prod-1'), 7000);
      expect(await onHand('store-b', 'prod-1'), 3000);
    });
  });

  group('product creation and unit-chain rescale', () {
    test('createProductWithStock seeds the average from the bought price',
        () async {
      final now = DateTime.now();
      await inventory.createProductWithStock(
        product: Product(
          id: 'prod-new',
          name: 'New Product',
          code: 'NEW-1',
          unit: 'Pc',
          sellingPriceMinorUnits: 10000,
          boughtPriceMinorUnits: 6000,
          createdAt: now,
          updatedAt: now,
        ),
        storeId: 'store-a',
        onHandMilliunits: 5000,
        reorderMilliunits: 0,
      );
      // 60.00 per Pc → cost_mm = 6000 * 1e6 / 1000 = 6,000,000.
      expect(await avgCost('prod-new'), 6000000);

      await inventory.createProductWithStock(
        product: Product(
          id: 'prod-free',
          name: 'Free Product',
          code: 'FREE-1',
          unit: 'Pc',
          sellingPriceMinorUnits: 10000,
          boughtPriceMinorUnits: 0,
          createdAt: now,
          updatedAt: now,
        ),
        storeId: 'store-a',
        onHandMilliunits: 5000,
        reorderMilliunits: 0,
      );
      // A bought price of 0 means unknown, not free.
      expect(await avgCost('prod-free'), isNull);
    });

    test('rescaling the unit chain rescales the average inversely', () async {
      // 10 Cartons of 24 Pc = 240 Pc at 100.00/Pc → avg_cost_mm 10,000,000.
      await seedProduct(
        id: 'prod-carton',
        name: 'Cartoned',
        unit: 'Carton',
        packUnits: const [ProductPackUnit(unit: 'Piece', factorMilliunits: 24000)],
        stock: {'store-a': 240000},
        avgCostMm: 10000000,
      );

      final now = DateTime.now();
      await products.update(
        Product(
          id: 'prod-carton',
          name: 'Cartoned',
          code: 'PROD-CARTON',
          unit: 'Carton',
          packUnits: const [ProductPackUnit(unit: 'Piece', factorMilliunits: 12000)],
          sellingPriceMinorUnits: 10000,
          boughtPriceMinorUnits: 0,
          createdAt: now,
          updatedAt: now,
        ),
        actorUserId: ownerId,
      );

      // Still 10 Cartons, now of 12 Pc = 120 Pc; cost per Pc doubles to
      // 200.00 → avg_cost_mm 20,000,000. Stock value is identical.
      expect(await onHand('store-a', 'prod-carton'), 120000);
      expect(await avgCost('prod-carton'), 20000000);
      expect(240000 * 10000000, 120000 * 20000000);
    });
  });

  group('v44 → v45 upgrade seed', () {
    late Directory tempDir;
    late String dbPath;

    setUp(() async {
      sqfliteFfiInit();
      tempDir = await Directory.systemTemp.createTemp('pos_v44_test');
      dbPath = p.join(tempDir.path, LocalDatabase.databaseName);
    });

    tearDown(() async {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {
        // Windows can hold the SQLite handle for a moment.
      }
    });

    test('seeds avg_cost_mm from purchases, then bought price, then NULL',
        () async {
      final v45 = await LocalDatabase.openAt(dbPath);
      final now = DateTime.now().toIso8601String();
      await v45.insert('users', {
        'id': ownerId,
        'username': 'o',
        'password_hash': 'x',
        'salt': 'y',
        'role': 'OWNER',
        'is_active': 1,
        'created_at': now,
      });
      await v45.insert('stores', {
        'id': 'store-a',
        'name': 'Main',
        'pos_direct_deduction': 1,
        'created_at': now,
        'updated_at': now,
        'deleted_at': null,
      });
      Future<void> insertProduct(Map<String, Object?> row) =>
          v45.insert('products', row);
      Future<void> baseProduct(String id, Map<String, Object?> extra) =>
          insertProduct({
            'id': id,
            'name': id,
            'code': id.toUpperCase(),
            'unit': 'Pc',
            'selling_price_minor_units': 10000,
            'bought_price_minor_units': 0,
            'is_active': 1,
            'created_at': now,
            'updated_at': now,
            ...extra,
          });

      // Bought-price fallback: 60.00/Pc → 6,000,000.
      await baseProduct('prod-buy', {'bought_price_minor_units': 6000});
      // Pack chain: 2400.00/Carton of 24 → 10,000,000 per Pc.
      await baseProduct('prod-pack', {
        'unit': 'Carton',
        'pack_units_json': jsonEncode([
          {'unit': 'Piece', 'factor_milliunits': 24000},
        ]),
        'bought_price_minor_units': 240000,
      });
      // Purchase history wins over a token bought price of 1.
      await baseProduct('prod-cp', {
        'unit': 'Carton',
        'pack_units_json': jsonEncode([
          {'unit': 'Piece', 'factor_milliunits': 24000},
        ]),
        'bought_price_minor_units': 1,
      });
      // Nothing known → NULL.
      await baseProduct('prod-none', {});

      await SqfliteDirectPurchaseRepository(v45).createPurchase(
        storeId: 'store-a',
        paymentMethod: 'cash',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'prod-cp',
            quantityMilliunits: 24000,
            unitCostMinorUnits: 240000,
          ),
        ],
        userId: ownerId,
      );

      // Simulate a v44 database: drop every v45 column and marker.
      await v45.execute('ALTER TABLE products DROP COLUMN avg_cost_mm');
      await v45.execute('ALTER TABLE sale_items DROP COLUMN unit_cost_mm');
      await v45.execute('ALTER TABLE stock_movements DROP COLUMN unit_cost_mm');
      await v45.execute('ALTER TABLE stock_operations DROP COLUMN source_kind');
      await v45.execute('ALTER TABLE stock_operations DROP COLUMN source_id');
      await v45.delete(
        'settings',
        where: 'key = ?',
        whereArgs: ['profit_tracking_started_at'],
      );
      await v45.execute('PRAGMA user_version = 44');
      await v45.close();

      final upgraded = await LocalDatabase.openAt(dbPath);
      try {
        expect(await upgraded.getVersion(), LocalDatabase.schemaVersion);
        for (final check in [
          ('products', 'avg_cost_mm'),
          ('sale_items', 'unit_cost_mm'),
          ('stock_movements', 'unit_cost_mm'),
          ('stock_operations', 'source_kind'),
          ('stock_operations', 'source_id'),
        ]) {
          final cols = await upgraded.rawQuery(
            'PRAGMA table_info(${check.$1})',
          );
          expect(
            cols.map((c) => c['name']),
            contains(check.$2),
            reason: '${check.$1}.${check.$2} must be re-added',
          );
        }
        expect(
          await upgraded.query(
            'settings',
            where: 'key = ?',
            whereArgs: ['profit_tracking_started_at'],
          ),
          hasLength(1),
        );

        Future<int?> avg(String id) async {
          final rows = await upgraded.query(
            'products',
            columns: ['avg_cost_mm'],
            where: 'id = ?',
            whereArgs: [id],
          );
          return (rows.single['avg_cost_mm'] as num?)?.toInt();
        }

        expect(await avg('prod-buy'), 6000000);
        expect(await avg('prod-pack'), 10000000);
        // The purchase line (2400.00/Carton → 10,000,000/Pc) beats the
        // bought price of 1 minor unit.
        expect(await avg('prod-cp'), 10000000);
        expect(await avg('prod-none'), isNull);
      } finally {
        await upgraded.close();
      }
    });
  });

  group('backup round-trip', () {
    test('export → import preserves avg_cost_mm and movement costs',
        () async {
      await seedProduct(
        id: 'prod-1',
        stock: {'store-a': 10000},
        avgCostMm: 660000,
      );
      await ops.postAdjustment(
        storeId: 'store-a',
        productId: 'prod-1',
        deltaMilliunits: 1000,
        reason: 'count correction',
        userId: ownerId,
      );

      final exportDir = await Directory.systemTemp.createTemp(
        'pos_cost_backup_',
      );
      addTearDown(() async {
        try {
          await exportDir.delete(recursive: true);
        } catch (_) {}
      });
      PathProviderPlatform.instance = _FakePathProvider(exportDir.path);
      final exportPath = await DataExporter.exportToJson(
        db,
        requestingUserId: ownerId,
      );

      // Corrupt the live copy; the restore must bring the backup's values
      // back, proving both the export and the import carry the columns.
      await db.update(
        'products',
        {'avg_cost_mm': 1},
        where: 'id = ?',
        whereArgs: ['prod-1'],
      );
      await DataImporter.importFromJson(
        db,
        exportPath,
        requestingUserId: ownerId,
      );

      final product = (await db.query(
        'products',
        where: 'id = ?',
        whereArgs: ['prod-1'],
      ))
          .single;
      expect(product['avg_cost_mm'], 660000);
      final movement = (await db.query(
        'stock_movements',
        where: 'product_id = ?',
        whereArgs: ['prod-1'],
      ))
          .single;
      expect(movement['unit_cost_mm'], 660000);
    });
  });

  group('sync pull', () {
    SyncPullResult pageOf(String table, List<Map<String, dynamic>> rows) =>
        SyncPullResult(changes: {table: rows});

    Map<String, dynamic> cloudProduct({
      required String id,
      int? avgCostMm,
      String name = 'Cloud Product',
      String updatedAt = '2026-10-28T10:00:00+00:00',
    }) => {
      'id': id,
      'name': name,
      'code': id.toUpperCase(),
      'category': null,
      'unit': 'Pc',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 0,
      'avg_cost_mm': avgCostMm,
      'is_active': 1,
      'created_at': '2026-10-01T08:00:00+00:00',
      'updated_at': updatedAt,
    };

    test('a pulled product carries the server average', () async {
      final applier = SyncPullApplier(db);
      await applier.apply(
        pageOf('products', [cloudProduct(id: 'prod-cloud', avgCostMm: 123456)]),
      );
      expect(await avgCost('prod-cloud'), 123456);
    });

    test('the server average wins, and so does its row with nothing waiting here',
        () async {
      // A newer clock here does not matter: nothing of this product waits to
      // be sent, so the cloud's row is the truth (docs/CLOUD_SYNC.md).
      await seedProduct(
        id: 'prod-1',
        name: 'Local name',
        stock: const {},
        avgCostMm: 111,
      );
      await db.update(
        'products',
        {'updated_at': '2099-01-01T00:00:00.000'},
        where: 'id = ?',
        whereArgs: ['prod-1'],
      );

      final applier = SyncPullApplier(db);
      await applier.apply(
        pageOf('products', [
          cloudProduct(
            id: 'prod-1',
            name: 'Cloud name',
            avgCostMm: 222,
            updatedAt: '2020-01-01T00:00:00+00:00',
          ),
        ]),
      );

      final row = (await db.query(
        'products',
        where: 'id = ?',
        whereArgs: ['prod-1'],
      ))
          .single;
      expect(row['name'], 'Cloud name');
      expect(row['avg_cost_mm'], 222);
    });
  });
}
