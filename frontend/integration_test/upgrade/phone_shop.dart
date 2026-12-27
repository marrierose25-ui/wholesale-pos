import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/catalog.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/main.dart' as app;

/// Three steps of the check that an update keeps everything (run.sh here and
/// the CI job `android-update`).
///
/// - `fill`: makes a shop with a week of work and writes down every row and
///   every number.
/// - `check`: installed over it, opens the same data and must find the same
///   rows and numbers.
/// - `sell`: sells without a pause until Android kills it. Each start first
///   checks that every sale it finds is whole.
///
/// The real app starts after `check`.
const step = String.fromEnvironment('STEP');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final dir = await getApplicationSupportDirectory();
  // Read by the script with adb logcat.
  void say(String words) => debugPrint('SHOP $words');
  try {
    final db = await openApplicationDatabase();
    if (step == 'sell') {
      await _sellForever(db, say);
      return;
    }
    final note = File('${dir.path}/shop.json');
    if (step == 'fill') {
      await _fillShop(db);
      await note.writeAsString(jsonEncode(await readShop(db)), flush: true);
      await db.close();
      say('FILLED');
      await app.main();
      return;
    }
    final lost = compareShops(
      jsonDecode(await note.readAsString()) as Map<String, dynamic>,
      jsonDecode(jsonEncode(await readShop(db))) as Map<String, dynamic>,
    );
    lost.forEach(say);
    say(lost.isEmpty ? 'KEPT' : 'FAILED');
    await db.close();
  } catch (e, s) {
    say('FAILED $e');
    debugPrint('$s');
    return;
  }
  await app.main();
}

/// Every table, and what the screens show.
Future<Map<String, Object?>> readShop(Database db) async {
  final now = DateTime.now();
  final day = await SqfliteShiftRepository(
    db,
  ).getRegisterDay(DateTime(now.year, now.month, now.day), userId: 'owner-1');
  return {
    'numbers': {
      'drawer': day.drawerEnd,
      'reconciles': day.reconciles,
      'cash sales': day.cashSales,
      'workers': await SqfliteWorkersPayRepository(db).balance(),
      'fakturs': {
        for (final o in await SqfliteBulkOrderRepository(db).list())
          o.id: o.totals.balance,
      },
    },
    for (final t in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' AND name <> 'android_metadata'",
    ))
      '${t['name']}': await db.query('${t['name']}', orderBy: 'rowid'),
  };
}

/// What [after] lost or changed. New tables, columns and rows are fine.
List<String> compareShops(
  Map<String, dynamic> before,
  Map<String, dynamic> after,
) {
  final lost = <String>[];
  for (final MapEntry(key: table, value: old) in before.entries) {
    // The app keeps no photos any more.
    if (table == 'product_images') continue;
    if (old is Map) {
      if (jsonEncode(old) != jsonEncode(after[table])) {
        lost.add('$table: $old is now ${after[table]}');
      }
      continue;
    }
    final now = [...(after[table] as List? ?? const [])];
    for (final row in old as List) {
      final i = now.indexWhere(
        (r) => (row as Map).entries.every((c) => (r as Map)[c.key] == c.value),
      );
      if (i < 0) {
        lost.add('$table: $row');
      } else {
        now.removeAt(i);
      }
    }
  }
  return lost;
}

Future<void> _sellForever(Database db, void Function(String) say) async {
  Future<int> count(String sql) async =>
      Sqflite.firstIntValue(await db.rawQuery(sql))!;
  final broken = <String, int>{
    'sales without goods': await count(
      'SELECT COUNT(*) FROM sales s WHERE NOT EXISTS '
      '(SELECT 1 FROM sale_items i WHERE i.sale_id = s.id)',
    ),
    'sales without payment': await count(
      'SELECT COUNT(*) FROM sales s WHERE NOT EXISTS '
      '(SELECT 1 FROM sale_payments p WHERE p.sale_id = s.id)',
    ),
    'sales not on the way to the cloud': await count(
      "SELECT COUNT(*) FROM sales s WHERE s.id LIKE 'kill-%' AND NOT EXISTS "
      '(SELECT 1 FROM sync_outbox o WHERE o.entity_id = s.id)',
    ),
    'wrong references': (await db.rawQuery('PRAGMA foreign_key_check')).length,
  };
  final whole = (await db.rawQuery('PRAGMA integrity_check'))
      .single
      .values
      .single;
  final sold = await count("SELECT COUNT(*) FROM sales WHERE id LIKE 'kill-%'");
  if (await LocalDatabase.getSetting(db, 'kill_test_start') == null) {
    await db.update(
      'store_inventory',
      {'on_hand_milliunits': 1000000000},
      where: "product_id = 'sugar'",
    );
  }
  final left = await count(
    'SELECT SUM(on_hand_milliunits) FROM store_inventory '
    "WHERE product_id = 'sugar'",
  );
  // Every sale is one bag.
  final first = await LocalDatabase.getSetting(db, 'kill_test_start');
  if (first == null) {
    await LocalDatabase.setSetting(db, 'kill_test_start', '$left');
  } else {
    broken['bags missing'] = int.parse(first) - sold * 1000 - left;
  }
  final wrong = {
    for (final e in broken.entries)
      if (e.value != 0) e.key: e.value,
  };
  say(
    wrong.isEmpty && whole == 'ok'
        ? 'WHOLE $sold'
        : 'FAILED after $sold sales: $wrong $whole',
  );
  final store =
      (await db.query(
            'store_inventory',
            where: "product_id = 'sugar'",
            orderBy: 'on_hand_milliunits DESC',
          )).first['store_id']
          as String;
  final shift = (await SqfliteShiftRepository(db).ensureActiveShift('owner-1'));
  for (var i = sold; ; i++) {
    await SqfliteSaleRepository(db)
        .saveSale(_oneBag('kill-$i', store: store, shiftId: shift.id));
  }
}

