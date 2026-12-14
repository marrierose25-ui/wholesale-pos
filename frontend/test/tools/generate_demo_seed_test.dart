// Generates the client-demo seed backup (`docs/demo/demo_seed.json`).
//
// Run from `frontend/`:
//   flutter test test/tools/generate_demo_seed_test.dart
//
// Refresh the demo seed with UPDATE_DEMO_SEED=1 flutter test test/tools/generate_demo_seed_test.dart (do this whenever schemaVersion changes).
// PowerShell: $env:UPDATE_DEMO_SEED="1"; flutter test test/tools/generate_demo_seed_test.dart; Remove-Item Env:UPDATE_DEMO_SEED
// The script builds a throwaway SQLite database at schema version
// [LocalDatabase.schemaVersion] using the real repositories — so every stock
// movement, receipt projection, shift total and audit row is produced by the
// same code paths the app uses — then exports a plaintext JSON backup via the
// real [DataExporter] (credentials stripped, exactly the shape
// `DataImporter.importFromJson` accepts). Restoring it on a fresh demo
// install reproduces the whole dataset: owner + cashier logins, stores,
// products, stock, suppliers, purchase orders, receipts, direct purchases,
// stock operations, finance records, picklists, shifts and sales history.
//
// Demo credentials (the backup carries no password hashes; see
// DataExporter): the restoring owner keeps the password they typed during
// first-owner setup. The seeded cashier account is locked until the owner
// resets its password from the Users screen.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqlite_api.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'builds and validates the demo seed backup',
    timeout: const Timeout(Duration(minutes: 5)),
    () async {
      PathProviderPlatform.instance = _FakePathProvider(
        Directory.systemTemp.path,
      );
      final stamp = DateTime.now().millisecondsSinceEpoch;
      // Plain test runs write to a temp file so the suite never dirties the
      // tree; UPDATE_DEMO_SEED=1 is the explicit refresh path.
      final updateSeed = Platform.environment['UPDATE_DEMO_SEED'] == '1';
      final String outPath;
      if (updateSeed) {
        final docsDir = p.join(
          Directory.current.path,
          '..',
          'docs',
          'demo',
        );
        await Directory(docsDir).create(recursive: true);
        outPath = p.join(docsDir, 'demo_seed.json');
      } else {
        outPath = p.join(
          Directory.systemTemp.path,
          'wholesale_pos_demo_seed_$stamp.json',
        );
      }
      final dbPath = p.join(
        Directory.systemTemp.path,
        'wholesale_pos_demo_seed_$stamp.db',
      );

      final db = await LocalDatabase.openAt(dbPath);
      try {
        final ownerId = await _seed(db);
        // Export through the real exporter so the JSON is byte-for-byte the
        // shape the app's Settings → Data → Export/Restore produces.
        final exportedPath = await DataExporter.exportToJson(
          db,
          requestingUserId: ownerId,
        );
        await File(exportedPath).copy(outPath);

        // The file must be a valid importer-shaped backup.
        final decoded =
            (await File(outPath).readAsString());
        expect(decoded, isNotEmpty);
        expect(
          (await db.query('sales')).length,
          greaterThan(10),
        );
        expect(await db.query('purchase_orders'), isNotEmpty);
        expect(await db.query('direct_purchases'), isNotEmpty);
        expect(await db.query('finance_entries'), isNotEmpty);
        expect(await db.query('picklists'), isNotEmpty);

        // Round-trip: restore onto a fresh install whose owner id differs
        // from the seed's — exactly what a client device does. The
        // restoring owner's live credentials must land on the backup's
        // owner row so they can sign in as the seeded owner phone with the
        // password they just set.
        final restorePath = p.join(
          Directory.systemTemp.path,
          'wholesale_pos_demo_restore_$stamp.db',
        );
        final db2 = await LocalDatabase.openAt(restorePath);
        try {
          final owner2 = await SqfliteUserRepository(db2).createFirstOwner(
            '0703123456',
            'RestoreOwner2026!',
          );
          await DataImporter.importFromJson(
            db2,
            outPath,
            requestingUserId: owner2.id,
          );
          expect(
            (await db2.query('sales')).length,
            (await db.query('sales')).length,
          );
          expect(await db2.query('stock_movements'), isNotEmpty);
          final authed = await SqfliteUserRepository(db2).authenticate(
            '0912000001',
            'RestoreOwner2026!',
          );
          expect(authed, isNotNull);
          expect(authed!.role, 'OWNER');
        } finally {
          await db2.close();
          for (final suffix in const ['', '-journal', '-wal', '-shm']) {
            final f = File('$restorePath$suffix');
            if (await f.exists()) await f.delete();
          }
        }
      } finally {
        await db.close();
        for (final suffix in const ['', '-journal', '-wal', '-shm']) {
          final f = File('$dbPath$suffix');
          if (await f.exists()) await f.delete();
        }
      }
    },
  );
}

