import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Every action of the table, through the repository method the screens call,
/// on a seeded shop: refused changes nothing at all, allowed goes through.
void main() {
  const me = 'dawit';
  late Database db;
  late _Shop shop;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    shop = _Shop(db);
    await shop.seed();
  });
  tearDown(() async {
    SyncOutbox.signedInUserId = null;
    await db.close();
  });

  Future<String> dump() async {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
    );
    return [
      for (final t in tables)
        '${t['name']}: ${await db.rawQuery('SELECT * FROM "${t['name']}"')}',
    ].join('\n');
  }

  Future<void> as(String key, String answer) async {
    await db.update(
      'users',
      {
        'permissions': jsonEncode([
          for (final pages in kRightPages.values) ...pages,
          'pos',
          'cost_profit',
          'warehouse',
          'rights:2',
          '$key:$answer',
          // Saying yes to a request also needs the action itself.
          if (key == 'approve_requests') 'sale_void:yes',
        ]),
      },
      where: 'id = ?',
      whereArgs: [me],
    );
    SyncOutbox.signedInUserId = me;
  }

  // (action, what it is, the call)
  final cases = <(String, String, Future<Object?> Function(_Shop))>[
    ('price_change', 'sell under the price', (s) => s.sell('n', price: 900)),
    ('sell_loan', 'sell on loan', (s) => s.sell('n', loan: true)),
    ('giveaway', 'give away', (s) => s.sell('n', giveaway: true)),
    (
      'customer_save',
      'change a customer',
      (s) => s.credit.saveCustomer(s.customer(name: 'Other')),
    ),
    (
      'customer_delete',
      'delete a customer',
      (s) => s.credit.deleteCustomer('c', actorUserId: me),
    ),
    ('sale_edit', 'raise a sale', (s) => s.editSale(6)),
    ('sale_lower', 'lower a sale', (s) => s.editSale(4)),
    ('sale_return', 'take goods back', (s) => s.editSale(4, kind: 'RETURN')),
    ('sale_void', 'void a sale', (s) => s.sales.voidSale('plain', me, 'why')),
    (
      'cash_in',
      'cash in',
      (s) => s.shifts.addCashMovement(s.shiftId, 'DEPOSIT', 100, 'x', userId: me),
    ),
    (
      'cash_out',
      'cash out',
      (s) =>
          s.shifts.addCashMovement(s.shiftId, 'WITHDRAWAL', 100, 'x', userId: me),
    ),
    (
      'cash_void',
      'void a cash movement',
      (s) => s.shifts.requestCashMovementVoid(s.movementId, 'why', userId: me),
    ),
    (
      'pay_workers',
      'pay workers',
      (s) => s.workers.payWorkers(amountMinor: 100, userId: me),
    ),
    ('faktur_release', 'release', (s) => s.bulk.release('open', userId: me)),
    ('faktur_archive', 'archive', (s) => s.bulk.archive('paid', userId: me)),
    (
      'faktur_edit_released',
      'edit a released faktur',
      (s) => s.faktur('out', qty: 3, userId: me),
    ),
    (
      'faktur_unrelease',
      'unrelease',
      (s) => s.bulk.unrelease('rel', userId: me),
    ),
    (
      'faktur_paid',
      'take a payment',
      (s) => s.bulk.payFaktur(
        orderId: 'open',
        cashMinor: 100,
        bankMinor: 0,
        full: false,
        userId: me,
      ),
    ),
    (
      'faktur_undo_paid',
      'undo a payment',
      (s) => s.bulk.undoPayment(s.fakturPaymentId, userId: me),
    ),
    (
      'faktur_cancel',
      'cancel goods',
      (s) => s.bulk.cancelLines(
        orderId: 'open',
        quantitiesMilliunits: {'open-l': 1000},
        userId: me,
      ),
    ),
    (
      'faktur_rest_moved',
      'move the rest',
      (s) => s.bulk.setRestMoved('open', true, userId: me),
    ),
    (
      'faktur_customers',
      'add a city',
      (s) => s.bulk.saveCity(name: 'Harar', userId: me),
    ),
    (
      'faktur_customers',
      'delete a city',
      (s) => s.bulk.deleteCity(s.emptyCityId, userId: me),
    ),
    (
      'faktur_customers',
      'add to the list',
      (s) => s.bulk.addBulkCustomer('d', cityId: s.cityId, userId: me),
    ),
    (
      'faktur_customers',
      'remove from the list',
      (s) => s.bulk.removeBulkCustomer('f', userId: me),
    ),
    (
      'faktur_customers',
      'move on the list',
      (s) => s.bulk.moveBulkCustomer('e', cityId: s.emptyCityId, userId: me),
    ),
    (
      'faktur_customers',
      'discount switch',
      (s) => s.bulk.setBulkCustomerDiscount('e', on: true, userId: me),
    ),
    (
      'salesman_items',
      'new salesman item',
      (s) => s.salesman.saveItem(
        name: 'Salt',
        unit: 'pc',
        boughtPriceMinorUnits: 1,
        sellingPriceMinorUnits: 2,
        quantityMilliunits: 1000,
        userId: me,
      ),
    ),
    (
      'salesman_items',
      'count a salesman item',
      (s) => s.salesman.adjustItem(
        itemId: s.itemId,
        deltaMilliunits: 1000,
        reason: 'count',
        userId: me,
      ),
    ),
    ('salesman_sell', 'sell', (s) => s.salesSale(userId: me)),
    (
      'salesman_sell',
      'release',
      (s) => s.salesman.release(s.newSaleId, userId: me),
    ),
    (
      'salesman_edit',
      'edit a sale',
      (s) => s.salesSale(saleId: s.newSaleId, userId: me),
    ),
    (
      'salesman_cancel',
      'cancel a sale',
      (s) => s.salesman.cancel(s.newSaleId, userId: me),
    ),
    (
      'salesman_paid',
      'take money',
      (s) => s.salesman.pay(s.givenSaleId, cashMinor: 1, bankMinor: 0, userId: me),
    ),
    (
      'salesman_undo',
      'take goods back',
      (s) => s.salesman.returnGoods(
        s.givenSaleId,
        quantityMilliunits: 1000,
        reason: 'back',
        userId: me,
      ),
    ),
    (
      'give_undo',
      'undo a salesman hand-over',
      (s) => s.salesman.undoGive(s.givenSaleId, userId: me),
    ),
    (
      'give_undo',
      'undo a pickup',
      (s) => s.pickups.undoPickup(
        saleId: 'later',
        saleItemId: 'item-later',
        quantityMilliunits: 1000,
        userId: me,
      ),
    ),
    (
      'give_undo',
      'undo a faktur take',
      (s) => s.bulk.untake(
        lineId: 'out-l',
        quantityMilliunits: 1000,
        userId: me,
      ),
    ),
    (
      'list_delete',
      'delete a list',
      (s) => s.lists.deletePicklist('pl'),
    ),
    (
      'list_delete',
      'delete a list line',
      (s) => s.lists.deletePicklistItem('pl', 'pl-i'),
    ),
    (
      'pickup_give',
      'give goods',
      (s) => s.pickups.recordPickup(
        saleId: 'later',
        quantitiesMilliunits: {'item-later': 1000},
        userId: me,
      ),
    ),
    (
      'pickup_send',
      'send to the warehouse',
      (s) => s.pickups.sendToWarehouse(
        saleId: 'later',
        quantitiesMilliunits: {'item-later': 1000},
        warehouseStoreId: 's4',
        userId: me,
      ),
    ),
    (
      'pickup_refund',
      'refund what was not taken',
      (s) => s.pickups.cancelRemainder(
        saleId: 'later',
        cancelMilliunits: {'item-later': 1000},
        refundMethod: 'CASH',
        refundCashMinor: 1000,
        userId: me,
      ),
    ),
    (
      'pickup_swap',
      'swap an item',
      (s) => s.pickups.swap(
        saleId: 'later',
        cancelMilliunits: {'item-later': 1000},
        newSale: s.saleOf('swap', price: 1000, later: true, qty: 1),
        userId: me,
      ),
    ),
    (
      'item_add',
      'add an item',
      (s) => s.inventory.createProductWithStock(
        product: s.product('new'),
        storeId: 's1',
        onHandMilliunits: 0,
        reorderMilliunits: 0,
      ),
    ),
    (
      'item_edit',
      'rename an item',
      (s) => s.products.update(s.product('p', name: 'Honey'), actorUserId: me),
    ),
    (
      'item_price',
      'change a price',
      (s) => s.products.update(s.product('p', price: 1100), actorUserId: me),
    ),
    ('item_delete', 'switch an item off', (s) => s.products.deactivate('p')),
    (
      'stock_raise',
      'raise stock',
      (s) => s.stock.postAdjustment(
        storeId: 's1',
        productId: 'p',
        deltaMilliunits: 1000,
        userId: me,
      ),
    ),
    (
      'stock_lower',
      'lower stock',
      (s) => s.stock.setOnHandTo(
        storeId: 's1',
        productId: 'p',
        newOnHandMilliunits: 1000,
        userId: me,
      ),
    ),
    (
      'stock_move',
      'move stock',
      (s) => s.stock.transfer(
        fromStoreId: 's1',
        toStoreId: 's2',
        productId: 'p',
        quantityMilliunits: 1000,
        userId: me,
      ),
    ),
    (
      'stocktake',
      'count stock',
      (s) => s.stock.startStocktake(
        storeId: 's1',
        countedMilliunits: {'p': 1000},
        userId: me,
      ),
    ),
    ('store_edit', 'new store', (s) => s.inventory.createStore('Third')),
    ('store_edit', 'rename store', (s) => s.inventory.renameStore('s2', 'Back')),
    ('store_edit', 'delete store', (s) => s.inventory.deleteStore('s3')),
    (
      'store_switches',
      'sells in POS',
      (s) => s.inventory.setStorePosDirectDeductionAsOwner('s2', true, userId: me),
    ),
    (
      'store_switches',
      'makes lists',
      (s) => s.inventory.setStoreAutoPicklistAsOwner('s2', true, userId: me),
    ),
    (
      'purchase_add',
      'add a purchase',
      (s) => s.purchase('new', qty: 1, userId: me),
    ),
    ('purchase_edit', 'raise a purchase', (s) => s.editPurchase(9)),
    ('purchase_lower', 'lower a purchase', (s) => s.editPurchase(2)),
    (
      'purchase_void',
      'void a purchase',
      (s) => s.purchases.voidPurchase('pu', reason: 'why', userId: me),
    ),
    (
      'shop_details',
      'shop name',
      (s) => s.profile.save(ShopProfile(name: 'New', updatedAt: s.now), userId: me),
    ),
    (
      'banks',
      'add a bank',
      (s) => s.profile.save(ShopProfile(banks: ['CBE'], updatedAt: s.now), userId: me),
    ),
    (
      'approve_requests',
      'approve a sale void',
      (s) async {
        if ((await db.query('void_requests')).isEmpty) {
          await s.sales.requestVoid('plain', 'owner', 'why');
        }
        return s.sales.approveVoidRequest(
          (await db.query('void_requests')).single['id'] as String,
          me,
        );
      },
    ),
    (
      'purchase_void',
      'ask to void a purchase',
      (s) => s.purchases.requestPurchaseVoid('pu', reason: 'why', userId: me),
    ),
    (
      'item_edit',
      'photos of an item',
      (s) => SqfliteProductImageRepository(
        db,
      ).replaceImages(productId: 'p', images: const []),
    ),
    (
      'refused_drop',
      'throw away a refused sale',
      (s) => SqfliteSyncOutboxRepository(db).discardQuarantined([], userId: me),
    ),
    (
      'approve_requests',
      'see requests to void',
      (s) => s.sales.getPendingVoidRequests(userId: me),
    ),
  ];

  // Ask: these record a request when called directly; all other direct calls
  // are refused and write nothing.
  bool isRequest(String key, String what) =>
      key == 'cash_void' || key == 'salesman_paid' || what.startsWith('ask');

  test('every action of the table is tested here or has a reason', () {
    expect(
      {
        for (final (key, _, _) in cases) key,
        ...kWarehouseTicks,
        'faktur_price', // its own test below: the price is not taken
        'customers', // the switch of a page, it writes nothing
        'conflicts', // no device repository: the server's job (Deno and SQL)
        'backup', // its own test below: saving a file needs a phone or PC
      },
      {for (final rule in kRightRules) rule.key},
    );
  });

  // No entry is as before: the tick of the page decides.
  for (final (key, what, call) in cases) {
    final rule = kRightRules.singleWhere((r) => r.key == key);
    test('$key: $what, with no entry is as before', () async {
      if (what == 'approve a sale void') {
        await shop.sales.requestVoid('plain', 'owner', 'why');
      }
      await as(key, 'none');
      final works =
          rule.today == Right.yes ||
          (rule.today == Right.ask && isRequest(key, what));
      if (works) {
        await call(shop);
      } else {
        final before = await dump();
        await expectLater(call(shop), throwsA(anything));
        expect(await dump(), before);
      }
    });
    if (!rule.canAsk) continue;
    test('$key: $what, with Ask', () async {
      await as(key, 'ask');
      if (isRequest(key, what)) {
        await call(shop);
        return;
      }
      final before = await dump();
      await expectLater(call(shop), throwsA(anything));
      expect(await dump(), before, reason: 'Ask writes nothing by itself');
    });
  }

  Future<void> ticks(List<String> list) async {
    await db.update(
      'users',
      {'permissions': jsonEncode(list)},
      where: 'id = ?',
      whereArgs: [me],
    );
    SyncOutbox.signedInUserId = me;
  }

  Picklist list() => Picklist(
    id: 'new-list',
    status: Picklist.statusPending,
    customerName: 'Hana',
    createdBy: me,
    createdAt: shop.now,
    updatedAt: shop.now,
  );
  PicklistItem item({int taken = 0, String list = 'new-list', String? id}) =>
      PicklistItem(
        id: id ?? '$list-i',
        picklistId: list,
        productName: 'Sugar',
        requestedQty: 1,
        takenQty: taken,
        updatedAt: shop.now,
      );

  for (final (key, what, call) in <(String, String, Future<Object?> Function())>[
    ('warehouse', 'make a list', () => shop.lists.createPicklist(list(), [item()])),
    (
      'warehouse_fill',
      'give from a list',
      () => shop.lists.updateItemQuantities('pl', [
        item(list: 'pl', id: 'pl-i', taken: 1),
      ], userId: me),
    ),
    (
      'bulk_orders_take',
      'give faktur goods',
      () => shop.bulk.take(lineId: 'rel-l', quantityMilliunits: 1000, userId: me),
    ),
    (
      'bulk_orders_take',
      'give salesman goods',
      () async {
        final sale = await db.query(
          'salesman_sales',
          where: 'id = ? AND released_at IS NULL',
          whereArgs: [shop.newSaleId],
        );
        if (sale.isNotEmpty) {
          await shop.salesman.release(shop.newSaleId, userId: 'owner');
        }
        return shop.salesman.give(shop.newSaleId, userId: me);
      },
    ),
  ]) {
    test('$key: $what needs the tick', () async {
      await ticks(['pos', 'rights:2']);
      final rows = await db.query('picklists');
      await expectLater(call(), throwsA(anything));
      expect(await db.query('picklists'), rows);
      expect(await db.query('bulk_order_takes'), hasLength(2));
      expect(await db.query('picklist_items', where: 'taken_qty > 0'), isEmpty);
      await ticks(['pos', key, 'rights:2']);
      await call();
    });
  }

  test('backup: only who may saves one', () async {
    await as('backup', 'no');
    await expectLater(
      DataExporter.exportToJson(db, requestingUserId: me),
      throwsA(
        predicate((e) => '$e'.contains('You may not do this: Save a backup.')),
      ),
    );
    await as('backup', 'yes');
    // Past the check it asks the device for a folder, which a test has not.
    await expectLater(
      DataExporter.exportToJson(db, requestingUserId: me),
      throwsA(predicate((e) => !'$e'.contains('You may not'))),
    );
  });

  test('faktur_price: a changed price is taken only from who may', () async {
    Future<Object?> price() async => (await db.query(
      'bulk_order_lines',
      where: 'id = ?',
      whereArgs: ['open-l'],
    )).single['unit_price_minor_units'];
    Future<void> save() async {
      final order = BulkOrder(
        id: 'open',
        customerId: 'e',
        storeId: 's1',
        createdBy: 'owner',
        createdAt: shop.now,
        updatedAt: shop.now,
        lines: [
          BulkOrderLine(
            id: 'open-l',
            orderId: 'open',
            lineNo: 1,
            productId: 'p',
            productNameSnapshot: 'Sugar',
            unitFactorMilliunits: 1000,
            quantityMilliunits: 4000,
            listPriceMinorUnits: 1000,
            unitPriceMinorUnits: 900,
            workersPriceMinorUnits: 100,
            createdAt: shop.now,
            updatedAt: shop.now,
          ),
        ],
      );
      await shop.bulk.save(order: order, userId: me);
    }

    await as('faktur_price', 'no');
    await save();
    expect(await price(), 1000);
    await as('faktur_price', 'yes');
    await save();
    expect(await price(), 900);
  });

  for (final (key, what, call) in cases) {
    final rule = kRightRules.singleWhere((r) => r.key == key);
    test('$key: $what', () async {
      if (what == 'approve a sale void') {
        await shop.sales.requestVoid('plain', 'owner', 'why');
      }
      await as(key, 'no');
      final before = await dump();
      await expectLater(
        call(shop),
        throwsA(
          predicate((e) => '$e'.contains('You may not do this: ${rule.label}.')),
        ),
      );
      expect(await dump(), before, reason: 'a refusal writes nothing');

      await as(key, 'yes');
      await call(shop);
    });
  }
}

