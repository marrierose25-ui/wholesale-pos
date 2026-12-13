import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

/// PK-01 (assumption A5): an auto-picklist line names the unit the cashier
/// sold, and a fraction is picked in whole smallest units rounded up.
void main() {
  late Database db;
  late SqfliteSaleRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteSaleRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'user-1',
      'username': 'abebe',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    // Carton of 12 Piece, stocked as 100 cartons (1,200,000 piece milliunits).
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'carton-prod',
      unit: 'Carton',
      onHandMilliunits: 1200000,
    );
    await db.update(
      'products',
      {
        'pack_units_json': jsonEncode([
          {'unit': 'Piece', 'factor_milliunits': 12000},
        ]),
      },
      where: 'id = ?',
      whereArgs: ['carton-prod'],
    );
    // A single-unit weighed product.
    await db.insert('products', {
      'id': 'kg-prod',
      'name': 'Rice',
      'code': 'RICE',
      'unit': 'kg',
      'selling_price_minor_units': 10000,
      'bought_price_minor_units': 0,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-store-1-kg-prod',
      'store_id': 'store-1',
      'product_id': 'kg-prod',
      'on_hand_milliunits': 100000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.update('stores', {'auto_picklist': 1});
  });

  tearDown(() async => db.close());

  SaleItem line({
    required String id,
    required String productId,
    required int billed,
    required int? factor,
    int price = 1200,
  }) {
    final total = MoneyUtils.tryLineTotalMinorUnits(price, billed)!;
    return SaleItem(
      id: id,
      saleId: 'sale-1',
      productId: productId,
      stockStoreId: 'store-1',
      productNameSnapshot: productId,
      unitPriceSnapshotMinorUnits: price,
      quantityText: '${billed / 1000}',
      billingQuantityMilliunits: billed,
      unitFactorMilliunits: factor,
      lineDiscountMinorUnits: 0,
      lineTotalMinorUnits: total,
    );
  }

  Future<void> save(SaleItem item) async {
    await repository.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-1',
        cashierId: 'user-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        subtotalMinorUnits: item.lineTotalMinorUnits,
        discountMinorUnits: 0,
        totalMinorUnits: item.lineTotalMinorUnits,
        amountPaidMinorUnits: item.lineTotalMinorUnits,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [item],
      ),
    );
  }

  Future<Map<String, Object?>> saveOne(SaleItem item) async {
    await save(item);
    return (await db.query('picklist_items')).single;
  }

  test('12 Piece of a carton product is picked as 12 Piece', () async {
    final row = await saveOne(
      line(id: 'i1', productId: 'carton-prod', billed: 12000, factor: 1000),
    );
    expect(row['unit'], 'Piece');
    expect(row['requested_qty'], 12);
  });

  test('1 Carton is picked as 1 Carton', () async {
    final row = await saveOne(
      line(id: 'i1', productId: 'carton-prod', billed: 1000, factor: 12000),
    );
    expect(row['unit'], 'Carton');
    expect(row['requested_qty'], 1);
  });

  test('1.5 Carton is picked as 18 Piece', () async {
    final row = await saveOne(
      line(id: 'i1', productId: 'carton-prod', billed: 1500, factor: 12000),
    );
    expect(row['unit'], 'Piece');
    expect(row['requested_qty'], 18);
  });

  test('0.3 kg of a single-unit product is picked as 1 kg', () async {
    final row = await saveOne(
      line(id: 'i1', productId: 'kg-prod', billed: 300, factor: null),
    );
    expect(row['unit'], 'kg');
    expect(row['requested_qty'], 1);
  });

  test(
    'a sale with no qualifying line writes no picklist and no outbox row',
    () async {
      await db.update('stores', {'auto_picklist': 0});
      await save(
        line(id: 'i1', productId: 'kg-prod', billed: 300, factor: null),
      );
      expect(await db.query('picklists'), isEmpty);
      final outbox = await db.query(
        'sync_outbox',
        where: "entity_type IN ('picklist', 'picklist_item')",
      );
      expect(outbox, isEmpty);
    },
  );

  group('PK-02 void cancels the sale-linked picklist', () {
    Future<String> sellAuto() async {
      await saveOne(
        line(id: 'i1', productId: 'carton-prod', billed: 1000, factor: 12000),
      );
      return (await db.query('picklists')).single['id'] as String;
    }

    test('voiding the sale tombstones the open picklist and queues it',
        () async {
      final listId = await sellAuto();
      await db.delete('sync_outbox');
      await repository.voidSale('sale-1', 'user-1', 'wrong goods');
      final list = (await db.query(
        'picklists',
        where: 'id = ?',
        whereArgs: [listId],
      )).single;
      expect(list['deleted_at'], isNotNull);
      final lines = await db.query(
        'picklist_items',
        where: 'picklist_id = ?',
        whereArgs: [listId],
      );
      expect(lines.every((l) => l['deleted_at'] != null), isTrue);
      final outbox = await db.query(
        'sync_outbox',
        where: "entity_type = 'picklist' AND entity_id = ?",
        whereArgs: [listId],
      );
      expect(outbox, isNotEmpty);
    });

    test(
      'a completed picklist stays and a return list is queued for the '
      'picked goods',
      () async {
        final listId = await sellAuto();
        await db.update(
          'picklists',
          {'status': 'COMPLETED'},
          where: 'id = ?',
          whereArgs: [listId],
        );
        await db.update(
          'picklist_items',
          {'taken_qty': 1},
          where: 'picklist_id = ?',
          whereArgs: [listId],
        );
        await db.delete('sync_outbox');
        await repository.voidSale('sale-1', 'user-1', 'wrong goods');
        final list = (await db.query(
          'picklists',
          where: 'id = ?',
          whereArgs: [listId],
        )).single;
        expect(list['deleted_at'], isNull);
        expect(list['status'], 'COMPLETED');

        final returned = (await db.query(
          'picklists',
          where: 'id = ?',
          whereArgs: ['return:$listId'],
        )).single;
        expect(returned['status'], 'PENDING');
        expect(returned['sale_id'], isNull);
        expect(returned['customer_name'], startsWith('Return: '));
        final returnLines = await db.query(
          'picklist_items',
          where: 'picklist_id = ?',
          whereArgs: ['return:$listId'],
        );
        expect(returnLines, hasLength(1));
        expect(returnLines.single['requested_qty'], 1);
        expect(returnLines.single['taken_qty'], 0);
        final queued = await db.query(
          'sync_outbox',
          where: "entity_type = 'picklist' AND entity_id = ?",
          whereArgs: ['return:$listId'],
        );
        expect(queued, isNotEmpty);
        final audit = await db.query(
          'audit_logs',
          where: "action = 'VOIDED_SALE_PICKLIST_RETURN'",
        );
        expect(audit, hasLength(1));
      },
    );

    test('manual picklists are never touched by a void', () async {
      await sellAuto();
      final now = DateTime.now().toIso8601String();
      await db.insert('picklists', {
        'id': 'manual-1',
        'customer_name': 'Walk-in',
        'status': 'PENDING',
        'created_by': 'user-1',
        'sale_id': null,
        'created_at': now,
        'updated_at': now,
      });
      await repository.voidSale('sale-1', 'user-1', 'wrong goods');
      final manual = (await db.query(
        'picklists',
        where: 'id = ?',
        whereArgs: ['manual-1'],
      )).single;
      expect(manual['deleted_at'], isNull);
    });
  });

  test('MU-03: 2 Carton(12) + 5 Piece sum to 29 Piece in the summary',
      () async {
    final carton = line(
      id: 'i1',
      productId: 'carton-prod',
      billed: 2000,
      factor: 12000,
      price: 12000,
    );
    final pieces = line(
      id: 'i2',
      productId: 'carton-prod',
      billed: 5000,
      factor: 1000,
      price: 1000,
    );
    final total = carton.lineTotalMinorUnits + pieces.lineTotalMinorUnits;
    await repository.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-1',
        cashierId: 'user-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        amountPaidMinorUnits: total,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [carton, pieces],
      ),
    );
    final rows = await repository.getProductSalesSummary(userId: 'user-1');
    expect(rows.single['total_qty_milliunits'], 29000);
    expect(rows.single['unit'], 'Piece');
  });

  group('MU-02 unit sizes are locked once stock exists', () {
    Future<Product> load(String id) async => Product.fromMap(
      (await db.query('products', where: 'id = ?', whereArgs: [id])).single,
    );

    Future<Product> withPack(String unit, int factor) async {
      final row = Map<String, Object?>.of(
        (await db.query(
          'products',
          where: 'id = ?',
          whereArgs: ['carton-prod'],
        )).single,
      );
      row['pack_units_json'] = jsonEncode([
        {'unit': unit, 'factor_milliunits': factor},
      ]);
      row['updated_at'] = DateTime.now().toIso8601String();
      return Product.fromMap(row);
    }

    test('changing a factor of a stocked product is refused', () async {
      final changed = await withPack('Piece', 6000);
      await expectLater(
        SqfliteProductRepository(db).update(changed),
        throwsA(isA<StateError>()),
      );
      expect((await load('carton-prod')).packUnits.single.factorMilliunits,
          12000);
    });

    test('relabelling a unit without changing its factor is allowed',
        () async {
      await SqfliteProductRepository(db).update(await withPack('Pcs', 12000));
      expect((await load('carton-prod')).packUnits.single.unit, 'Pcs');
    });

    test('a product with no stock and no movements may change factors',
        () async {
      await db.update(
        'store_inventory',
        {'on_hand_milliunits': 0},
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      );
      await SqfliteProductRepository(db).update(await withPack('Piece', 6000));
      expect((await load('carton-prod')).packUnits.single.factorMilliunits,
          6000);
    });
  });
}