Sale _oneBag(String id, {required String store, required String shiftId}) =>
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: 'owner-1',
      deviceId: 'device-1',
      shiftId: shiftId,
      customerId: 'walk-in',
      subtotalMinorUnits: 100000,
      discountMinorUnits: 0,
      totalMinorUnits: 100000,
      amountPaidMinorUnits: 100000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'sugar',
          stockStoreId: store,
          productNameSnapshot: 'sugar',
          unitPriceSnapshotMinorUnits: 100000,
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 100000,
          takeNowBillingMilliunits: 1000,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-$id',
          saleId: id,
          method: 'CASH',
          amountMinorUnits: 100000,
          createdAt: DateTime.now(),
        ),
      ],
    );

/// A week of work with everything the app can do.
Future<void> _fillShop(Database db) async {
  const owner = 'owner-1';
  const seller = 'seller-1'; // pos, bulk_orders, bulk_orders_take, purchased
  const helper = 'helper-1'; // pickups, warehouse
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
      '["pos","bulk_orders","bulk_orders_take","inventory","purchased","picklist"]',
    ),
    (helper, 'abel', 'CASHIER', '["pickups","warehouse"]'),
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
      updatedAt: DateTime.now(),
    ),
    userId: owner,
  );
  await SqfliteUserRepository(db)
      .createUser('0912345679', 'secret-99', 'CASHIER', permissions: ['pos']);
  await inventory.createStore('Main');
  await inventory.createStore('Second');
  final stores = await db.query('stores', orderBy: 'name');
  final main = stores.first['id'] as String;
  final second = stores.last['id'] as String;
  await inventory.setStorePosDirectDeductionAsOwner(main, true, userId: owner);
  Product item(String id, int price, {int? discount, int workers = 0}) =>
      Product(
        id: id,
        name: id,
        code: id.toUpperCase(),
        unit: 'kuntal',
        category: 'Food',
        sellingPriceMinorUnits: br(price),
        boughtPriceMinorUnits: br(price) ~/ 2,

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
  await purchases.createPurchase(
    storeId: main,
    paymentMethod: 'CASH',
    userId: seller,
    lines: [buy(5, 600)],
  );

  // Selling: an edited sale and a sale that waits for a void.
  await shifts.openShift(owner, 0);
  final shiftId = (await shifts.ensureActiveShift(owner)).id;
  // The cash refund of faktur A leaves the drawer; the workers are paid later.
  await shifts.addCashMovement(
    shiftId,
    'DEPOSIT',
    br(101000),
    'for the refund',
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
  Future<void> faktur(String id, int qty, String by) async {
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
    full: false,
    userId: owner,
  );

  // A: paid by cash, everything taken, everything back, cancelled.
  await faktur('fa', 100, owner);
  await pay('fa', cash: 101000);
  await bulk.release('fa', userId: owner);
  await bulk.take(lineId: 'fa-l', quantityMilliunits: 100000, userId: seller);
  await bulk.untake(lineId: 'fa-l', quantityMilliunits: 100000, userId: owner);
  await bulk.cancelLines(orderId: 'fa', refundMethod: 'CASH', userId: owner);
  // B: 100 taken, 20 back, those 20 cancelled, refunded by bank.
  await faktur('fb', 100, seller);
  await pay('fb', cash: 50000, bank: 51000);
  await bulk.release('fb', userId: owner);
  await bulk.take(lineId: 'fb-l', quantityMilliunits: 100000, userId: seller);
  await bulk.untake(lineId: 'fb-l', quantityMilliunits: 20000, userId: owner);
  await bulk.cancelLines(
    orderId: 'fb',
    quantitiesMilliunits: {'fb-l': 20000},
    refundMethod: 'BANK',
    userId: owner,
  );
  // C: 30 of 50 to ቀሪ እቃ; the pickups cashier cancels 4 by bank, gives 6.
  await faktur('fc', 50, seller);
  await pay('fc', bank: 50500);
  await bulk.release('fc', userId: owner);
  await bulk.take(lineId: 'fc-l', quantityMilliunits: 20000, userId: seller);
  await bulk.leaveForPickup(orderId: 'fc', userId: seller);
  await bulk.cancelLines(
    orderId: 'fc',
    quantitiesMilliunits: {'fc-l': 4000},
    refundMethod: 'BANK',
    userId: owner,
  );
  await bulk.take(lineId: 'fc-l', quantityMilliunits: 6000, userId: seller);
  // D: only created, by the seller.
  await faktur('fd', 10, seller);
  await workers.payWorkers(amountMinor: br(300), userId: owner);
}