class _Shop {
  _Shop(this.db)
    : sales = SqfliteSaleRepository(db),
      credit = SqfliteCreditRepository(db),
      bulk = SqfliteBulkOrderRepository(db),
      shifts = SqfliteShiftRepository(db),
      pickups = SqflitePickupRepository(db),
      workers = SqfliteWorkersPayRepository(db),
      salesman = SqfliteSalesmanRepository(db),
      lists = SqflitePicklistRepository(db),
      inventory = SqfliteInventoryRepository(db),
      products = SqfliteProductRepository(db),
      stock = SqfliteStockOperationsRepository(db),
      purchases = SqfliteDirectPurchaseRepository(db),
      profile = SqfliteShopProfileRepository(db);

  final Database db;
  final SqfliteSaleRepository sales;
  final SqfliteCreditRepository credit;
  final SqfliteBulkOrderRepository bulk;
  final SqfliteShiftRepository shifts;
  final SqflitePickupRepository pickups;
  final SqfliteWorkersPayRepository workers;
  final SqfliteSalesmanRepository salesman;
  final SqflitePicklistRepository lists;
  final SqfliteInventoryRepository inventory;
  final SqfliteProductRepository products;
  final SqfliteStockOperationsRepository stock;
  final SqfliteDirectPurchaseRepository purchases;
  final SqfliteShopProfileRepository profile;

