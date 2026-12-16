import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Multi-unit (Carton + Piece) regression coverage against the REAL SQLite
/// repositories — fake-repository widget tests cannot catch hydration or
/// persistence defects.
void main() {
  late Database db;
  late SqfliteInventoryRepository inventory;
  late SqfliteDirectPurchaseRepository purchases;

  const storeId = 'store-1';
  const ownerId = 'u-owner';

  Product packProduct({
    String id = 'prod-pack',
    int piecesPerCarton = 6,
    int? piecePrice,
  }) =>
      Product(
        id: id,
        name: 'Cooking Oil $id',
        code: 'OIL-$id',
        unit: 'Carton',
        packUnits: [
          ProductPackUnit(
            unit: 'Piece',
            factorMilliunits: piecesPerCarton * 1000,
            priceMinorUnits: piecePrice,
          ),
        ],
        sellingPriceMinorUnits: 12000,
        boughtPriceMinorUnits: 9000,
        isActive: true,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
      );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    inventory = SqfliteInventoryRepository(db);
    purchases = SqfliteDirectPurchaseRepository(db);

    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('stores', {
      'id': storeId,
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
    });
  });

  tearDown(() async => db.close());

  Future<Product?> productById(String id) async {
    final rows = await db.query('products', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    return Product.fromMap(rows.first);
  }

  group('packUnits survive creation and every read path', () {
    test('createProductWithStockMulti keeps pack units + prices', () async {
      await inventory.createProductWithStockMulti(
        product: packProduct(piecePrice: 2100),
        storeStocks: [
          MultiStoreStock(
            storeId: storeId,
            onHandMilliunits: 23000, // 3 cartons + 5 pieces
            reorderMilliunits: 6000,
          ),
        ],
      );

      // Raw row: pack_units_json must not be NULL.
      final stored = await productById('prod-pack');
      expect(stored, isNotNull);
      expect(stored!.packUnits, hasLength(1));
      expect(stored.packUnits.single.unit, 'Piece');
      expect(stored.packUnits.single.factorMilliunits, 6000);
      expect(stored.packUnits.single.priceMinorUnits, 2100);

      // getInventory hydration.
      final items = await inventory.getInventory(storeId: storeId);
      final item = items.singleWhere((i) => i.product.id == 'prod-pack');
      expect(item.product.packUnits, hasLength(1));
      expect(item.product.packUnits.single.priceMinorUnits, 2100);
      expect(item.product.unitOptionCount, 2);
      expect(item.product.priceForUnitIndex(1), 2100);

      // getInventoryPage hydration.
      final (page, _) = await inventory.getInventoryPage(storeId: storeId);
      expect(page.single.product.packUnits, hasLength(1));

      await db.update(
        'products',
        {'avg_cost_mm': 1500000},
        where: 'id = ?',
        whereArgs: ['prod-pack'],
      );
      final (costPage, _) = await inventory.getInventoryPage(storeId: storeId);
      expect(costPage.single.product.avgCostMm, 1500000);

      // POS search hydration — the defect that hid the unit selector.
      final matches = await inventory.searchProducts(
        storeId: storeId,
        query: 'oil',
      );
      expect(matches.single.product.packUnits, hasLength(1));
      expect(matches.single.product.unitOptionCount, 2);
    });

    test('createProductWithStock (single store) keeps pack units', () async {
      await inventory.createProductWithStock(
        product: packProduct(id: 'prod-single', piecesPerCarton: 8),
        storeId: storeId,
        onHandMilliunits: 8000,
        reorderMilliunits: 1000,
      );
      final stored = await productById('prod-single');
      expect(stored!.packUnits.single.factorMilliunits, 8000);
      final items = await inventory.getInventory(storeId: storeId);
      expect(items.single.product.packUnits, hasLength(1));
      // Derived piece price: 12000 / 8 = 1500 minor units.
      expect(items.single.product.priceForUnitIndex(1), 1500);
    });

    test('single-unit product reports one unit option', () async {
      await inventory.createProductWithStock(
        product: Product(
          id: 'prod-plain',
          name: 'Salt',
          code: 'SALT',
          unit: 'Pack',
          sellingPriceMinorUnits: 5000,
          boughtPriceMinorUnits: 3000,
          isActive: true,
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
        storeId: storeId,
        onHandMilliunits: 5000,
        reorderMilliunits: 0,
      );
      final items = await inventory.getInventory(storeId: storeId);
      expect(items.single.product.unitOptionCount, 1);
      expect(items.single.product.packUnits, isEmpty);
    });

    test('4 and 8 pieces per carton round-trip with derived prices', () async {
      for (final (id, pieces) in [('prod-4', 4), ('prod-8', 8)]) {
        await inventory.createProductWithStock(
          product: packProduct(id: id, piecesPerCarton: pieces),
          storeId: storeId,
          onHandMilliunits: pieces * 1000,
          reorderMilliunits: 0,
        );
        final stored = await productById(id);
        expect(stored!.packUnits.single.factorMilliunits, pieces * 1000);
        // 12000 minor per carton / pieces, half-up: 4→3000, 8→1500.
        expect(
          stored.priceForUnitIndex(1),
          (12000 + pieces ~/ 2) ~/ pieces,
        );
      }
    });

    test('productRepository.update keeps pack units and custom piece price',
        () async {
      // Mirrors the category-delete rebuild in inventory_screen_new.dart:
      // a Product copy must carry packUnits through repo.update or the
      // configuration is silently wiped.
      final products = SqfliteProductRepository(db);
      await inventory.createProductWithStockMulti(
        product: packProduct(piecePrice: 2100),
        storeStocks: [
          MultiStoreStock(
            storeId: storeId,
            onHandMilliunits: 6000,
            reorderMilliunits: 0,
          ),
        ],
      );
      final existing = (await productById('prod-pack'))!;
      await products.update(
        Product(
          id: existing.id,
          name: existing.name,
          code: existing.code,
          category: null, // the category-delete path clears this field
          weightText: existing.weightText,
          descriptionText: existing.descriptionText,
          unit: existing.unit,
          packUnits: existing.packUnits,
          sellingPriceMinorUnits: existing.sellingPriceMinorUnits,
          boughtPriceMinorUnits: existing.boughtPriceMinorUnits,
          imageData: existing.imageData,
          imageId: existing.imageId,
          isActive: existing.isActive,
          createdAt: existing.createdAt,
          updatedAt: DateTime.now(),
        ),
      );
      final after = await productById('prod-pack');
      expect(after!.packUnits, hasLength(1));
      expect(after.packUnits.single.factorMilliunits, 6000);
      expect(after.packUnits.single.priceMinorUnits, 2100);
      expect(after.category, isNull);
    });
  });

  group('direct purchase billed-unit conversion', () {
    Future<void> seedPackProduct() async {
      await db.insert('products', {
        'id': 'prod-pack',
        'name': 'Cooking Oil',
        'code': 'OIL',
        'category': null,
        'unit': 'Carton',
        'pack_units_json':
            '[{"unit":"Piece","factor_milliunits":6000}]',
        'selling_price_minor_units': 12000,
        'bought_price_minor_units': 9000,
        'is_active': 1,
        'created_at': DateTime.now().toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
      });
      await db.insert('store_inventory', {
        'id': 'si-1',
        'store_id': storeId,
        'product_id': 'prod-pack',
        'on_hand_milliunits': 0,
        'cloud_on_hand_milliunits': 0,
        'reorder_milliunits': 0,
        'movement_sync_seq': 0,
        'created_at': DateTime.now().toIso8601String(),
        'updated_at': DateTime.now().toIso8601String(),
        'deleted_at': null,
      });
    }

    Future<int> onHand() async {
      final rows = await db.query(
        'store_inventory',
        columns: ['on_hand_milliunits'],
        where: 'store_id = ? AND product_id = ?',
        whereArgs: [storeId, 'prod-pack'],
      );
      return (rows.first['on_hand_milliunits'] as num).toInt();
    }

    test('billed in Carton posts 6x stock and snapshots the unit', () async {
      await seedPackProduct();
      final purchase = await purchases.createPurchase(
        storeId: storeId,
        paymentMethod: 'CASH',
        userId: ownerId,
        lines: [
          DirectPurchaseLineInput(
            productId: 'prod-pack',
            quantityMilliunits: 2000, // 2 cartons
            unitCostMinorUnits: 11000,
            unitFactorMilliunits: 6000,
          ),
        ],
      );
      expect(await onHand(), 12000); // 12 pieces
      final line = purchase.lines.single;
      expect(line.unit, 'Carton');
      expect(line.unitFactorMilliunits, 6000);
      expect(line.quantityMilliunits, 2000);
    });

    test('billed in Piece posts 1x stock and snapshots the unit', () async {
      await seedPackProduct();
      final purchase = await purchases.createPurchase(
        storeId: storeId,
        paymentMethod: 'CASH',
        userId: ownerId,
        lines: [
          DirectPurchaseLineInput(
            productId: 'prod-pack',
            quantityMilliunits: 5000, // 5 pieces
            unitCostMinorUnits: 1900,
            unitFactorMilliunits: 1000,
          ),
        ],
      );
      expect(await onHand(), 5000);
      final line = purchase.lines.single;
      expect(line.unit, 'Piece');
      expect(line.unitFactorMilliunits, 1000);
    });

    test('null factor keeps the biggest-unit default', () async {
      await seedPackProduct();
      final purchase = await purchases.createPurchase(
        storeId: storeId,
        paymentMethod: 'CASH',
        userId: ownerId,
        lines: [
          DirectPurchaseLineInput(
            productId: 'prod-pack',
            quantityMilliunits: 1000, // 1 carton
            unitCostMinorUnits: 11000,
          ),
        ],
      );
      expect(await onHand(), 6000);
      expect(purchase.lines.single.unit, 'Carton');
      expect(purchase.lines.single.unitFactorMilliunits, 6000);
    });

    test('a factor outside the pack chain is rejected', () async {
      await seedPackProduct();
      await expectLater(
        purchases.createPurchase(
          storeId: storeId,
          paymentMethod: 'CASH',
          userId: ownerId,
          lines: [
            DirectPurchaseLineInput(
              productId: 'prod-pack',
              quantityMilliunits: 1000,
              unitCostMinorUnits: 11000,
              unitFactorMilliunits: 4000, // not a configured unit
            ),
          ],
        ),
        throwsA(isA<Exception>()),
      );
      expect(await onHand(), 0);
    });
  });
}
