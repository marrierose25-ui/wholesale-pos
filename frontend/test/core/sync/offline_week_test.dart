import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_store.dart';

/// A tablet works offline for a while and touches
/// every kind of record, with fakturs that are taken, returned, cancelled and
/// refunded before anything is sent. UPDATE_OFFLINE_WEEK=1 writes its outbox and
/// its final numbers for money_rules_test.sql, which replays them on an empty server.
void main() {
  test('an offline week ends with these numbers', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    await playOfflineWeek(db);
  });
}

/// The week itself, on an empty [db]. two_devices_local_test.dart plays it too
/// and sends it through the real server to a second device.
Future<void> playOfflineWeek(Database db, {bool closeDay = true}) async {
  const owner = 'owner-1';
  const seller = 'seller-1'; // pos, bulk_orders, bulk_orders_take, purchased
  const helper = 'helper-1'; // pickups, warehouse, bulk_orders_take
  int br(int birr) => birr * 100;

  final inventory = SqfliteInventoryRepository(db);
  final products = SqfliteProductRepository(db);
  final purchases = SqfliteDirectPurchaseRepository(db);
  final sales = SqfliteSaleRepository(db);
  final shifts = SqfliteShiftRepository(db);
  final bulk = SqfliteBulkOrderRepository(db);
  final workers = SqfliteWorkersPayRepository(db);
  final suppliers = SqfliteSupplierRepository(db);
  final orders = SqflitePurchaseOrderRepository(db);
  final stockOps = SqfliteStockOperationsRepository(db);
  final stamp = DateTime.now().toIso8601String();

  for (final (id, name, role, can) in [
    (owner, 'owner', 'OWNER', '[]'),
    (
      seller,
      'sara',
      'CASHIER',
      '["pos","bulk_orders","bulk_orders_take","inventory","purchased","picklist","salesman"]',
    ),
    (helper, 'abel', 'CASHIER', '["pickups","warehouse","bulk_orders_take"]'),
  ]) {
    await db.insert('users', {
      'id': id,
      'username': name,
      'password_hash': 'x',
      'salt': 'x',
      'role': role,
      'permissions': can,
      'is_active': 1,
      'created_at': stamp,
    });
  }
  await db.insert('devices', {
    'id': 'device-1',
    'name': 'PC',
    'platform': 'Windows',
  });

  // Shop, stores, items.
  await SqfliteShopProfileRepository(db).save(
    ShopProfile(
      name: 'Megazen',
      phone: '0912345678',
      banks: const ['CBE', 'Awash'],
      updatedAt: DateTime.now(),
    ),
    userId: owner,
  );
  await SqfliteUserRepository(
    db,
  ).createUser('0912345679', 'secret-99', 'CASHIER', permissions: ['pos']);
  await inventory.createStore('Main');
  await inventory.createStore('Second');
  final stores = await db.query('stores', orderBy: 'name');
  final main = stores.first['id'] as String;
  final second = stores.last['id'] as String;
  await inventory.setStorePosDirectDeductionAsOwner(
    main,
    true,
    userId: owner,
  );
  Product item(String id, int price, {int? discount, int workers = 0}) =>
      Product(
        id: id,
        name: id,
        code: id.toUpperCase(),
        unit: 'kuntal',
        category: 'Food',
        sellingPriceMinorUnits: br(price),
        boughtPriceMinorUnits: br(price) ~/ 2,
        discountPriceMinorUnits: discount == null ? null : br(discount),
        workersPriceMinorUnits: br(workers),
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
  await inventory.createProductWithStock(
    product: item('sugar', 1000, discount: 900, workers: 10),
    storeId: main,
    onHandMilliunits: 500000,
    reorderMilliunits: 0,
  );
  await inventory.createProductWithStock(
    product: item('rice', 500),
    storeId: main,
    onHandMilliunits: 100000,
    reorderMilliunits: 0,
  );
  final sugar = (await products.getById('sugar'))!;
  await products.update(
    sugar.copyWith(descriptionText: 'white', updatedAt: DateTime.now()),
    actorUserId: owner,
  );
  await SqfliteProductImageRepository(db).replaceImages(
    productId: 'sugar',
    images: [
      ProductImage(
        productId: 'sugar',
        imageId: 'img-1',
        sortOrder: 0,
        createdAt: stamp,
        imageData: 'iVBORw0KGgo=',
      ),
    ],
  );
  await stockOps.transfer(
    fromStoreId: main,
    toStoreId: second,
    productId: 'rice',
    quantityMilliunits: 10000,
    userId: owner,
  );

  // Buying: an order, a purchase that is edited, one that
  // waits for the owner's void.
  final supplier = await suppliers.createSupplier(
    name: 'Dangote',
    userId: owner,
  );
  final po = await orders.createOrder(
    supplierId: supplier.id,
    storeId: main,
    lines: [
      PurchaseOrderLineInput(
        productId: 'rice',
        orderedMilliunits: 20000,
        unitCostMinorUnits: br(260),
      ),
    ],
    userId: owner,
  );
  await orders.submitOrder(id: po.id, userId: owner);
  DirectPurchaseLineInput buy(int qty, int cost) => DirectPurchaseLineInput(
    productId: 'sugar',
    quantityMilliunits: qty * 1000,
    unitCostMinorUnits: br(cost),
  );
  final edited = await purchases.createPurchase(
    storeId: main,
    paymentMethod: 'CASH',
    userId: owner,
    lines: [buy(100, 600)],
  );
  await purchases.editPurchase(
    purchaseId: edited.id,
    lines: [buy(80, 620)],
    expectedEditCount: 0,
    userId: owner,
  );
  final doubted = await purchases.createPurchase(
    storeId: main,
    paymentMethod: 'CASH',
    userId: seller,
    lines: [buy(5, 600)],
  );
  await purchases.requestPurchaseVoid(
    doubted.id,
    reason: 'twice',
    userId: seller,
  );

  // Selling: an edited sale and a sale that waits for a void.
  await shifts.openShift(owner, 0);
  final shiftId = (await shifts.ensureActiveShift(owner)).id;
  await shifts.addCashMovement(
    shiftId,
    'DEPOSIT',
    br(60000 + 3030),
    'For what the two fakturs give back in cash',
    userId: owner,
  );
  Future<void> sell(String id, int qty) => sales.saveSale(
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: owner,
      deviceId: 'device-1',
      shiftId: shiftId,
      customerId: 'walk-in',
      subtotalMinorUnits: br(500 * qty),
      discountMinorUnits: 0,
      totalMinorUnits: br(500 * qty),
      amountPaidMinorUnits: br(500 * qty),
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'rice',
          stockStoreId: main,
          productNameSnapshot: 'rice',
          unitPriceSnapshotMinorUnits: br(500),
          quantityText: '$qty',
          billingQuantityMilliunits: qty * 1000,
          lineTotalMinorUnits: br(500 * qty),
          takeNowBillingMilliunits: qty * 1000,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-$id',
          saleId: id,
          method: 'CASH',
          amountMinorUnits: br(500 * qty),
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );
  await sell('w1', 4);
  await sales.editSale(
    SaleEdit(
      saleId: 'w1',
      expectedRevision: 0,
      kind: 'ITEMS',
      newLines: [
        SaleEditLine(
          productId: 'rice',
          unitIndex: 0,
          quantityMilliunits: 3000,
          unitPriceMinorUnits: br(500),
        ),
      ],
      newPayments: SalePaymentSplit(cash: br(1500), bank: 0, loan: 0),
    ),
    userId: owner,
  );
  await sell('w2', 2);
  // Taken home, with 200 paid on top into a bank.
  await sales.saveSale(
    Sale(
      id: 'w3',
      receiptNumber: 'REC-w3',
      cashierId: owner,
      deviceId: 'device-1',
      shiftId: shiftId,
      customerId: 'giveaway',
      paymentMethod: 'BANK',
      subtotalMinorUnits: br(200),
      discountMinorUnits: 0,
      totalMinorUnits: br(200),
      amountPaidMinorUnits: br(200),
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-w3',
          saleId: 'w3',
          productId: 'rice',
          stockStoreId: main,
          productNameSnapshot: 'rice',
          unitPriceSnapshotMinorUnits: br(200),
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: br(200),
          takeNowBillingMilliunits: 1000,
          notes: 'home',
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-w3',
          saleId: 'w3',
          method: 'BANK',
          bankName: 'CBE',
          amountMinorUnits: br(200),
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );
  await sales.requestVoid('w2', owner, 'wrong item');
  await SqflitePicklistRepository(db).createPicklist(
    Picklist(
      id: 'list-1',
      customerName: 'Berari',
      status: 'OPEN',
      createdBy: owner,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    ),
    [
      PicklistItem(
        id: 'list-1-a',
        picklistId: 'list-1',
        productName: 'rice',
        requestedQty: 2,
        takenQty: 1,
        updatedAt: DateTime.now(),
      ),
    ],
  );

  // Fakturs.
  await SqfliteCreditRepository(db).saveCustomer(
    PosCustomer(
      id: 'aymen',
      name: 'Aymen Tahir',
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    ),
  );
  final city = await bulk.saveCity(name: 'Jigjiga', userId: owner);
  await bulk.addBulkCustomer('aymen', cityId: city.id, userId: owner);
  Future<void> faktur(String id, int qty, String by, {int front = 0}) async {
    await Future<void>.delayed(const Duration(milliseconds: 15));
    final now = DateTime.now();
    await bulk.save(
      order: BulkOrder(
        id: id,
        customerId: 'aymen',
        storeId: main,
        createdBy: by,
        createdAt: now,
        updatedAt: now,
        frontBalance: br(front),
        lines: [
          BulkOrderLine(
            id: '$id-l',
            orderId: id,
            lineNo: 1,
            productId: 'sugar',
            productNameSnapshot: 'sugar',
            unitFactorMilliunits: 1000,
            quantityMilliunits: qty * 1000,
            listPriceMinorUnits: br(1000),
            unitPriceMinorUnits: br(1000),
            workersPriceMinorUnits: br(10),
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: by,
    );
  }

  Future<void> pay(String id, {int cash = 0, int bank = 0}) => bulk.payFaktur(
    orderId: id,
    cashMinor: br(cash),
    bankMinor: br(bank),
    bankName: 'CBE',
    full: false,
    userId: owner,
  );

  // A: paid by cash, everything taken, everything back, cancelled.
  await faktur('fa', 100, owner);
  await pay('fa', cash: 101000);
  await bulk.release('fa', userId: owner);
  await bulk.take(
    lineId: 'fa-l',
    quantityMilliunits: 100000,
    userId: seller,
  );
  await bulk.untake(
    lineId: 'fa-l',
    quantityMilliunits: 100000,
    userId: owner,
  );
  await bulk.cancelLines(
    orderId: 'fa',
    refundMethod: 'BOTH',
    refundCashMinor: br(60000),
    bankName: 'Awash',
    userId: owner,
  );
  // B: 100 taken, 20 back, those 20 cancelled, refunded by bank.
  await faktur('fb', 100, seller, front: 500);
  await pay('fb', cash: 50000, bank: 51500);
  await bulk.release('fb', userId: seller);
  await bulk.take(
    lineId: 'fb-l',
    quantityMilliunits: 100000,
    userId: seller,
  );
  await bulk.untake(
    lineId: 'fb-l',
    quantityMilliunits: 20000,
    userId: owner,
  );
  await bulk.cancelLines(
    orderId: 'fb',
    quantitiesMilliunits: {'fb-l': 20000},
    refundMethod: 'BANK',
    bankName: 'Awash',
    userId: owner,
  );
  await bulk.archive('fb', userId: seller);
  // C: 30 of 50 to ቀሪ እቃ; the pickups cashier cancels 4 by bank, gives 6.
  await faktur('fc', 50, seller);
  await pay('fc', bank: 50500);
  await bulk.release('fc', userId: seller);
  await bulk.take(lineId: 'fc-l', quantityMilliunits: 20000, userId: seller);
  await bulk.leaveForPickup(orderId: 'fc', userId: seller);
  await bulk.cancelLines(
    orderId: 'fc',
    quantitiesMilliunits: {'fc-l': 4000},
    refundMethod: 'BANK',
    bankName: 'Awash',
    userId: helper,
  );
  await bulk.take(lineId: 'fc-l', quantityMilliunits: 6000, userId: helper);
  // D: only created, by the seller.
  await faktur('fd', 10, seller);
  // E: everything given, half paid, and saved to history like that.
  await faktur('fe', 4, seller);
  await pay('fe', bank: 2000);
  await bulk.release('fe', userId: seller);
  await bulk.take(lineId: 'fe-l', quantityMilliunits: 4000, userId: seller);
  await bulk.archive('fe', userId: seller);
  // G: nothing marked as paid. The pickups cashier refunds 3 of ቀሪ እቃ in
  // cash; what is marked later counts in full.
  await faktur('fg', 10, seller);
  await bulk.release('fg', userId: seller);
  await bulk.take(lineId: 'fg-l', quantityMilliunits: 7000, userId: seller);
  await bulk.leaveForPickup(orderId: 'fg', userId: seller);
  await bulk.cancelLines(
    orderId: 'fg',
    quantitiesMilliunits: {'fg-l': 3000},
    refundMethod: 'CASH',
    userId: helper,
  );
  await pay('fg', cash: 1000);
  await workers.payWorkers(amountMinor: br(300), userId: owner);

  // Salesman: sold by the seller, released by the owner, given by the
  // helper, paid; a second sale is cancelled and a third comes back whole. It
  // changes no other number.
  final salesman = SqfliteSalesmanRepository(db);
  final load = await salesman.saveItem(
    name: 'Sosi',
    unit: 'carton',
    boughtPriceMinorUnits: br(900),
    sellingPriceMinorUnits: br(1000),
    quantityMilliunits: 400000,
    userId: owner,
  );
  await salesman.adjustItem(
    itemId: load,
    deltaMilliunits: -20000,
    reason: 'megazen',
    userId: owner,
  );
  Future<String> sellLoad(int qty) => salesman.saveSale(
    itemId: load,
    customerName: 'Omer',
    quantityMilliunits: qty * 1000,
    unitPriceMinorUnits: br(1000),
    userId: seller,
  );
  final sold = await sellLoad(50);
  await salesman.release(sold, userId: owner);
  await salesman.give(sold, userId: helper);
  await salesman.pay(
    sold,
    cashMinor: br(20000),
    bankMinor: br(30000),
    bankName: 'Awash',
    userId: owner,
  );
  await salesman.cancel(await sellLoad(10), userId: owner);
  final broken = await sellLoad(5);
  await salesman.release(broken, userId: owner);
  await salesman.give(broken, userId: helper);
  await salesman.returnGoods(
    broken,
    quantityMilliunits: 5000,
    reason: 'broken',
    userId: owner,
  );

  final now = DateTime.now();
  final register = await shifts.getRegisterDay(
    DateTime(now.year, now.month, now.day),
    userId: owner,
  );
  expect(register.drawerEnd, br(22200));
  expect(register.reconciles, isTrue);
  final day = await shifts.getShiftSummary(
    await shifts.ensureActiveShift(owner),
  );
  // No screen closes a shift any more; the server still accepts it.
  if (closeDay) {
    await shifts.closeShift(
      await shifts.ensureActiveShift(owner),
      day['expected_cash']!,
      userId: owner,
    );
  }

  // 1,500 + 1,000 sold (one sale edited from 2,000), 300 to the workers. The
  // edit is counted once, and faktur money not at all. Salesman: 20,000 cash.
  expect(day['expected_cash'], br(22200));
  // The tablet's own numbers.
  final balances = {
    for (final id in ['fa', 'fb', 'fc', 'fd', 'fe', 'fg'])
      id: (await bulk.get(id)).totals.balance,
  };
  expect(balances, {
    'fa': 0,
    'fb': 0,
    'fc': 0,
    'fd': br(10100),
    'fe': br(2040),
    'fg': br(6070),
  });
  final stock = {
    for (final r in await db.query('store_inventory'))
      '${r['product_id']}/${r['store_id'] == main ? 'Main' : 'Second'}':
          r['on_hand_milliunits'],
  };
  // sugar 500 + 80 + 5 bought, less 80 + 46 + 10 + 4 + 7 on fakturs.
  // rice 100 - 10 moved, less 3 + 2 sold and 1 taken home.
  expect(stock, {
    'sugar/Main': 438000,
    'rice/Main': 84000,
    'rice/Second': 10000,
  });
  // Every bank amount keeps the name of its bank.
  final banks = {
    for (final r in await db.rawQuery('''
      SELECT bank_name, SUM(amount) AS amount FROM (
        SELECT bank_name, amount_minor_units AS amount FROM sale_payments
        UNION ALL SELECT bank_name, amount_minor_units FROM salesman_payments
        UNION ALL SELECT bank_name, CASE kind WHEN 'REFUND' THEN -1 ELSE 1 END
          * amount_minor_units FROM bulk_order_payments)
      WHERE bank_name IS NOT NULL GROUP BY bank_name'''))
      r['bank_name'] as String: r['amount'] as int,
  };
  expect(banks, {
    'CBE': br(200 + 51500 + 50500 + 2000),
    'Awash': br(30000 - 20200 - 4040 - 41000),
  });
  final expected = {
    'balances': balances,
    'banks': banks,
    'stock': stock,
    'workers': await workers.balance(),
    'drawer': day['expected_cash']!,
    'avg_cost': {
      for (final r in await db.query('products')) r['id']: r['avg_cost_mm'],
    },
    'salesman': await () async {
      final book = await salesman.book(userId: owner);
      return {
        'left': book.all.leftMilliunits,
        'profit': book.all.profitMinor,
        'cash': book.received('CASH'),
        'bank': book.received('BANK'),
        'done': book.sales.where((s) => s.isDone).length,
      };
    }(),
  };
  expect(expected['salesman'], {
    'left': 330000,
    'profit': br(5000),
    'cash': br(20000),
    'bank': br(30000),
    'done': 2,
  });

  final entries = await SqfliteSyncOutboxRepository(db).pending();
  // Every kind of record this round's sync file handles. credit_repayment
  // and bulk_customer_price are no longer written by the app; sale_pickup is
  // in shop_day_reconcile_test.dart. No screen receives a purchase order.
  expect(entries.map((e) => e.entityType).toSet(), {
    SyncEntities.saleEdit,
    for (final t in SyncEntities.payloadKeys.keys)
      if (!{
        SyncEntities.creditRepayment,
        SyncEntities.bulkCustomerPrice,
        SyncEntities.salePickup,
        SyncEntities.purchaseReceipt,
        // In core/repositories/action_request_test.dart.
        SyncEntities.actionRequest,
        // In integration/busy_shop_local_test.dart.
        SyncEntities.cashVoid,
      }.contains(t))
        t,
  });
  if (Platform.environment['UPDATE_OFFLINE_WEEK'] == '1') {
    await File('../backend/supabase/tests/offline_week.json').writeAsString(
      const JsonEncoder.withIndent(' ').convert({
        'expected': expected,
        'entries': [
          for (final e in entries)
            {
              'type': e.entityType,
              'id': e.entityId,
              'op': e.operation,
              'actor': ActorGrantStore.actorIdOf(e) ?? owner,
              'payload': e.payload,
            },
        ],
      }),
    );
  }
}