  late String shiftId,
      movementId,
      cityId,
      emptyCityId,
      fakturPaymentId,
      itemId,
      newSaleId,
      givenSaleId;
  final now = DateTime.now();

  Product product(String id, {String name = 'Sugar', int price = 1000}) =>
      Product(
        id: id,
        name: id == 'new' ? 'New item' : name,
        code: id.toUpperCase(),
        unit: 'pc',
        sellingPriceMinorUnits: price,
        createdAt: now,
        updatedAt: now,
      );

  PosCustomer customer({String id = 'c', String name = 'Hana'}) =>
      PosCustomer(id: id, name: name, createdAt: now, updatedAt: now);

  Future<void> sell(
    String id, {
    int price = 1000,
    bool loan = false,
    bool giveaway = false,
    bool later = false,
    String cashier = 'dawit',
  }) => sales.saveSale(
    saleOf(
      id,
      price: price,
      loan: loan,
      giveaway: giveaway,
      later: later,
      cashier: cashier,
    ),
  );

  Sale saleOf(
    String id, {
    int price = 1000,
    int qty = 5,
    bool loan = false,
    bool giveaway = false,
    bool later = false,
    String cashier = 'dawit',
  }) {
    final each = giveaway ? 0 : price;
    final total = each * qty;
    return Sale(
        id: id,
        receiptNumber: 'R-$id',
        cashierId: cashier,
        deviceId: 'device-1',
        shiftId: shiftId,
        customerId: giveaway ? 'giveaway' : (loan ? 'c' : 'walk-in'),
        collectLater: later,
        paymentMethod: loan ? 'LOAN' : 'CASH',
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        amountPaidMinorUnits: total,
        changeMinorUnits: 0,
        createdAt: now,
        items: [
          SaleItem(
            id: 'item-$id',
            saleId: id,
            productId: 'p',
            stockStoreId: 's1',
            productNameSnapshot: 'Sugar',
            unitPriceSnapshotMinorUnits: each,
            quantityText: '$qty',
            billingQuantityMilliunits: qty * 1000,
            lineTotalMinorUnits: total,
            takeNowBillingMilliunits: later ? 0 : qty * 1000,
            notes: giveaway ? 'home' : null,
          ),
        ],
        payments: [
          if (total > 0)
            SalePayment(
              id: 'pay-$id',
              saleId: id,
              method: loan ? 'LOAN' : 'CASH',
              amountMinorUnits: total,
              createdAt: now,
            ),
        ],
      );
  }

