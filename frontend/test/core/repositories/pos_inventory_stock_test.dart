import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' show MultiStoreStock;
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  late Directory tempDir;
  late Database db;
  late SqfliteSaleRepository repository;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pos_stock_test_');
    PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
    db = await LocalDatabase.openInMemory();
    // Round 5 B1: a new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
    repository = SqfliteSaleRepository(db);

    final now = DateTime.now().toIso8601String();
    for (final user in [
      {'id': 'owner-1', 'username': 'owner', 'role': 'OWNER'},
      {'id': 'cashier-1', 'username': 'cashier', 'role': 'CASHIER'},
    ]) {
      await db.insert('users', {
        ...user,
        'password_hash': 'x',
        'salt': 'x',
        'is_active': 1,
        'permissions': '["pos"]',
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
      'cashier_id': 'cashier-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    for (final store in [
      {'id': 'store-direct', 'name': 'Direct store', 'pos_direct_deduction': 1},
      {
        'id': 'store-other',
        'name': 'Other direct store',
        'pos_direct_deduction': 1,
      },
      {'id': 'store-warehouse', 'name': 'Warehouse', 'pos_direct_deduction': 0},
    ]) {
      await db.insert('stores', {
        ...store,
        'created_at': now,
        'updated_at': now,
      });
    }
    for (final product in [
      {
        'id': 'prod-1',
        'name': 'Sugar',
        'code': 'SUGAR',
        'selling_price_minor_units': 5000,
      },
      {
        'id': 'prod-2',
        'name': 'Flour',
        'code': 'FLOUR',
        'selling_price_minor_units': 3000,
      },
    ]) {
      await db.insert('products', {
        ...product,
        'unit': 'kg',
        'bought_price_minor_units': 2000,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
    }
    for (final stock in [
      {'id': 'stock-1', 'store_id': 'store-direct', 'product_id': 'prod-1'},
      {'id': 'stock-2', 'store_id': 'store-other', 'product_id': 'prod-1'},
      {
        'id': 'stock-warehouse',
        'store_id': 'store-warehouse',
        'product_id': 'prod-1',
      },
    ]) {
      await db.insert('store_inventory', {
        ...stock,
        'on_hand_milliunits': 5000,
        'reorder_milliunits': 1000,
        'created_at': now,
        'updated_at': now,
      });
    }
  });

  tearDown(() async {
    await db.close();
    try {
      await tempDir.delete(recursive: true);
    } catch (_) {
      // Windows can retain SQLite/path-provider handles briefly.
    }
  });

  test('Round 6: stock creation queues the Others category once', () async {
    final now = DateTime.now();
    final inventory = SqfliteInventoryRepository(db);
    for (final id in ['new-1', 'new-2']) {
      await inventory.createProductWithStockMulti(
        product: Product(id: id, name: id, code: id, category: 'Others',
          unit: 'piece', sellingPriceMinorUnits: 100, boughtPriceMinorUnits: 50,
          createdAt: now, updatedAt: now),
        storeStocks: const [MultiStoreStock(storeId: 'store-direct',
          onHandMilliunits: 1000, reorderMilliunits: 0)],
      );
    }
    expect(await db.query('product_categories', where: 'name = ?',
      whereArgs: ['Others']), hasLength(1));
    expect(await db.query('sync_outbox', where: 'entity_type = ?',
      whereArgs: ['product_category']), hasLength(1));
  });

  Sale buildSale({
    required String id,
    required String itemId,
    String productId = 'prod-1',
    String? storeId = 'store-direct',
    int? quantity = 1000,
    int unitPrice = 5000,
    int? lineTotal,
    String productName = 'Sugar',
    String quantityText = '1',
    int? unitFactor,
  }) {
    final total = lineTotal ?? ((unitPrice * (quantity ?? 1000)) ~/ 1000);
    return Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: 'cashier-1',
      deviceId: 'device-1',
      shiftId: 'shift-1',
      subtotalMinorUnits: total,
      discountMinorUnits: 0,
      totalMinorUnits: total,
      amountPaidMinorUnits: total,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: itemId,
          saleId: id,
          productId: productId,
          stockStoreId: storeId,
          productNameSnapshot: productName,
          unitPriceSnapshotMinorUnits: unitPrice,
          quantityText: quantityText,
          billingQuantityMilliunits: quantity,
          unitFactorMilliunits: unitFactor,
          lineTotalMinorUnits: total,
        ),
      ],
    );
  }

  Future<int> onHand(String stockId) async {
    final row = (await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'id = ?',
      whereArgs: [stockId],
    )).single;
    return row['on_hand_milliunits'] as int;
  }

  test(
    'inventory sale snapshots the line and deducts without repricing catalogue',
    () async {
      final sale = buildSale(
        id: 'sale-stock',
        itemId: 'item-stock',
        storeId: 'store-direct',
        quantity: 1000,
        unitPrice: 4000,
        productName: 'Negotiated sugar',
      );

      await repository.saveSale(sale);

      final item = (await db.query('sale_items')).single;
      expect(item['product_id'], 'prod-1');
      expect(item['stock_store_id'], 'store-direct');
      expect(item['product_name_snapshot'], 'Negotiated sugar');
      expect(item['unit_price_snapshot_minor_units'], 4000);
      expect(item['billing_quantity_milliunits'], 1000);
      expect(await onHand('stock-1'), 4000);

      final product = (await db.query(
        'products',
        where: 'id = ?',
        whereArgs: ['prod-1'],
      )).single;
      expect(product['selling_price_minor_units'], 5000);

      final movement = (await db.query('stock_movements')).single;
      expect(movement['id'], 'stock:item-stock:deduct');
      expect(movement['kind'], 'SALE_DEDUCTION');
      expect(movement['sale_id'], sale.id);
      expect(movement['sale_item_id'], sale.items.single.id);
      expect(movement['store_id'], 'store-direct');
      expect(movement['product_id'], 'prod-1');
      expect(movement['quantity_milliunits'], 1000);

      final outbox = (await db.query(
        'sync_outbox',
        where: "entity_type = 'sale'",
      )).single;
      final payload = jsonDecode(outbox['payload'] as String) as Map;
      expect(
        (payload['items'] as List).single['stock_store_id'],
        'store-direct',
      );
    },
  );

  test(
    'pack-unit sale deducts base units converted by the unit factor',
    () async {
      // Selling 1 pack (factor 4000 milliunits = 4 base units) of prod-1
      // must deduct 4000 base milliunits, not the billed 1000.
      final sale = buildSale(
        id: 'sale-pack',
        itemId: 'item-pack',
        quantity: 1000,
        unitPrice: 16000,
        unitFactor: 4000,
        quantityText: '1 Pack',
        productName: 'Sugar (Pack)',
      );

      await repository.saveSale(sale);

      final item = (await db.query('sale_items')).single;
      expect(item['unit_factor_milliunits'], 4000);
      expect(item['billing_quantity_milliunits'], 1000);
      expect(await onHand('stock-1'), 1000);

      final movement = (await db.query('stock_movements')).single;
      expect(movement['quantity_milliunits'], 4000);
    },
  );

  test(
    'insufficient stock rolls back sale, stock, audit, movement and outbox',
    () async {
      final sale = buildSale(
        id: 'sale-insufficient',
        itemId: 'item-insufficient',
        quantity: 6000,
        unitPrice: 1000,
      );

      await expectLater(
        repository.saveSale(sale),
        throwsA(predicate((e) => '$e'.contains('Insufficient stock'))),
      );

      expect(await db.query('sales'), isEmpty);
      expect(await db.query('sale_items'), isEmpty);
      expect(await db.query('stock_movements'), isEmpty);
      expect(await db.query('audit_logs'), isEmpty);
      expect(await db.query('sync_outbox'), isEmpty);
      expect(await onHand('stock-1'), 5000);
    },
  );

  test(
    'inventory-linked zero, negative and missing quantities are rejected',
    () async {
      for (final quantity in <int?>[0, -1000, null]) {
        final suffix = quantity == null ? 'missing' : '$quantity';
        await expectLater(
          repository.saveSale(
            buildSale(
              id: 'sale-invalid-$suffix',
              itemId: 'item-invalid-$suffix',
              quantity: quantity,
              lineTotal: 5000,
            ),
          ),
          throwsException,
        );
      }
      expect(await db.query('sales'), isEmpty);
      expect(await onHand('stock-1'), 5000);
    },
  );

  test('manual sale lines are rejected for new sales', () async {
    // A free-text line can never carry a stock deduction, so the repository
    // refuses to write it at all — inventory-only selling is mandatory.
    await expectLater(
      repository.saveSale(
        buildSale(
          id: 'sale-manual',
          itemId: 'item-manual',
          productId: 'MANUAL',
          storeId: null,
          quantity: null,
          quantityText: 'two bags',
          lineTotal: 5000,
        ),
      ),
      throwsException,
    );

    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_items'), isEmpty);
    expect(await db.query('stock_movements'), isEmpty);
    expect(await onHand('stock-1'), 5000);
  });

  test('new real-product sale lines require a selected store', () async {
    await expectLater(
      repository.saveSale(
        buildSale(
          id: 'sale-missing-store',
          itemId: 'item-missing-store',
          storeId: null,
        ),
      ),
      throwsA(
        predicate((error) => '$error'.contains('invalid line item')),
      ),
    );

    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_items'), isEmpty);
    expect(await db.query('stock_movements'), isEmpty);
    expect(await db.query('sync_outbox'), isEmpty);
    expect(await onHand('stock-1'), 5000);
  });

  test(
    'historical real-product rows without a store remain compatible',
    () async {
      final sale = buildSale(
        id: 'sale-historical',
        itemId: 'item-historical',
        storeId: null,
      );
      // Historical rows arrive through restore/pull, not the new-sale command.
      await db.insert('sales', sale.toMap());
      await db.insert('sale_items', sale.items.single.toMap());

      final historical = (await repository.getSales()).single;
      expect(historical.items.single.productId, 'prod-1');
      expect(historical.items.single.stockStoreId, isNull);

      await repository.voidSale(sale.id, 'owner-1', 'historical correction');

      expect((await db.query('sales')).single['status'], 'VOIDED');
      expect(await onHand('stock-1'), 5000);
      expect(await db.query('stock_movements'), isEmpty);
    },
  );

  test('repeating the same local sale does not deduct twice', () async {
    final sale = buildSale(id: 'sale-retry', itemId: 'item-retry');
    await repository.saveSale(sale);
    await repository.saveSale(sale);

    expect(await onHand('stock-1'), 4000);
    expect(await db.query('sales'), hasLength(1));
    expect(await db.query('stock_movements'), hasLength(1));
    expect(await db.query('sync_outbox'), hasLength(1));
  });

  test('concurrent local sales cannot oversell the final unit', () async {
    await db.update(
      'store_inventory',
      {'on_hand_milliunits': 1000},
      where: 'id = ?',
      whereArgs: ['stock-1'],
    );
    final outcomes = await Future.wait(
      [
        repository.saveSale(
          buildSale(id: 'sale-race-a', itemId: 'item-race-a'),
        ),
        repository.saveSale(
          buildSale(id: 'sale-race-b', itemId: 'item-race-b'),
        ),
      ].map((operation) async {
        try {
          await operation;
          return true;
        } catch (_) {
          return false;
        }
      }),
    );

    expect(outcomes.where((success) => success), hasLength(1));
    expect(outcomes.where((success) => !success), hasLength(1));
    expect(await onHand('stock-1'), 0);
    expect(await db.query('sales'), hasLength(1));
    expect(await db.query('stock_movements'), hasLength(1));
  });

  test(
    'warehouse-classified store is rejected by ordinary deduction',
    () async {
      await expectLater(
        repository.saveSale(
          buildSale(
            id: 'sale-warehouse',
            itemId: 'item-warehouse',
            storeId: 'store-warehouse',
          ),
        ),
        throwsException,
      );
      expect(await onHand('stock-warehouse'), 5000);
      expect(await db.query('stock_movements'), isEmpty);
    },
  );

  test(
    'a product without a live association in the selected store is rejected',
    () async {
      await expectLater(
        repository.saveSale(
          buildSale(
            id: 'sale-no-association',
            itemId: 'item-no-association',
            productId: 'prod-2',
            storeId: 'store-other',
          ),
        ),
        throwsException,
      );
      expect(await db.query('sales'), isEmpty);
    },
  );

  test('full void restores the original store exactly once', () async {
    await repository.saveSale(
      buildSale(
        id: 'sale-void-stock',
        itemId: 'item-void-stock',
        quantity: 2000,
      ),
    );
    expect(await onHand('stock-1'), 3000);

    // Simulate a later selection/edit. Reversal must still follow the movement's
    // original store rather than this mutable line value.
    await db.update(
      'sale_items',
      {'stock_store_id': 'store-other'},
      where: 'id = ?',
      whereArgs: ['item-void-stock'],
    );
    await repository.voidSale('sale-void-stock', 'owner-1', 'wrong item');

    expect(await onHand('stock-1'), 5000);
    expect(await onHand('stock-2'), 5000);
    final movements = await db.query('stock_movements', orderBy: 'kind');
    expect(movements, hasLength(2));
    final restoration = movements.singleWhere(
      (row) => row['kind'] == 'VOID_RESTORATION',
    );
    expect(restoration['id'], 'stock:item-void-stock:restore');
    expect(restoration['store_id'], 'store-direct');
    expect(restoration['quantity_milliunits'], 2000);

    await expectLater(
      repository.voidSale('sale-void-stock', 'owner-1', 'again'),
      throwsException,
    );
    expect(await onHand('stock-1'), 5000);
    expect(await db.query('stock_movements'), hasLength(2));
  });

  test('owner approval restores inventory exactly once', () async {
    await repository.saveSale(
      buildSale(id: 'sale-approve-stock', itemId: 'item-approve-stock'),
    );
    await repository.requestVoid('sale-approve-stock', 'cashier-1', 'oops');
    final request = (await repository.getPendingVoidRequests()).single;

    await repository.approveVoidRequest(request.id, 'owner-1');

    expect(await onHand('stock-1'), 5000);
    expect(await db.query('stock_movements'), hasLength(2));
    await expectLater(
      repository.approveVoidRequest(request.id, 'owner-1'),
      throwsException,
    );
    expect(await onHand('stock-1'), 5000);
  });

  test('historical manual sale void does not affect inventory', () async {
    // Manual lines predate the inventory-only rule: they exist in old books
    // but can no longer be written. Insert the historical pair directly,
    // then prove voiding it still touches no stock.
    final sale = buildSale(
      id: 'sale-manual-void',
      itemId: 'item-manual-void',
      productId: 'MANUAL',
      storeId: null,
    );
    await db.insert('sales', sale.toMap());
    await db.insert('sale_items', sale.items.single.toMap());

    await repository.voidSale('sale-manual-void', 'owner-1', 'mistake');

    expect(await onHand('stock-1'), 5000);
    expect(await db.query('stock_movements'), isEmpty);
  });

  test('void rolls back when its original stock row is missing', () async {
    await repository.saveSale(
      buildSale(id: 'sale-missing-stock', itemId: 'item-missing-stock'),
    );
    await db.delete('store_inventory', where: 'id = ?', whereArgs: ['stock-1']);

    await expectLater(
      repository.voidSale('sale-missing-stock', 'owner-1', 'mistake'),
      throwsException,
    );
    final sale = (await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: ['sale-missing-stock'],
    )).single;
    expect(sale['status'], 'COMPLETED');
    expect(await db.query('stock_movements'), hasLength(1));
  });

  test(
    'backup and restore preserve movements without replaying deduction',
    () async {
      final sale = buildSale(id: 'sale-backup', itemId: 'item-backup');
      await repository.saveSale(sale);

      final backupPath = await DataExporter.exportToJson(
        db,
        requestingUserId: 'owner-1',
      );
      await DataImporter.importFromJson(
        db,
        backupPath,
        requestingUserId: 'owner-1',
      );

      expect(await onHand('stock-1'), 4000);
      expect(await db.query('stock_movements'), hasLength(1));
      expect(
        (await db.query('sale_items')).single['stock_store_id'],
        'store-direct',
      );

      await repository.saveSale(sale);
      expect(await onHand('stock-1'), 4000);
      expect(await db.query('stock_movements'), hasLength(1));

      final secondBackup = await DataExporter.exportToJson(
        db,
        requestingUserId: 'owner-1',
      );
      await DataImporter.importFromJson(
        db,
        secondBackup,
        requestingUserId: 'owner-1',
      );
      expect(await onHand('stock-1'), 4000);
      expect(await db.query('stock_movements'), hasLength(1));
    },
  );

  test('v27 upgrades add the movement ledger and cloud baseline without losing stock', () async {
    final path = p.join(tempDir.path, 'v27.db');
    var legacy = await LocalDatabase.openAt(path);
    final now = DateTime.now().toIso8601String();
    await legacy.insert('stores', {
      'id': 'legacy-store',
      'name': 'Legacy store',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await legacy.insert('products', {
      'id': 'legacy-product',
      'name': 'Legacy sugar',
      'code': 'LEGACY-SUGAR',
      'unit': 'kg',
      'selling_price_minor_units': 1000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await legacy.insert('store_inventory', {
      'id': 'legacy-stock',
      'store_id': 'legacy-store',
      'product_id': 'legacy-product',
      'on_hand_milliunits': 7000,
      'reorder_milliunits': 1000,
      'created_at': now,
      'updated_at': now,
    });
    await legacy.execute('DROP TABLE stock_movements');
    await legacy.execute(
      'ALTER TABLE store_inventory DROP COLUMN movement_sync_seq',
    );
    await legacy.execute('PRAGMA user_version = 27');
    await legacy.close();

    legacy = await LocalDatabase.openAt(path);
    try {
      expect(await legacy.getVersion(), LocalDatabase.schemaVersion);
      final stock = (await legacy.query(
        'store_inventory',
        where: 'id = ?',
        whereArgs: ['legacy-stock'],
      )).single;
      expect(stock['on_hand_milliunits'], 7000);
      expect(stock['movement_sync_seq'], 0);
      expect(stock['cloud_on_hand_milliunits'], 7000);
      expect(await legacy.query('stock_movements'), isEmpty);
      expect(await legacy.query('inventory_stock_adjustments'), isEmpty);
      final triggers = await legacy.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger'",
      );
      expect(
        triggers.map((row) => row['name']),
        contains('stock_movements_restore_requires_deduction'),
      );
    } finally {
      await legacy.close();
    }
  });

  test(
    'durable movement identity blocks a second deduction for one line',
    () async {
      await repository.saveSale(
        buildSale(id: 'sale-unique', itemId: 'item-unique'),
      );
      final movement = (await db.query('stock_movements')).single;
      final duplicate = Map<String, dynamic>.from(movement)
        ..['id'] = 'stock:item-unique:deduct:replay';

      await expectLater(
        db.insert('stock_movements', duplicate),
        throwsException,
      );
      expect(await onHand('stock-1'), 4000);
      expect(await db.query('stock_movements'), hasLength(1));
    },
  );
}
