import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

/// An auto-picklist line names the unit the cashier
/// sold, and a fraction is picked in exact smallest units.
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
    String? label,
  }) {
    final total = MoneyUtils.tryLineTotalMinorUnits(price, billed)!;
    return SaleItem(
      id: id,
      saleId: 'sale-1',
      productId: productId,
      stockStoreId: 'store-1',
      productNameSnapshot: productId,
      unitPriceSnapshotMinorUnits: price,
      quantityText: '${billed / 1000}${label == null ? '' : ' $label'}',
      billingQuantityMilliunits: billed,
      unitFactorMilliunits: factor,
      lineDiscountMinorUnits: 0,
      lineTotalMinorUnits: total,
    );
  }

  Future<void> save(SaleItem item, {bool collectLater = false}) async {
    await repository.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-1',
        cashierId: 'user-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        collectLater: collectLater,
        customerId: collectLater ? 'customer' : null,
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

  test('0.3 kg of a single-unit product is picked as 0.3 kg', () async {
    final row = await saveOne(
      line(id: 'i1', productId: 'kg-prod', billed: 300, factor: null),
    );
    expect(row['unit'], 'kg');
    expect(row['requested_qty'], 300);
    expect(row['qty_scale'], 1000);
  });

  for (final (billed, kg, pieces) in [
    (1500, 1500, 18), (2500, 2500, 30),
    (1250, 1250, 15), (300, 300, 3600),
  ]) {
    test('warehouse keeps $billed thousandths of kg in scale 1000', () async {
      final row = await saveOne(line(id: 'i1', productId: 'kg-prod', billed: billed, factor: null));
      expect((row['requested_qty'], row['qty_scale'], row['unit']), (kg, 1000, 'kg'));
    });

    test('warehouse asks for $billed of a carton in $pieces pieces', () async {
      final row = await saveOne(
        line(id: 'i1', productId: 'carton-prod', billed: billed, factor: 12000),
      );
      expect(
        (row['requested_qty'], row['qty_scale'], row['unit']),
        (pieces, pieces >= 1000 ? 1000 : 1, 'Piece'),
      );
    });
  }

  test('a carton of ten asks for exactly 12.5 pieces', () async {
    await db.update('products', {
      'pack_units_json': jsonEncode([
        {'unit': 'Piece', 'factor_milliunits': 10000},
      ]),
    }, where: "id = 'carton-prod'");
    final row = await saveOne(line(id: 'i1', productId: 'carton-prod', billed: 1250, factor: 10000));
    expect((row['requested_qty'], row['qty_scale'], row['unit']), (12500, 1000, 'Piece'));
  });

  test('giving half a kg then one kg completes a 1.5 kg list', () async {
    final row = await saveOne(line(id: 'i1', productId: 'kg-prod', billed: 1500, factor: null));
    final lists = SqflitePicklistRepository(db);
    final listId = row['picklist_id'] as String;
    var item = (await lists.getItems(listId)).single;
    await lists.updateItemQuantities(listId, [item.copyWith(takenQty: 500)], userId: 'user-1');
    item = (await lists.getItems(listId)).single;
    expect(item.requestedQty - item.takenQty, 1000);
    await lists.updateItemQuantities(listId, [item.copyWith(takenQty: 1500)], userId: 'user-1');
    expect((await lists.getItems(listId)).single.isFulfilled, isTrue);
    expect((await db.query('picklists')).single['status'], 'COMPLETED');
  });

  test('editing 1.5 kg to 2.5 kg after giving 1 kg leaves 1.5 kg', () async {
    final row = await saveOne(line(id: 'i1', productId: 'kg-prod', billed: 1500, factor: null));
    final lists = SqflitePicklistRepository(db);
    final listId = row['picklist_id'] as String;
    final item = (await lists.getItems(listId)).single;
    await lists.updateItemQuantities(listId, [item.copyWith(takenQty: 1000)], userId: 'user-1');
    await repository.editSale(
      SaleEdit(
        saleId: 'sale-1', expectedRevision: 0, kind: 'ITEMS',
        newLines: [SaleEditLine(productId: 'kg-prod', unitIndex: 0,
            quantityMilliunits: 2500, unitPriceMinorUnits: 1200)],
        newPayments: const SalePaymentSplit(cash: 3000, bank: 0, loan: 0),
      ),
      userId: 'user-1',
    );
    final updated = (await lists.getItems(listId)).single;
    expect((updated.requestedMilliunits, updated.takenMilliunits, updated.leftMilliunits),
        (2500, 1000, 1500));
    expect((await db.query('store_inventory', where: "product_id = 'kg-prod'")).single['on_hand_milliunits'], 97500);
  });

  for (final given in [4, 3]) {
    test('$given of 4 Carton given, then 5.5 sold: the rest is asked', () async {
      final row = await saveOne(line(id: 'i1', productId: 'carton-prod',
          billed: 4000, factor: 12000, label: 'Carton'));
      final lists = SqflitePicklistRepository(db);
      Future<void> give(String id, int quantity) async {
        final item = PicklistItem.fromMap((await db.query('picklist_items',
            where: 'id = ?', whereArgs: [id])).single);
        await lists.updateItemQuantities(item.picklistId,
            [item.copyWith(takenQty: quantity)], userId: 'user-1');
      }
      var revision = 0;
      Future<List<String>> sell(int quantity) async {
        await repository.editSale(
          SaleEdit(
            saleId: 'sale-1', expectedRevision: revision++, kind: 'ITEMS',
            newLines: [SaleEditLine(productId: 'carton-prod', unitIndex: 0,
                quantityMilliunits: quantity, unitPriceMinorUnits: 1200)],
            newPayments: SalePaymentSplit(
                cash: quantity * 1200 ~/ 1000, bank: 0, loan: 0),
          ),
          userId: 'user-1',
        );
        return [
          for (final r in await db.query('picklist_items',
              where: 'deleted_at IS NULL', orderBy: 'rowid'))
            '${r['taken_qty']}/${r['requested_qty']}@${r['qty_scale']} ${r['unit']}',
        ];
      }

      await give(row['id'] as String, given);
      // 5.5 Carton are 66 Piece.
      final rest = 66 - given * 12;
      expect(await sell(5500),
          ['$given/$given@1 Carton', '0/$rest@1 Piece']);
      final second = (await db.query('picklist_items', orderBy: 'rowid')).last;
      await give(second['id'] as String, 1);
      // 5.25 Carton are 63.
      expect(await sell(5250),
          ['$given/$given@1 Carton', '1/${rest - 3}@1 Piece']);
    });
  }

  test('void after a partial give restores the sold stock once', () async {
    final row = await saveOne(line(id: 'i1', productId: 'kg-prod', billed: 1500, factor: null));
    final lists = SqflitePicklistRepository(db);
    final listId = row['picklist_id'] as String;
    final item = (await lists.getItems(listId)).single;
    await lists.updateItemQuantities(listId, [item.copyWith(takenQty: 500)], userId: 'user-1');
    await repository.voidSale('sale-1', 'user-1', 'wrong goods');
    expect((await db.query('store_inventory', where: "product_id = 'kg-prod'")).single['on_hand_milliunits'], 100000);
    expect((await db.query('picklists')).single['deleted_at'], isNotNull);
  });

  test('return after a partial give only removes the remaining request', () async {
    final row = await saveOne(line(id: 'i1', productId: 'kg-prod', billed: 1500, factor: null));
    final lists = SqflitePicklistRepository(db);
    final listId = row['picklist_id'] as String;
    final item = (await lists.getItems(listId)).single;
    await lists.updateItemQuantities(listId, [item.copyWith(takenQty: 500)], userId: 'user-1');
    await repository.editSale(
      const SaleEdit(
        saleId: 'sale-1', expectedRevision: 0, kind: 'RETURN',
        refund: RefundWay.cash,
        newLines: [SaleEditLine(productId: 'kg-prod', unitIndex: 0,
            quantityMilliunits: 1000, unitPriceMinorUnits: 1200)],
        newPayments: SalePaymentSplit(cash: 1200, bank: 0, loan: 0),
      ),
      userId: 'user-1',
    );
    final updated = (await lists.getItems(listId)).single;
    expect((updated.requestedMilliunits, updated.takenMilliunits, updated.leftMilliunits),
        (1000, 500, 500));
    expect((await db.query('store_inventory', where: "product_id = 'kg-prod'")).single['on_hand_milliunits'], 99000);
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

    test('a completed picklist stays as history and nothing new goes to the '
        'warehouse; the stock is back', () async {
      final listId = await sellAuto();
      await db.update('picklists', {'status': 'COMPLETED'});
      await db.update('picklist_items', {'taken_qty': 1});
      await repository.voidSale('sale-1', 'user-1', 'wrong goods');
      final list = (await db.query('picklists')).single;
      expect(list['id'], listId);
      expect(list['deleted_at'], isNull);
      expect(list['status'], 'COMPLETED');
      final stock = (await db.query(
        'store_inventory',
        where: "product_id = 'carton-prod'",
      )).single;
      expect(stock['on_hand_milliunits'], 1200000);
    });

    test('goods can not leave the list of a sale: the stock would be lost',
        () async {
      final listId = await sellAuto();
      final lists = SqflitePicklistRepository(db);
      final item = (await lists.getItems(listId)).single;
      final refused = throwsA(
        predicate((e) => '$e'.contains(Picklist.belongsToSale)),
      );
      await expectLater(lists.deletePicklist(listId), refused);
      await expectLater(lists.deletePicklistItem(listId, item.id), refused);
      expect(await lists.getItems(listId), hasLength(1));
    });

    Future<void> edit(int revision, List<(String, int, int)> lines) =>
        repository.editSale(
          SaleEdit(
            saleId: 'sale-1',
            expectedRevision: revision,
            newLines: [
              for (final (product, unit, qty) in lines)
                SaleEditLine(
                  productId: product,
                  unitIndex: unit,
                  quantityMilliunits: qty,
                  unitPriceMinorUnits: 100,
                ),
            ],
            newPayments: SalePaymentSplit(
              cash: lines.fold(0, (sum, l) => sum + l.$3 ~/ 10),
              bank: 0,
              loan: 0,
            ),
            kind: 'ITEMS',
          ),
          userId: 'user-1',
        );
    Future<List<String>> waiting() async => [
      for (final r in await db.rawQuery(
        'SELECT pi.* FROM picklist_items pi JOIN picklists p '
        'ON p.id = pi.picklist_id WHERE pi.deleted_at IS NULL '
        'AND p.deleted_at IS NULL ORDER BY pi.product_name, pi.rowid',
      ))
        '${r['product_name']} ${r['taken_qty']}/${r['requested_qty']} '
            '${r['unit']}',
    ];

    test('an edit or a return changes what the warehouse gives out', () async {
      await db.update(
        'products',
        {'name': 'carton-prod'},
        where: "id = 'carton-prod'",
      );
      await save(
        line(id: 'i1', productId: 'carton-prod', billed: 10000, factor: 12000),
      );
      expect(await waiting(), ['carton-prod 0/10 Carton']);
      await edit(0, [('carton-prod', 0, 4000), ('kg-prod', 0, 2000)]);
      expect(await waiting(), ['Rice 0/2 kg', 'carton-prod 0/4 Carton']);
      // 3 cartons are given; the customer then keeps 5, then 2.
      await db.update(
        'picklist_items',
        {'taken_qty': 3},
        where: "product_name = 'carton-prod'",
      );
      await edit(1, [('carton-prod', 0, 5000)]);
      expect(await waiting(), ['carton-prod 3/5 Carton']);
      await edit(2, [('carton-prod', 0, 2000)]);
      expect(await waiting(), ['carton-prod 3/3 Carton']);
      expect(
        await db.query('picklists', where: "status = 'COMPLETED'"),
        hasLength(1),
      );
      // The list is finished; more goods get a list of their own.
      await edit(3, [('carton-prod', 0, 7000)]);
      expect(await waiting(), [
        'carton-prod 3/3 Carton',
        'carton-prod 0/4 Carton',
      ]);
    });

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

  group('Unit sizes change with stock, carton count kept (2026-12-13)', () {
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

    Future<int> onHand() async => (await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'product_id = ?',
      whereArgs: ['carton-prod'],
    )).single['on_hand_milliunits'] as int;

    test('void uses the current carton size while preserving sale value', () async {
      await db.update('store_inventory', {'on_hand_milliunits': 120000},
          where: 'product_id = ?', whereArgs: ['carton-prod']);
      await db.update('products', {'avg_cost_mm': 1000000},
          where: 'id = ?', whereArgs: ['carton-prod']);
      await save(line(id: 'i1', productId: 'carton-prod', billed: 10000,
          factor: 12000, label: 'Carton'));
      await SqfliteProductRepository(db).update(await withPack('Piece', 10000), actorUserId: 'user-1');
      final before = await onHand();
      await repository.voidSale('sale-1', 'user-1', 'mistake');
      expect(await onHand(), before + 100000);
      final movements = await db.query('stock_movements', where: 'id LIKE ?', whereArgs: ['void-size:%']);
      expect(movements.single['quantity_milliunits'], 20000);
      expect(movements.single['kind'], 'ADJUSTMENT_OUT');
      final product = (await db.query('products', where: 'id = ?', whereArgs: ['carton-prod'])).single;
      expect(product['avg_cost_mm'], 1200000);
    });

    test('edit then void uses the current carton size once', () async {
      await save(line(id: 'i1', productId: 'carton-prod', billed: 10000,
          factor: 12000, label: 'Carton'));
      await SqfliteProductRepository(db).update(await withPack('Piece', 10000), actorUserId: 'user-1');
      final before = await onHand();
      await repository.editSale(const SaleEdit(saleId: 'sale-1', expectedRevision: 0, kind: 'ITEMS',
        newLines: [SaleEditLine(productId: 'carton-prod', unitIndex: 0, quantityMilliunits: 7000,
            unitPriceMinorUnits: 1200)], newPayments: SalePaymentSplit(cash: 8400, bank: 0, loan: 0)),
        userId: 'user-1');
      expect(await onHand(), before + 30000);
      final item = (await db.query('sale_items')).single;
      expect(item['unit_factor_milliunits'], 12000);
      await repository.voidSale('sale-1', 'user-1', 'mistake');
      expect(await onHand(), before + 100000);
    });

    test('edit after a carton size change costs returned stock at the new size',
        () async {
      await db.update('store_inventory', {'on_hand_milliunits': 120000},
          where: 'product_id = ?', whereArgs: ['carton-prod']);
      await db.update('products', {'avg_cost_mm': 1000000},
          where: 'id = ?', whereArgs: ['carton-prod']);
      await save(line(id: 'i1', productId: 'carton-prod', billed: 10000,
          factor: 12000, label: 'Carton'));
      await SqfliteProductRepository(db).update(await withPack('Piece', 10000), actorUserId: 'user-1');
      final before = await onHand();
      await repository.editSale(const SaleEdit(saleId: 'sale-1', expectedRevision: 0, kind: 'ITEMS',
        newLines: [SaleEditLine(productId: 'carton-prod', unitIndex: 0, quantityMilliunits: 7000,
            unitPriceMinorUnits: 1200)], newPayments: SalePaymentSplit(cash: 8400, bank: 0, loan: 0)),
        userId: 'user-1');
      expect(await onHand(), before + 30000);
      final product = (await db.query('products',
          where: 'id = ?', whereArgs: ['carton-prod'])).single;
      expect(product['avg_cost_mm'], 1200000);
      final movements = await db.query('stock_movements',
          where: "kind = 'ADJUSTMENT_IN' AND product_id = ?",
          whereArgs: ['carton-prod']);
      expect(movements, hasLength(1));
      expect(movements.single['unit_cost_mm'], 1200000);
      expect(movements.single['quantity_milliunits'], 30000);
    });

    test('cancel then void returns the current size without doubling stock', () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('pos_customers', {'id': 'customer', 'name': 'Customer', 'created_at': now});
      await save(line(id: 'i1', productId: 'carton-prod', billed: 10000,
          factor: 12000, label: 'Carton'), collectLater: true);
      await SqfliteProductRepository(db).update(await withPack('Piece', 10000), actorUserId: 'user-1');
      final before = await onHand();
      final pickups = SqflitePickupRepository(db);
      await pickups.cancelRemainder(saleId: 'sale-1', cancelMilliunits: {'i1': 24000},
          refundMethod: 'CASH', userId: 'user-1');
      expect(await onHand(), before + 20000);
      expect((await db.query('sale_pickups')).single['quantity_milliunits'], 24000);
      await repository.voidSale('sale-1', 'user-1', 'mistake');
      expect(await onHand(), before + 100000);
    });

    test('12 to 24 Piece per Carton keeps 100 Carton and doubles pieces',
        () async {
      await db.update(
        'store_inventory',
        {'reorder_milliunits': 24000, 'cloud_on_hand_milliunits': 1200000},
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      );
      await SqfliteProductRepository(db).update(
        await withPack('Piece', 24000),
        actorUserId: 'user-1',
      );
      expect((await load('carton-prod')).packUnits.single.factorMilliunits,
          24000);
      // 1,200 Piece (100 Carton of 12) -> 2,400 Piece (100 Carton of 24).
      expect(await onHand(), 2400000);
      final reorder = (await db.query(
        'store_inventory',
        columns: ['reorder_milliunits'],
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      )).single['reorder_milliunits'];
      expect(reorder, 48000, reason: '2 Carton threshold stays 2 Carton');

      // The change is one posted adjustment on the ledger, queued for sync.
      final moves = await db.query(
        'stock_movements',
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      );
      expect(moves, hasLength(1));
      expect(moves.single['kind'], 'ADJUSTMENT_IN');
      expect(moves.single['quantity_milliunits'], 1200000);
      expect(moves.single['created_by'], 'user-1');
      final op = (await db.query(
        'stock_operations',
        where: 'id = ?',
        whereArgs: [moves.single['operation_id']],
      )).single;
      expect(op['kind'], 'ADJUSTMENT');
      expect(op['status'], 'POSTED');
      expect(op['notes'], contains('Carton count kept'));
      final outbox = await db.query(
        'sync_outbox',
        where: 'entity_type = ? AND entity_id = ?',
        whereArgs: [SyncEntities.stockOperation, op['id']],
      );
      expect(outbox, hasLength(1));
      final payload = jsonDecode(outbox.single['payload'] as String) as Map;
      expect((payload['stock_movements'] as List).single['kind'],
          'ADJUSTMENT_IN');
      final inventoryQueued = await db.query(
        'sync_outbox',
        where: 'entity_type = ?',
        whereArgs: [SyncEntities.storeInventory],
      );
      // The adjustment above brings the other 1,200; here they would count twice.
      final row = (jsonDecode(inventoryQueued.single['payload'] as String)
          as Map)['store_inventory'] as Map;
      expect(row['on_hand_milliunits'], 1200000);
      expect(row['reorder_milliunits'], 48000);
    });

    test('a smaller carton scales pieces down, rounding half up', () async {
      await db.update(
        'store_inventory',
        {'on_hand_milliunits': 61000},
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      );
      // 61 Piece at 12/Carton = 5.0833 Carton -> at 6/Carton 30.5 Piece.
      await SqfliteProductRepository(db).update(
        await withPack('Piece', 6000),
        actorUserId: 'user-1',
      );
      expect(await onHand(), 30500);
      final move = (await db.query(
        'stock_movements',
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      )).single;
      expect(move['kind'], 'ADJUSTMENT_OUT');
      expect(move['quantity_milliunits'], 30500);
    });

    test('without an actor the shop owner is recorded', () async {
      await SqfliteProductRepository(db).update(await withPack('Piece', 6000));
      final move = (await db.query(
        'stock_movements',
        where: 'product_id = ?',
        whereArgs: ['carton-prod'],
      )).single;
      expect(move['created_by'], 'user-1');
    });

    test('relabelling a unit without changing its factor moves no stock',
        () async {
      await SqfliteProductRepository(db).update(await withPack('Pcs', 12000));
      expect((await load('carton-prod')).packUnits.single.unit, 'Pcs');
      expect(await onHand(), 1200000);
      expect(await db.query('stock_movements'), isEmpty);
    });

    test('a product with no stock changes factors without a movement',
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
      expect(await db.query('stock_movements'), isEmpty);
    });

    test('an open stocktake for the product blocks the change', () async {
      final now = DateTime.now().toIso8601String();
      await db.insert('stock_operations', {
        'id': 'st-1',
        'kind': 'STOCKTAKE',
        'status': 'DRAFT',
        'store_id': 'store-1',
        'created_by': 'user-1',
        'created_at': now,
      });
      await db.insert('stocktake_lines', {
        'operation_id': 'st-1',
        'product_id': 'carton-prod',
        'system_milliunits': 1200000,
        'counted_milliunits': 1200000,
      });
      await expectLater(
        SqfliteProductRepository(db).update(
          await withPack('Piece', 24000),
          actorUserId: 'user-1',
        ),
        throwsA(isA<StateError>()),
      );
      expect((await load('carton-prod')).packUnits.single.factorMilliunits,
          12000);
      expect(await onHand(), 1200000);
    });

    test('rescale math keeps the biggest-unit count', () {
      expect(SqfliteProductRepository.rescaleMilliunits(60000, 12000, 24000),
          120000);
      expect(SqfliteProductRepository.rescaleMilliunits(5000, 1000, 12000),
          60000);
      expect(SqfliteProductRepository.rescaleMilliunits(60000, 12000, 1000),
          5000);
      expect(SqfliteProductRepository.rescaleMilliunits(0, 12000, 24000), 0);
    });
  });
}