  Future<void> editSale(int quantity, {String kind = 'ITEMS'}) => sales.editSale(
    SaleEdit(
      saleId: 'plain',
      expectedRevision: 0,
      newLines: [
        SaleEditLine(
          productId: 'p',
          unitIndex: 0,
          quantityMilliunits: quantity * 1000,
          unitPriceMinorUnits: 1000,
        ),
      ],
      newPayments: SalePaymentSplit(cash: quantity * 1000, bank: 0, loan: 0),
      kind: kind,
    ),
    userId: 'dawit',
  );

  Future<void> faktur(String id, {int qty = 2, String userId = 'owner'}) =>
      bulk.save(
        order: BulkOrder(
          id: id,
          customerId: 'e',
          storeId: 's1',
          createdBy: 'owner',
          createdAt: now,
          updatedAt: now,
          lines: [
            BulkOrderLine(
              id: '$id-l',
              orderId: id,
              lineNo: 1,
              productId: 'p',
              productNameSnapshot: 'Sugar',
              unitFactorMilliunits: 1000,
              quantityMilliunits: qty * 1000,
              listPriceMinorUnits: 1000,
              unitPriceMinorUnits: 1000,
              workersPriceMinorUnits: 100,
              createdAt: now,
              updatedAt: now,
            ),
          ],
        ),
        userId: userId,
      );