/// Builds the whole demo dataset through the real repositories and returns
/// the seeded owner id.
Future<String> _seed(Database db) async {
  final users = SqfliteUserRepository(db);
  final inventory = SqfliteInventoryRepository(db);
  final stockOps = SqfliteStockOperationsRepository(db);
  final suppliers = SqfliteSupplierRepository(db);
  final orders = SqflitePurchaseOrderRepository(db);
  final receipts = SqflitePurchaseReceiptRepository(db);
  final directPurchases = SqfliteDirectPurchaseRepository(db);
  final shifts = SqfliteShiftRepository(db);
  final sales = SqfliteSaleRepository(db);
  final finance = SqfliteFinanceRepository(db);
  final picklists = SqflitePicklistRepository(db);

  // --- Accounts -------------------------------------------------------------
  final owner = await users.createFirstOwner(
    '0912000001',
    'DemoOwner2026!',
  );
  // A locked cashier row so the owner can demonstrate feature ticks after
  // resetting its password from the Users screen.
  await users.createUser(
    '0900000002',
    'CashierPass123',
    'CASHIER',
    permissions: const ['pos', 'register', 'reports', 'history'],
  );
  // A second staff account with a narrower tick list.
  await users.createUser(
    '0900000003',
    'StockPass123',
    'CASHIER',
    permissions: const ['inventory', 'warehouse'],
  );

  // --- Stores ---------------------------------------------------------------
  await inventory.createStore('Main Store');
  await inventory.createStore('Branch Store');
  final storeRows = await db.query('stores', where: 'deleted_at IS NULL');
  final mainStore = storeRows.firstWhere(
    (r) => r['name'] == 'Main Store',
  )['id'] as String;
  final branchStore = storeRows.firstWhere(
    (r) => r['name'] == 'Branch Store',
  )['id'] as String;
  // Only Main Store is POS-direct-deduction eligible; Branch holds stock
  // that must be moved via stock operations first (the intended contrast).
  await inventory.setStorePosDirectDeductionAsOwner(
    mainStore,
    true,
    userId: owner.id,
  );

  // --- Products (catalogue + opening stock in Main Store) -------------------
  final now = DateTime.now();
  Future<Product> product(
    String name,
    String code,
    String unit,
    int sell,
    int buy,
    int stockMilli,
    String category, {
    String? description,
  }) async {
    await inventory.createProductWithStock(
      product: Product(
        id: _uuid.v4(),
        name: name,
        code: code,
        category: category,
        unit: unit,
        sellingPriceMinorUnits: sell,
        boughtPriceMinorUnits: buy,
        descriptionText: description,
        createdAt: now,
        updatedAt: now,
      ),
      storeId: mainStore,
      onHandMilliunits: stockMilli,
      reorderMilliunits: 10000,
    );
    final rows = await db.query(
      'products',
      columns: ['id'],
      where: 'code = ?',
      whereArgs: [code],
      limit: 1,
    );
    return Product(
      id: rows.first['id'] as String,
      name: name,
      code: code,
      category: category,
      unit: unit,
      sellingPriceMinorUnits: sell,
      boughtPriceMinorUnits: buy,
      descriptionText: description,
      createdAt: now,
      updatedAt: now,
    );
  }

  final rice = await product(
    'Rice 25kg Bag', 'RICE25', 'bag', 285000, 260000, 60000, 'Staples',
    description: 'Long-grain parboiled rice, 25kg woven bag.',
  );
  final beans = await product(
    'Beans 1kg Measure', 'BEANS1', 'measure', 180000, 150000, 80000,
    'Staples',
  );
  final oil = await product(
    'Cooking Oil 1L', 'OIL1L', 'bottle', 145000, 120000, 50000,
    'Household',
  );
  final sugar = await product(
    'Sugar 1kg', 'SUGAR1', 'kg', 95000, 80000, 60000, 'Staples',
  );
  final flour = await product(
    'Flour 2kg Pack', 'FLOUR2', 'pack', 110000, 90000, 40000, 'Staples',
  );
  final detergent = await product(
    'Detergent 900g', 'DETERG', 'pack', 75000, 60000, 30000, 'Household',
  );
  final soap = await product(
    'Bathing Soap', 'SOAP1', 'piece', 35000, 25000, 120000, 'Personal Care',
  );
  final pasta = await product(
    'Pasta 500g', 'PASTA5', 'pack', 42000, 33000, 100000, 'Staples',
  );
  final tea = await product(
    'Tea 250g', 'TEA250', 'pack', 85000, 70000, 25000, 'Staples',
  );
  final milk = await product(
    'Milk Powder 400g', 'MILK400', 'tin', 620000, 580000, 12000,
    'Dairy',
  );
  final bathGel = await product(
    'Bath Gel 500ml', 'GEL500', 'bottle', 280000, 240000, 15000,
    'Personal Care',
  );
  final tissue = await product(
    'Toilet Paper 4-roll', 'TP4', 'pack', 150000, 120000, 30000,
    'Household',
  );

  // One inactive product so the Inactive/Active toggle has something to show.
  await product(
    'Seasonal Biscuit 200g', 'BISC200', 'pack', 65000, 50000, 0,
    'Snacks',
  );
  await db.update(
    'products',
    {'is_active': 0},
    where: 'code = ?',
    whereArgs: ['BISC200'],
  );

  // A posted stock transfer so Branch Store has stock to move.
  await stockOps.transfer(
    fromStoreId: mainStore,
    toStoreId: branchStore,
    productId: rice.id,
    quantityMilliunits: 5000,
    reason: 'Opening branch stock',
    userId: owner.id,
  );
  await stockOps.transfer(
    fromStoreId: mainStore,
    toStoreId: branchStore,
    productId: soap.id,
    quantityMilliunits: 20000,
    reason: 'Opening branch stock',
    userId: owner.id,
  );
  // A small posted adjustment (damaged goods write-off).
  await stockOps.postAdjustment(
    storeId: mainStore,
    productId: detergent.id,
    deltaMilliunits: -1500,
    reason: 'Torn packs written off',
    userId: owner.id,
  );

  // --- Suppliers ------------------------------------------------------------
  final supA = await suppliers.createSupplier(
    name: 'Aba Resources Ltd',
    contactPerson: 'Chidi Okafor',
    phone: '08030001122',
    email: 'sales@abaresources.example',
    address: 'Lagos Island, Lagos',
    userId: owner.id,
  );
  final supB = await suppliers.createSupplier(
    name: 'Chowdeck Wholesale',
    contactPerson: 'Amaka Eze',
    phone: '08034445566',
    address: 'Onitsha Main Market, Anambra',
    userId: owner.id,
  );
  final supC = await suppliers.createSupplier(
    name: 'Nwagbo Trading Co',
    contactPerson: 'Emeka Nwagbo',
    phone: '08037778899',
    notes: 'Delivers twice weekly',
    userId: owner.id,
  );

  // --- Purchase orders ------------------------------------------------------
  // PO-A: partially received (demo of outstanding quantities).
  final poA = await orders.createOrder(
    supplierId: supA.id,
    storeId: mainStore,
    notes: 'Monthly staples restock',
    userId: owner.id,
    lines: [
      PurchaseOrderLineInput(
        productId: rice.id,
        orderedMilliunits: 40000,
        unitCostMinorUnits: 260000,
      ),
      PurchaseOrderLineInput(
        productId: beans.id,
        orderedMilliunits: 60000,
        unitCostMinorUnits: 150000,
      ),
    ],
  );
  final poASubmitted = await orders.submitOrder(id: poA.id, userId: owner.id);
  final riceLine = poASubmitted.lines.firstWhere((l) => l.productId == rice.id);
  final beansLine = poASubmitted.lines.firstWhere((l) => l.productId == beans.id);
  await receipts.postReceipt(
    orderId: poA.id,
    storeId: mainStore,
    notes: 'First drop — rice short shipped',
    userId: owner.id,
    lines: [
      ReceiptLineInput(orderLineId: riceLine.id, quantityMilliunits: 25000),
      ReceiptLineInput(orderLineId: beansLine.id, quantityMilliunits: 60000),
    ],
  );

  // PO-B: fully received.
  final poB = await orders.createOrder(
    supplierId: supB.id,
    storeId: mainStore,
    userId: owner.id,
    lines: [
      PurchaseOrderLineInput(
        productId: oil.id,
        orderedMilliunits: 30000,
        unitCostMinorUnits: 120000,
      ),
      PurchaseOrderLineInput(
        productId: sugar.id,
        orderedMilliunits: 40000,
        unitCostMinorUnits: 80000,
      ),
      PurchaseOrderLineInput(
        productId: detergent.id,
        orderedMilliunits: 20000,
        unitCostMinorUnits: 60000,
      ),
    ],
  );
  final poBSubmitted = await orders.submitOrder(id: poB.id, userId: owner.id);
  await receipts.postReceipt(
    orderId: poB.id,
    storeId: mainStore,
    userId: owner.id,
    lines: [
      for (final l in poBSubmitted.lines)
        ReceiptLineInput(
          orderLineId: l.id,
          quantityMilliunits: l.orderedMilliunits,
        ),
    ],
  );

  // PO-C: ordered, awaiting delivery.
  final poC = await orders.createOrder(
    supplierId: supC.id,
    storeId: mainStore,
    notes: 'Weekly dry-goods order',
    userId: owner.id,
    lines: [
      PurchaseOrderLineInput(
        productId: pasta.id,
        orderedMilliunits: 30000,
        unitCostMinorUnits: 33000,
      ),
      PurchaseOrderLineInput(
        productId: soap.id,
        orderedMilliunits: 100000,
        unitCostMinorUnits: 25000,
      ),
    ],
  );
  await orders.submitOrder(id: poC.id, userId: owner.id);

  // PO-D: draft for the client to submit/receive themselves.
  await orders.createOrder(
    supplierId: supA.id,
    storeId: branchStore,
    notes: 'Branch opening stock — review before submitting',
    userId: owner.id,
    lines: [
      PurchaseOrderLineInput(
        productId: rice.id,
        orderedMilliunits: 20000,
        unitCostMinorUnits: 260000,
      ),
      PurchaseOrderLineInput(
        productId: flour.id,
        orderedMilliunits: 15000,
        unitCostMinorUnits: 90000,
      ),
    ],
  );

  // --- Direct purchases (the New Purchase flow's data) ----------------------
  await directPurchases.createPurchase(
    storeId: mainStore,
    paymentMethod: 'CASH',
    notes: 'Emergency restock — cooking gas promotion',
    userId: owner.id,
    lines: [
      DirectPurchaseLineInput(
        productId: oil.id,
        quantityMilliunits: 20000,
        unitCostMinorUnits: 118000,
      ),
      DirectPurchaseLineInput(
        productId: tissue.id,
        quantityMilliunits: 15000,
        unitCostMinorUnits: 118000,
      ),
    ],
  );
  await directPurchases.createPurchase(
    storeId: mainStore,
    paymentMethod: 'BANK',
    notes: 'Supplier credit settlement — Nwagbo Trading',
    userId: owner.id,
    lines: [
      DirectPurchaseLineInput(
        productId: milk.id,
        quantityMilliunits: 6000,
        unitCostMinorUnits: 575000,
      ),
      DirectPurchaseLineInput(
        productId: tea.id,
        quantityMilliunits: 10000,
        unitCostMinorUnits: 69000,
      ),
    ],
  );

  // --- Stocktake (posted, small variance) ------------------------------------
  Future<int> onHand(String storeId, String productId) async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
      whereArgs: [storeId, productId],
      limit: 1,
    );
    return (rows.first['on_hand_milliunits'] as num).toInt();
  }

  final take = await stockOps.startStocktake(
    storeId: mainStore,
    notes: 'Monthly spot count — dry goods',
    userId: owner.id,
    countedMilliunits: {
      rice.id: await onHand(mainStore, rice.id) - 2000,
      beans.id: await onHand(mainStore, beans.id),
      sugar.id: await onHand(mainStore, sugar.id) + 1000,
    },
  );
  await stockOps.confirmStocktake(operationId: take.id, userId: owner.id);

  // --- Finance (people + entries across the demo week) -----------------------
  final personA = await finance.createCategory(
    ownerId: owner.id,
    name: 'Aba Resources Ltd',
  );
  final personB = await finance.createCategory(
    ownerId: owner.id,
    name: 'Transport - Daily Haulage',
  );
  final personC = await finance.createCategory(
    ownerId: owner.id,
    name: 'Shop Utilities',
  );
  Future<void> entry(
    String categoryId,
    String source,
    int amount,
    int daysAgo, {
    String? description,
    String? paymentMethod,
    bool complete = true,
  }) async {
    final e = await finance.addEntry(
      ownerId: owner.id,
      categoryId: categoryId,
      source: source,
      amountMinorUnits: amount,
      description: description,
      entryDate: DateTime.now().subtract(Duration(days: daysAgo)),
      paymentMethod: paymentMethod,
    );
    if (complete) {
      await finance.markCompleted(ownerId: owner.id, entryId: e.id);
    }
  }

  await entry(personA.id, 'GTBank Current', 1850000,
      6, description: 'PO-B settlement — detergent & sugar',
      paymentMethod: 'BANK');
  await entry(personB.id, 'Cash', 45000, 6,
      description: 'Lagos-Ibadan haulage, 2 trips');
  await entry(personC.id, 'Eko Electric', 120000, 5,
      description: 'Prepaid meter top-up');
  await entry(personB.id, 'Cash', 38000, 4,
      description: 'Branch store supply run');
  await entry(personC.id, 'GTBank Current', 25000, 3,
      description: 'Shop phone + data', paymentMethod: 'BANK');
  await entry(personA.id, 'Cash', 620000, 2,
      description: 'Partial payment — PO-A balance');
  // One pending entry so the finance screen shows both states.
  await entry(personB.id, 'Cash', 52000, 1,
      description: 'Pending — fuel for generator', complete: false);

  // --- Warehouse picklists ---------------------------------------------------
  await picklists.addCustomer(
    PicklistCustomer(
      id: _uuid.v4(),
      name: 'Mama Ngozi Provisions',
      phone: '08065554433',
      createdAt: now,
    ),
  );
  await picklists.addCustomer(
    PicklistCustomer(
      id: _uuid.v4(),
      name: 'Greenfield Stores',
      phone: '08097776655',
      createdAt: now,
    ),
  );
  Future<void> picklist(
    String customer,
    List<(String name, int qty, int? taken, int price)> rows,
    int daysAgo,
  ) async {
    final plId = _uuid.v4();
    final created = DateTime.now().subtract(Duration(days: daysAgo));
    await picklists.createPicklist(
      Picklist(
        id: plId,
        customerName: customer,
        status: Picklist.statusPending,
        createdBy: owner.id,
        createdAt: created,
        updatedAt: created,
      ),
      [
        for (var i = 0; i < rows.length; i++)
          PicklistItem(
            id: _uuid.v4(),
            picklistId: plId,
            productName: rows[i].$1,
            requestedQty: rows[i].$2,
            takenQty: rows[i].$3 ?? 0,
            unit: 'unit',
            unitPriceMinorUnits: rows[i].$4,
            lineTotalMinorUnits: rows[i].$4 * rows[i].$2,
            updatedAt: created,
          ),
      ],
    );
  }

  await picklist('Mama Ngozi Provisions', [
    ('Rice 25kg Bag', 4, 4, 285000),
    ('Cooking Oil 1L', 6, 6, 145000),
    ('Sugar 1kg', 8, 3, 95000),
  ], 2);
  await picklist('Greenfield Stores', [
    ('Detergent 900g', 10, 0, 75000),
    ('Bathing Soap', 20, 0, 35000),
    ('Toilet Paper 4-roll', 5, 0, 150000),
  ], 1);
  await picklist('Walk-in bulk order', [
    ('Flour 2kg Pack', 12, 12, 110000),
    ('Pasta 500g', 15, 15, 42000),
    ('Tea 250g', 6, 6, 85000),
  ], 0);

  // --- Register + sales ------------------------------------------------------
  final deviceId = await LocalDatabase.registerCurrentDevice(db);

  Future<void> sell({
    required String paymentMethod,
    required int paid,
    int discount = 0,
    String? customer,
    String? customerId,
    required List<({Product p, int qtyMilli, int? lineDiscount})> lines,
    DateTime? at,
  }) async {
    final saleId = _uuid.v4();
    final items = <SaleItem>[
      for (final l in lines)
        SaleItem(
          id: _uuid.v4(),
          saleId: saleId,
          productId: l.p.id,
          stockStoreId: mainStore,
          productNameSnapshot: l.p.name,
          unitPriceSnapshotMinorUnits: l.p.sellingPriceMinorUnits,
          quantityText: (l.qtyMilli / 1000)
              .toStringAsFixed(l.qtyMilli % 1000 == 0 ? 0 : 3),
          billingQuantityMilliunits: l.qtyMilli,
          lineDiscountMinorUnits: l.lineDiscount ?? 0,
          lineTotalMinorUnits:
              (l.p.sellingPriceMinorUnits * l.qtyMilli ~/ 1000) -
              (l.lineDiscount ?? 0),
        ),
    ];
    // saveSale requires subtotal == sum(line_total) exactly.
    final subtotal = items.fold<int>(0, (s, i) => s + i.lineTotalMinorUnits);
    final total = subtotal - discount;
    final receipt = await sales.nextReceiptNumber(userId: owner.id);
    await sales.saveSale(
      Sale(
        id: saleId,
        receiptNumber: receipt,
        cashierId: owner.id,
        deviceId: deviceId,
        shiftId: (await shifts.getActiveShift())!.id,
        customerName: customer,
        customerId: customerId,
        paymentMethod: paymentMethod,
        subtotalMinorUnits: subtotal,
        discountMinorUnits: discount,
        totalMinorUnits: total,
        amountPaidMinorUnits: paid,
        changeMinorUnits: paid - total,
        createdAt: at ?? DateTime.now(),
        items: items,
      ),
    );
  }

  // CR-06: a loan is money owed by a named customer, so the demo's credit
  // sale needs a real pos_customers row to point at.
  const loanCustomerId = 'demo-customer-chowdeck';
  await db.insert('pos_customers', {
    'id': loanCustomerId,
    'name': 'Chowdeck Wholesale (resale)',
    'created_at': DateTime.now().toIso8601String(),
  });

  // Six closed trading days so dashboard, reports and sales history show a
  // realistic week. Shifts themselves are stamped "now" (the repository owns
  // opened_at/closed_at); the sales carry the historical dates.
  for (var day = 6; day >= 1; day--) {
    await shifts.openShift(owner.id, 5000000); // ₦50,000 float
    final dayDate = DateTime.now().subtract(Duration(days: day));
    DateTime atHour(int h, [int m = 0]) =>
        DateTime(dayDate.year, dayDate.month, dayDate.day, h, m);

    await sell(
      paymentMethod: 'CASH',
      paid: 2000000,
      customer: 'Walk-in customer',
      at: atHour(10),
      lines: [
        (p: rice, qtyMilli: 2000, lineDiscount: null),
        (p: beans, qtyMilli: 5000, lineDiscount: null),
        (p: oil, qtyMilli: 3000, lineDiscount: null),
      ],
    );
    await sell(
      paymentMethod: 'CASH',
      paid: 1715000,
      discount: 50000,
      customer: 'Mama Ngozi Provisions',
      at: atHour(12, 30),
      lines: [
        (p: sugar, qtyMilli: 10000, lineDiscount: null),
        (p: flour, qtyMilli: 4000, lineDiscount: null),
        (p: detergent, qtyMilli: 5000, lineDiscount: null),
      ],
    );
    await sell(
      paymentMethod: 'BANK',
      paid: 770000,
      customer: 'Greenfield Stores',
      at: atHour(14),
      lines: [
        (p: pasta, qtyMilli: 10000, lineDiscount: null),
        (p: soap, qtyMilli: 10000, lineDiscount: null),
      ],
    );
    if (day.isEven) {
      await sell(
        paymentMethod: 'LOAN',
        paid: 1330000,
        customer: 'Chowdeck Wholesale (resale)',
        customerId: loanCustomerId,
        at: atHour(16),
        lines: [
          (p: rice, qtyMilli: 3000, lineDiscount: null),
          (p: sugar, qtyMilli: 5000, lineDiscount: null),
        ],
      );
    }
    final shift = (await shifts.getActiveShift())!;
    await shifts.addCashMovement(
      shift.id,
      'DEPOSIT',
      2000000,
      'Bank drop — excess cash',
      userId: owner.id,
    );
    await shifts.closeShift(shift, 4200000, userId: owner.id);
  }

  // Today: an OPEN shift with a few sales so the register demo is live.
  await shifts.openShift(owner.id, 5000000);
  await sell(
    paymentMethod: 'CASH',
    paid: 1500000,
    lines: [
      (p: oil, qtyMilli: 6000, lineDiscount: 50000),
      (p: beans, qtyMilli: 3000, lineDiscount: null),
    ],
  );
  await sell(
    paymentMethod: 'CASH',
    paid: 850000,
    customer: 'Phone order',
    lines: [
      (p: detergent, qtyMilli: 10000, lineDiscount: null),
    ],
  );
  await sell(
    paymentMethod: 'BANK',
    paid: 1900000,
    customer: 'Chowdeck Wholesale (resale)',
    lines: [
      (p: rice, qtyMilli: 5000, lineDiscount: null),
      (p: sugar, qtyMilli: 5000, lineDiscount: null),
    ],
  );
  await sell(
    paymentMethod: 'CASH',
    paid: 600000,
    customer: 'Walk-in',
    lines: [
      (p: soap, qtyMilli: 8000, lineDiscount: null),
      (p: tissue, qtyMilli: 2000, lineDiscount: null),
    ],
  );
  await sell(
    paymentMethod: 'BANK',
    paid: 840000,
    customer: 'Greenfield Stores',
    lines: [
      (p: bathGel, qtyMilli: 3000, lineDiscount: null),
    ],
  );

  // One voided sale so the demo shows a VOIDED receipt + stock restoration.
  final voidable = await sales.nextReceiptNumber(userId: owner.id);
  final voidSaleId = _uuid.v4();
  final voidShift = (await shifts.getActiveShift())!;
  await sales.saveSale(
    Sale(
      id: voidSaleId,
      receiptNumber: voidable,
      cashierId: owner.id,
      deviceId: deviceId,
      shiftId: voidShift.id,
      paymentMethod: 'CASH',
      subtotalMinorUnits: 105000,
      discountMinorUnits: 0,
      totalMinorUnits: 105000,
      amountPaidMinorUnits: 200000,
      changeMinorUnits: 95000,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: _uuid.v4(),
          saleId: voidSaleId,
          productId: soap.id,
          stockStoreId: mainStore,
          productNameSnapshot: soap.name,
          unitPriceSnapshotMinorUnits: soap.sellingPriceMinorUnits,
          quantityText: '3',
          billingQuantityMilliunits: 3000,
          lineTotalMinorUnits: 105000,
        ),
      ],
    ),
  );
  await sales.voidSale(voidSaleId, owner.id, 'Customer changed mind at pickup');

  await shifts.addCashMovement(
    voidShift.id,
    'EXPENSE',
    150000,
    'Ice and packaging for the day',
    userId: owner.id,
  );

  // The demo runs offline: drop the change-queue rows the seeding wrote so a
  // restored install starts with a clean outbox.
  await db.delete('sync_outbox');

  return owner.id;
}
