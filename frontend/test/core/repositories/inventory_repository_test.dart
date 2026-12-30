import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';

// Inventory foundation: store management rules, atomic product+opening-stock
// creation, per-store stock records, and the All-stores aggregation the
// Inventory screen relies on.
void main() {
  late Database db;
  late SqfliteInventoryRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteInventoryRepository(db);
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
        'permissions': '[]',
        'created_at': now,
      });
    }
  });

  tearDown(() async {
    await db.close();
  });

  Future<String> makeStore(String name) async {
    await repository.createStore(name);
    final stores = await repository.getStores();
    return stores.firstWhere((s) => s.name == name).id;
  }

  Product draft({String name = 'Berbere'}) {
    final now = DateTime(2026, 11, 27);
    return Product(
      id: '',
      name: name,
      code: '',
      unit: 'Kg',
      sellingPriceMinorUnits: 12000,
      boughtPriceMinorUnits: 8000,
      createdAt: now,
      updatedAt: now,
    );
  }

  /// Helper: create a product stocked in store [a], return its product id.
  Future<String> makeStoreProduct(String a, String b) async {
    await repository.createProductWithStock(
      product: draft(name: 'Eq'),
      storeId: a,
      onHandMilliunits: 8000,
      reorderMilliunits: 2000,
    );
    return (await db.query('products', where: "name = 'Eq'")).single['id']
        as String;
  }

  group('stores', () {
    test('creates and lists stores', () async {
      await repository.createStore('  Main Branch  ');
      final stores = await repository.getStores();
      expect(stores, hasLength(1));
      expect(stores.single.name, 'Main Branch'); // trimmed
    });

    test('rejects an empty name', () async {
      expect(() => repository.createStore('   '), throwsA(anything));
      expect(await repository.getStores(), isEmpty);
    });

    test('rejects case/whitespace duplicate names', () async {
      await repository.createStore('Main Branch');
      expect(
        () => repository.createStore('  main branch '),
        throwsA(predicate((e) => '$e'.contains('already exists'))),
      );
      expect(await repository.getStores(), hasLength(1));
    });

    test('deletes a genuinely empty store', () async {
      final id = await makeStore('Empty');
      await repository.deleteStore(id);
      expect(await repository.getStores(), isEmpty);
      // Tombstone, not a physical delete: the row stays for sync.
      final rows = await db.query('stores');
      expect(rows, hasLength(1));
      expect(rows.single['deleted_at'], isNotNull);
    });

    test('keeps stores with unfinished fakturs, pickups and Warehouse lists', () async {
      final store = await makeStore('Waiting');
      await repository.createProductWithStock(product: draft(), storeId: store,
          onHandMilliunits: 0, reorderMilliunits: 0);
      final product = (await db.query('products')).single['id'] as String;
      final now = DateTime.now().toIso8601String();
      await db.insert('pos_customers', {'id': 'c', 'name': 'Customer', 'created_at': now});
      await db.insert('bulk_orders', {'id': 'o', 'customer_id': 'c', 'store_id': store,
        'created_by': 'owner-1', 'created_at': now, 'updated_at': now});
      await db.insert('bulk_order_lines', {'id': 'l', 'order_id': 'o', 'line_no': 1,
        'product_id': product, 'product_name_snapshot': 'Berbere', 'unit_factor_milliunits': 1000,
        'quantity_milliunits': 1000, 'list_price_minor_units': 100,
        'unit_price_minor_units': 100, 'created_at': now, 'updated_at': now});
      Future<void> refused(String message) => expectLater(repository.deleteStore(store),
          throwsA(predicate((e) => '$e'.contains(message))));
      await refused('1 faktur that is not finished');
      await db.update('bulk_orders', {'archived_at': now}, where: 'id = ?', whereArgs: ['o']);
      await db.insert('bulk_order_takes', {'id': 'later', 'order_id': 'o', 'line_id': 'l',
        'kind': 'LATER', 'quantity_milliunits': 1000, 'created_by': 'owner-1', 'created_at': now});
      await refused('1 customer still has');
      await db.insert('bulk_order_takes', {'id': 'take', 'order_id': 'o', 'line_id': 'l',
        'kind': 'TAKE', 'quantity_milliunits': 1000, 'created_by': 'owner-1', 'created_at': now});
      await db.insert('picklists', {'id': 'p', 'customer_name': 'Customer', 'created_by': 'owner-1',
        'created_at': now, 'updated_at': now});
      await db.insert('picklist_items', {'id': 'pi', 'picklist_id': 'p', 'product_name': 'Berbere',
        'requested_qty': 1, 'pickup_store_id': store, 'updated_at': now});
      await refused('A Warehouse list still has goods');
      await db.update('picklist_items', {'taken_qty': 1}, where: 'id = ?', whereArgs: ['pi']);
      await repository.deleteStore(store);
    });

    test('refuses to delete a store holding stock', () async {
      final storeId = await makeStore('Stocked');
      await repository.createProductWithStock(
        product: draft(),
        storeId: storeId,
        onHandMilliunits: 500,
        reorderMilliunits: 500,
      );
      expect(
        () => repository.deleteStore(storeId),
        throwsA(predicate((e) => '$e'.contains('stock'))),
      );
      expect(await repository.getStores(), hasLength(1));
    });

    test('deletes a store whose stock rows are all zero', () async {
      final storeId = await makeStore('Zeroed');
      await repository.createProductWithStock(
        product: draft(),
        storeId: storeId,
        onHandMilliunits: 0,
        reorderMilliunits: 500,
      );
      await repository.deleteStore(storeId);
      expect(await repository.getStores(), isEmpty);
      // Zero-stock rows are tombstoned together with the store.
      final stockRows = await db.query('store_inventory');
      expect(stockRows, isNotEmpty);
      expect(stockRows.every((r) => r['deleted_at'] != null), isTrue);
    });

    test('allows re-creating a deleted store name', () async {
      final id = await makeStore('Reuse');
      await repository.deleteStore(id);
      await repository.createStore('reuse');
      expect(await repository.getStores(), hasLength(1));
    });
  });

  group('POS inventory lookup', () {
    test('stores are ineligible until explicitly classified', () async {
      final id = await makeStore('Future Warehouse');
      expect(await repository.getSellableStores(), isEmpty);
      expect(await repository.searchProducts(storeId: id, query: ''), isEmpty);

      await repository.setStorePosDirectDeductionAsOwner(
        id,
        true,
        userId: 'owner-1',
      );
      expect((await repository.getSellableStores()).single.id, id);
      await repository.setStorePosDirectDeductionAsOwner(
        id,
        false,
        userId: 'owner-1',
      );
      expect(await repository.getSellableStores(), isEmpty);
    });

    test('POS classification requires an active owner', () async {
      final id = await makeStore('Guarded');
      // The unguarded entry point fails closed for every caller.
      expect(
        () => repository.setStorePosDirectDeduction(id, true),
        throwsA(anything),
      );
      // A non-owner actor and an unknown actor are both refused, and the
      // store stays unclassified either way.
      for (final userId in ['cashier-1', 'ghost-1']) {
        expect(
          () => repository.setStorePosDirectDeductionAsOwner(
            id,
            true,
            userId: userId,
          ),
          throwsA(anything),
        );
      }
      expect(await repository.getSellableStores(), isEmpty);
      final row = (await db.query(
        'stores',
        where: 'id = ?',
        whereArgs: [id],
      )).single;
      expect(row['pos_direct_deduction'], 0);
    });

    test('store eligibility outbox payload uses JSON booleans', () async {
      final id = await makeStore('Direct');
      for (final enabled in [true, false]) {
        await repository.setStorePosDirectDeductionAsOwner(
          id,
          enabled,
          userId: 'owner-1',
        );
        final outbox = (await db.query(
          'sync_outbox',
          where: 'entity_type = ? AND entity_id = ?',
          whereArgs: ['store', id],
          orderBy: 'rowid DESC',
          limit: 1,
        )).single;
        final payload =
            jsonDecode(outbox['payload'] as String) as Map<String, dynamic>;
        expect(payload['store']['pos_direct_deduction'], enabled);
      }
    });

    test(
      'search is store-scoped, active-only, and hides purchase price',
      () async {
        final direct = await makeStore('Direct');
        final warehouse = await makeStore('Warehouse');
        await repository.createProductWithStock(
          product: draft(name: 'Sugar'),
          storeId: direct,
          onHandMilliunits: 12500,
          reorderMilliunits: 1000,
        );
        await repository.createProductWithStock(
          product: draft(name: 'Rice'),
          storeId: warehouse,
          onHandMilliunits: 9000,
          reorderMilliunits: 1000,
        );
        await repository.setStorePosDirectDeductionAsOwner(
          direct,
          true,
          userId: 'owner-1',
        );

        final matches = await repository.searchProducts(
          storeId: direct,
          query: 'sUg',
        );
        expect(matches, hasLength(1));
        expect(matches.single.product.id, isNotEmpty);
        expect(matches.single.product.name, 'Sugar');
        expect(matches.single.storeId, direct);
        expect(matches.single.storeName, 'Direct');
        expect(matches.single.onHandMilliunits, 12500);
        expect(matches.single.product.boughtPriceMinorUnits, 0);
        expect(
          (await db.query(
            'products',
            where: "name = 'Sugar'",
          )).single['bought_price_minor_units'],
          8000,
        );
        expect(
          await repository.searchProducts(storeId: warehouse, query: ''),
          isEmpty,
        );

        // A scanned code finds it, and the faktur's Discount switch gets its
        // discount price.
        await db.update('products', {
          'code': 'SKU-7',
          'discount_price_minor_units': 11000,
        }, where: "name = 'Sugar'");
        final scanned = await repository.searchProducts(
          storeId: direct,
          query: 'sku-7',
        );
        expect(scanned.single.product.name, 'Sugar');
        expect(scanned.single.product.discountPriceMinorUnits, 11000);

        await db.update('products', {'is_active': 0}, where: "name = 'Sugar'");
        expect(
          await repository.searchProducts(storeId: direct, query: ''),
          isEmpty,
        );
      },
    );

    test('applies a bounded result limit', () async {
      final direct = await makeStore('Direct');
      await repository.setStorePosDirectDeductionAsOwner(
        direct,
        true,
        userId: 'owner-1',
      );
      for (final name in ['Alpha', 'Alpine', 'Almond']) {
        await repository.createProductWithStock(
          product: draft(name: name),
          storeId: direct,
          onHandMilliunits: 1000,
          reorderMilliunits: 0,
        );
      }
      final matches = await repository.searchProducts(
        storeId: direct,
        query: 'Al',
        limit: 2,
      );
      expect(matches, hasLength(2));
      expect(matches.map((match) => match.product.name), ['Almond', 'Alpha']);
    });
  });

  group('product + opening stock (atomic)', () {
    test('creates product and stock record together', () async {
      final storeId = await makeStore('Main');
      await repository.createProductWithStock(
        product: draft(),
        storeId: storeId,
        onHandMilliunits: 12500,
        reorderMilliunits: 5000,
      );
      final products = await db.query('products');
      final stock = await db.query('store_inventory');
      expect(products, hasLength(1));
      expect(stock, hasLength(1));
      expect(stock.single['on_hand_milliunits'], 12500);
      expect(stock.single['reorder_milliunits'], 5000);
      expect(stock.single['store_id'], storeId);
      expect(stock.single['product_id'], products.single['id']);
      expect(products.single['bought_price_minor_units'], 8000);
    });

    test('enqueues product and stock rows in the outbox', () async {
      final storeId = await makeStore('Main');
      await repository.createProductWithStock(
        product: draft(),
        storeId: storeId,
        onHandMilliunits: 1000,
        reorderMilliunits: 0,
      );
      final outbox = await db.query('sync_outbox');
      final types = outbox.map((r) => r['entity_type']).toSet();
      expect(types, containsAll(['product', 'store_inventory']));
    });

    test('rolls back the product when validation fails', () async {
      // A stock record naming a store that does not exist must abort the
      // whole transaction — no orphan product, no orphan stock row.
      expect(
        () => repository.createProductWithStock(
          product: draft(name: 'Orphan'),
          storeId: 'no-such-store',
          onHandMilliunits: 1000,
          reorderMilliunits: 0,
        ),
        throwsA(anything),
      );
      expect(await db.query('products', where: "name = 'Orphan'"), isEmpty);
      expect(
        await db.query(
          'store_inventory',
          where: 'store_id = ?',
          whereArgs: ['no-such-store'],
        ),
        isEmpty,
      );
    });

    test('rejects duplicate product names', () async {
      final storeId = await makeStore('Main');
      await repository.createProductWithStock(
        product: draft(),
        storeId: storeId,
        onHandMilliunits: 1000,
        reorderMilliunits: 0,
      );
      expect(
        () => repository.createProductWithStock(
          product: draft(name: ' berbere '),
          storeId: storeId,
          onHandMilliunits: 1000,
          reorderMilliunits: 0,
        ),
        throwsA(predicate((e) => '$e'.contains('already exists'))),
      );
    });

    test('rejects negative quantities', () async {
      final storeId = await makeStore('Main');
      expect(
        () => repository.createProductWithStock(
          product: draft(),
          storeId: storeId,
          onHandMilliunits: -1,
          reorderMilliunits: 0,
        ),
        throwsA(anything),
      );
    });
  });

  group('inventory reads', () {
    test('all-stores view lists each product once with combined qty', () async {
      final a = await makeStore('A');
      final b = await makeStore('B');
      final c = await makeStore('C');
      await repository.createProductWithStock(
        product: draft(name: 'Flour'),
        storeId: a,
        onHandMilliunits: 10000,
        reorderMilliunits: 2000,
      );
      // Stock the same product in store B via a direct row (wizard only
      // creates the first record; future stock ops will add the rest).
      final productId =
          (await db.query('products', where: "name = 'Flour'")).single['id']
              as String;
      final now = DateTime.now().toIso8601String();
      await db.insert('store_inventory', {
        'id': 'si-b',
        'store_id': b,
        'product_id': productId,
        'on_hand_milliunits': 5000,
        'reorder_milliunits': 9000, // store B alone is low, total is not
        'created_at': now,
        'updated_at': now,
      });
      await repository.createProductWithStock(
        product: draft(name: 'Sugar'),
        storeId: c,
        onHandMilliunits: 3000,
        reorderMilliunits: 1000,
      );

      final all = await repository.getInventory();
      expect(all, hasLength(2)); // each product exactly once
      final flour = all.firstWhere((i) => i.product.name == 'Flour');
      expect(flour.stocks, hasLength(2));
      expect(flour.totalOnHandMilliunits, 15000);
      expect(flour.aggregateStatus, StockStatus.healthy); // 15000 > 11000
      final sugar = all.firstWhere((i) => i.product.name == 'Sugar');
      expect(sugar.aggregateStatus, StockStatus.healthy);
    });

    test('amber when combined stock sits exactly at combined reorder',
        () async {
      final a = await makeStore('A');
      final b = await makeStore('B');
      final productId = await makeStoreProduct(a, b);
      final now = DateTime.now().toIso8601String();
      // Store A holds 8000/2000; store B holds 4000/10000. Combined
      // on-hand (12000) equals combined reorder (12000) -> amber, even
      // though store B alone is below its own reorder mark.
      await db.insert('store_inventory', {
        'id': 'si-eq',
        'store_id': b,
        'product_id': productId,
        'on_hand_milliunits': 4000,
        'reorder_milliunits': 10000,
        'created_at': now,
        'updated_at': now,
      });
      final items = await repository.getInventory();
      expect(items.single.aggregateStatus, StockStatus.reorder);
    });

    test('single-store view shows only that store\'s stock', () async {
      final a = await makeStore('A');
      final b = await makeStore('B');
      await repository.createProductWithStock(
        product: draft(name: 'Flour'),
        storeId: a,
        onHandMilliunits: 10000,
        reorderMilliunits: 2000,
      );
      final productId =
          (await db.query('products', where: "name = 'Flour'")).single['id']
              as String;
      final now = DateTime.now().toIso8601String();
      await db.insert('store_inventory', {
        'id': 'si-b2',
        'store_id': b,
        'product_id': productId,
        'on_hand_milliunits': 500,
        'reorder_milliunits': 100,
        'created_at': now,
        'updated_at': now,
      });

      final inA = await repository.getInventory(storeId: a);
      expect(inA, hasLength(1));
      expect(inA.single.stocks, hasLength(1));
      expect(inA.single.stocks.single.storeId, a);
      expect(inA.single.totalOnHandMilliunits, 10000);

      // A product stocked only in B must not appear under A — covered by
      // the single-stock assertion above; B's view returns its own row.
      final inB = await repository.getInventory(storeId: b);
      expect(inB.single.totalOnHandMilliunits, 500);
    });

    test('inactive products are excluded from the list', () async {
      final a = await makeStore('A');
      await repository.createProductWithStock(
        product: draft(),
        storeId: a,
        onHandMilliunits: 1000,
        reorderMilliunits: 0,
      );
      await db.update('products', {'is_active': 0});
      expect(await repository.getInventory(), isEmpty);
    });

    test('large inventories chunk product and image lookups', () async {
      final storeId = await makeStore('Bulk store');
      final now = DateTime(2026, 11, 30).toIso8601String();
      final batch = db.batch();
      // 1,101 distinct product IDs exceeds SQLite builds configured with the
      // legacy 999 bind-variable ceiling. Both IN queries must be chunked.
      for (var i = 0; i < 1101; i++) {
        final id = 'bulk-product-$i';
        batch.insert('products', {
          'id': id,
          'name': 'Bulk item $i',
          'code': 'bulk-code-$i',
          'category': null,
          'unit': 'Pieces',
          'selling_price_minor_units': 100,
          'bought_price_minor_units': 50,
          'is_active': 1,
          'created_at': now,
          'updated_at': now,
        });
        batch.insert('store_inventory', {
          'id': 'bulk-stock-$i',
          'store_id': storeId,
          'product_id': id,
          'on_hand_milliunits': 1000,
          'reorder_milliunits': 100,
          'created_at': now,
          'updated_at': now,
        });
      }
      await batch.commit(noResult: true);

      final items = await repository.getInventory();
      expect(items, hasLength(1101));
      expect(items.firstWhere((item) => item.product.id == 'bulk-product-0')
          .stocks.single.onHandMilliunits, 1000);
    });
  });
}