  Future<String> salesSale({String? saleId, required String userId}) =>
      salesman.saveSale(
        saleId: saleId,
        itemId: itemId,
        customerName: 'Abebe',
        quantityMilliunits: 2000,
        unitPriceMinorUnits: 10,
        userId: userId,
      );

  Future<void> purchase(String id, {int qty = 5, String userId = 'owner'}) =>
      purchases.createPurchase(
        purchaseId: id,
        storeId: 's1',
        paymentMethod: 'CASH',
        lines: [
          DirectPurchaseLineInput(
            productId: 'p',
            quantityMilliunits: qty * 1000,
            unitCostMinorUnits: 500,
          ),
        ],
        userId: userId,
      );

  Future<void> editPurchase(int qty) => purchases.editPurchase(
    purchaseId: 'pu',
    storeId: 's1',
    expectedEditCount: 0,
    lines: [
      DirectPurchaseLineInput(
        productId: 'p',
        quantityMilliunits: qty * 1000,
        unitCostMinorUnits: 500,
      ),
    ],
    userId: 'dawit',
  );

  Future<void> seed() async {
    final stamp = now.toIso8601String();
    for (final (id, role) in [('owner', 'OWNER'), ('dawit', 'CASHIER')]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'x',
        'role': role,
        'permissions': '[]',
        'created_at': stamp,
      });
    }
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    SyncOutbox.signedInUserId = 'owner';
    await shifts.openShift('owner', 0);
    shiftId = (await shifts.ensureActiveShift('owner')).id;
    for (final (id, direct) in [('s1', 1), ('s2', 0), ('s3', 0)]) {
      await db.insert('stores', {
        'id': id,
        'name': id,
        'pos_direct_deduction': direct,
        'created_at': stamp,
        'updated_at': stamp,
      });
    }
    await db.insert('stores', {
      'id': 's4',
      'name': 'Warehouse',
      'pos_direct_deduction': 1,
      'auto_picklist': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('products', {
      'id': 'p',
      'name': 'Sugar',
      'code': 'P',
      'unit': 'pc',
      'selling_price_minor_units': 1000,
      'avg_cost_mm': 500000,
      'is_active': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('store_inventory', {
      'id': 'si',
      'store_id': 's1',
      'product_id': 'p',
      'on_hand_milliunits': 1000000,
      'reorder_milliunits': 0,
      'created_at': stamp,
      'updated_at': stamp,
    });
    for (final id in ['c', 'd', 'e', 'f']) {
      await db.insert('pos_customers', {
        'id': id,
        'name': 'customer $id',
        'created_at': stamp,
        'updated_at': stamp,
      });
    }
    cityId = (await bulk.saveCity(name: 'Jigjiga', userId: 'owner')).id;
    emptyCityId = (await bulk.saveCity(name: 'Dire', userId: 'owner')).id;
    await bulk.addBulkCustomer('e', cityId: cityId, userId: 'owner');
    await bulk.addBulkCustomer('f', cityId: cityId, userId: 'owner');

    await sell('plain', cashier: 'owner');
    await sell('later', later: true, cashier: 'owner');
    await pickups.recordPickup(
      saleId: 'later',
      quantitiesMilliunits: {'item-later': 2000},
      userId: 'owner',
    );
    await shifts.addCashMovement(
      shiftId,
      'DEPOSIT',
      100000,
      'float',
      userId: 'owner',
    );
    movementId = (await db.query('cash_movements')).last['id'] as String;

    await faktur('open', qty: 4);
    await faktur('out');
    await bulk.release('out', userId: 'owner');
    await bulk.take(lineId: 'out-l', quantityMilliunits: 1000, userId: 'owner');
    await faktur('rel');
    await bulk.release('rel', userId: 'owner');
    await faktur('paid');
    await bulk.payFaktur(
      orderId: 'paid',
      cashMinor: 2200,
      bankMinor: 0,
      full: true,
      userId: 'owner',
    );
    await bulk.release('paid', userId: 'owner');
    await bulk.take(lineId: 'paid-l', quantityMilliunits: 2000, userId: 'owner');
    fakturPaymentId =
        (await db.query('bulk_order_payments')).last['id'] as String;

    itemId = await salesman.saveItem(
      name: 'Rice',
      unit: 'pc',
      boughtPriceMinorUnits: 5,
      sellingPriceMinorUnits: 10,
      quantityMilliunits: 100000,
      userId: 'owner',
    );
    newSaleId = await salesSale(userId: 'owner');
    givenSaleId = await salesSale(userId: 'owner');
    await salesman.release(givenSaleId, userId: 'owner');
    await salesman.give(givenSaleId, userId: 'owner');

    await db.insert('picklists', {
      'id': 'pl',
      'customer_name': 'Hana',
      'created_by': 'owner',
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('picklist_items', {
      'id': 'pl-i',
      'picklist_id': 'pl',
      'product_name': 'Sugar',
      'requested_qty': 1,
      'updated_at': stamp,
    });
    await purchase('pu');
    SyncOutbox.signedInUserId = null;
  }
}
