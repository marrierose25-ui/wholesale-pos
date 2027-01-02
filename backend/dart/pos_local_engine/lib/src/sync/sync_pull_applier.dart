import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';

import '../repositories/sqflite_salesman_repository.dart';
import '../repositories/sqflite_sale_repository.dart';
import 'pending_owner_actions.dart';
import 'discard_refused.dart';
import 'stock_projection.dart';

/// Where a page stopped because a child row's parent has not landed yet.
///
/// [table] is the cloud table being pulled, [index] the position of the
/// first row that could not be applied, and [rowId] the orphan's id for
/// strike logging. The rows before [index] are committed; the puller saves
/// the cursor of the last applied row — never the page cursor — so the
/// orphan is retried instead of skipped past.
class SyncOrphanStop {
  final String table;
  final int index;
  final String? rowId;

  const SyncOrphanStop({required this.table, required this.index, this.rowId});
}

/// What one page of cloud changes actually did to the local database.
///
/// `skipped` counts rows the local schema refused — a receipt number this
/// device already issued, a second OPEN shift, a duplicate phone number. Those
/// are reported rather than thrown: one awkward historical row must never stop
/// the rest of the shop's history from arriving.
class SyncApplyReport {
  final int sales;
  final int saleItems;

  /// Payment allocation rows (`sale_payments`) pulled for mixed-payment
  /// sales. Counted with the sale children, not the ledger headers.
  final int salePayments;

  /// append-only collect-later rows (PICKUP/CANCEL) applied from cloud.
  final int salePickups;
  final int shifts;
  final int cashMovements;
  final int voidRequests;
  final int users;
  final int devices;

  /// Master data the shop keeps on every device: saved names and the
  /// owner's money tracker. Counted separately from the ledger because a
  /// re-applied edit is a normal steady state, not a new transaction.
  final int products;

  /// Warehouse Picklists (Digital Fulfillment). Counted separately from the
  /// ledger because, like master data, a re-applied edit is a normal steady
  /// state rather than a new transaction.
  final int picklists;
  final int picklistItems;

  /// Inventory foundation: stores and per-store stock records. Counted
  /// separately like the other mutable master data.
  final int stores;
  final int storeInventory;

  /// Applied cloud stock movements newly recorded on this device.
  final int stockMovements;

  /// Stock operations (adjustments/transfers/stocktakes) applied from the
  /// cloud, and the stocktake count lines that ride with them.
  final int stockOperations;
  final int stocktakeLines;

  /// Procurement entities applied from the cloud: suppliers, purchase
  /// orders and their lines, posted receipts and receipt lines, and direct
  /// purchases with their lines.
  final int suppliers;
  final int purchaseOrders;
  final int purchaseReceipts;
  final int directPurchases;

  /// Inventory conflict records synchronized from the cloud.
  final int inventoryConflicts;

  /// Physical on-hand reconciliation adjustments applied from the cloud.
  final int inventoryStockAdjustments;

  /// Product photos applied from the cloud (insert or replace). A cloud
  /// tombstone removes the local row and is not counted here.
  final int productImages;

  /// Product categories applied from the cloud. Mutable master data — a
  /// rename or archive rides the upsert channel like products and stores.
  final int productCategories;

  /// Customer credit applied from the cloud: the receivables directory
  /// (mutable) and the append-only repayment ledger.
  final int posCustomers;
  final int creditRepayments;

  /// bulk orders applied from the cloud: orders and lines upserted
  /// cloud-wins, takes and payments appended. Pulled takes never move
  /// local stock — that arrives through stock_movements.
  /// sale-edit ledger: the immutable revisions and the signed
  /// payment deltas pulled from the cloud.
  final int saleRevisions;
  final int bulkOrders;
  final int bulkCustomers;
  final int fakturCities;
  final int shopProfile;

  /// Rows of the Salesman tables.
  final int salesman;
  final int skipped;

  /// Set when a child row's parent has not landed: the page committed only
  /// the rows before it. Null when every row was handled.
  final SyncOrphanStop? orphanStop;

  const SyncApplyReport({
    this.sales = 0,
    this.saleItems = 0,
    this.salePayments = 0,
    this.salePickups = 0,
    this.shifts = 0,
    this.cashMovements = 0,
    this.voidRequests = 0,
    this.users = 0,
    this.devices = 0,
    this.products = 0,
    this.picklists = 0,
    this.picklistItems = 0,
    this.stores = 0,
    this.storeInventory = 0,
    this.stockMovements = 0,
    this.stockOperations = 0,
    this.stocktakeLines = 0,
    this.suppliers = 0,
    this.purchaseOrders = 0,
    this.purchaseReceipts = 0,
    this.directPurchases = 0,
    this.inventoryConflicts = 0,
    this.inventoryStockAdjustments = 0,
    this.productImages = 0,
    this.productCategories = 0,
    this.posCustomers = 0,
    this.creditRepayments = 0,
    this.bulkOrders = 0,
    this.bulkCustomers = 0,
    this.fakturCities = 0,
    this.saleRevisions = 0,
    this.shopProfile = 0,
    this.salesman = 0,
    this.skipped = 0,
    this.orphanStop,
  });

  static const SyncApplyReport empty = SyncApplyReport();

  int get inserted =>
      sales +
      saleItems +
      salePayments +
      salePickups +
      shifts +
      cashMovements +
      voidRequests +
      users +
      devices +
      products +
      picklists +
      picklistItems +
      stores +
      storeInventory +
      stockMovements +
      stockOperations +
      stocktakeLines +
      suppliers +
      purchaseOrders +
      purchaseReceipts +
      directPurchases +
      inventoryConflicts +
      inventoryStockAdjustments +
      productImages +
      productCategories +
      posCustomers +
      creditRepayments +
      bulkOrders +
      bulkCustomers +
      fakturCities +
      saleRevisions +
      salesman +
      shopProfile;

  SyncApplyReport operator +(SyncApplyReport other) => SyncApplyReport(
    sales: sales + other.sales,
    saleItems: saleItems + other.saleItems,
    salePayments: salePayments + other.salePayments,
    salePickups: salePickups + other.salePickups,
    shifts: shifts + other.shifts,
    cashMovements: cashMovements + other.cashMovements,
    voidRequests: voidRequests + other.voidRequests,
    users: users + other.users,
    devices: devices + other.devices,
    products: products + other.products,
    picklists: picklists + other.picklists,
    picklistItems: picklistItems + other.picklistItems,
    stores: stores + other.stores,
    storeInventory: storeInventory + other.storeInventory,
    stockMovements: stockMovements + other.stockMovements,
    stockOperations: stockOperations + other.stockOperations,
    stocktakeLines: stocktakeLines + other.stocktakeLines,
    suppliers: suppliers + other.suppliers,
    purchaseOrders: purchaseOrders + other.purchaseOrders,
    purchaseReceipts: purchaseReceipts + other.purchaseReceipts,
    directPurchases: directPurchases + other.directPurchases,
    inventoryConflicts: inventoryConflicts + other.inventoryConflicts,
    inventoryStockAdjustments:
        inventoryStockAdjustments + other.inventoryStockAdjustments,
    productImages: productImages + other.productImages,
    productCategories: productCategories + other.productCategories,
    posCustomers: posCustomers + other.posCustomers,
    creditRepayments: creditRepayments + other.creditRepayments,
    bulkOrders: bulkOrders + other.bulkOrders,
    bulkCustomers: bulkCustomers + other.bulkCustomers,
    fakturCities: fakturCities + other.fakturCities,
    saleRevisions: saleRevisions + other.saleRevisions,
    shopProfile: shopProfile + other.shopProfile,
    salesman: salesman + other.salesman,
    skipped: skipped + other.skipped,
  );

  bool get isEmpty => inserted == 0 && skipped == 0;

  @override
  String toString() =>
      'SyncApplyReport(sales: $sales, items: $saleItems, shifts: $shifts, '
      'cash: $cashMovements, voids: $voidRequests, users: $users, '
      'devices: $devices, products: $products, '
      'picklists: $picklists, picklistItems: $picklistItems, '
      'stores: $stores, storeInventory: $storeInventory, '
      'stockMovements: $stockMovements, inventoryConflicts: $inventoryConflicts, inventoryStockAdjustments: $inventoryStockAdjustments, productImages: $productImages, '
      'skipped: $skipped)';
}

/// Writes cloud rows into the local ledger so a device that signs in sees every
/// transaction of the shop, not just its own.
///
/// Rules, in order of importance:
///
///   * **A local row is never overwritten.** Pulling is additive: if the id is
///     already here, the local copy (which may carry a newer edit not yet
///     pushed) wins. The one exception is a sale's void state, which is decided
///     server-side by the owner — and even that is skipped while this device
///     still has an unacked outbox entry for the same sale.
///   * **Foreign keys are satisfied first.** `PRAGMA foreign_keys = ON` is set
///     on every connection, so the cashier, device and shift a sale points at
///     must exist before the sale is inserted. Hence the fixed order below, and
///     the pulled accounts / device rows that fill in the gaps.
///   * **Refusals are counted, never thrown.** A receipt number this till
///     already used, or a second OPEN shift, fails its unique index; the row is
///     skipped and the count surfaces in [SyncApplyReport.skipped].
///   * **Timestamps are re-localised.** The cloud returns `timestamptz`
///     (`…+00:00`); every local write stores `DateTime.now().toIso8601String()`
///     (local, no zone suffix) and date filters compare those strings, so a raw
///     UTC string would silently move an evening sale to the wrong day.
class SyncPullApplier {
  final Database db;

  /// First missing-parent stop of the current [apply] call. Child appliers
  /// set it through [_noteOrphan]; only the earliest table's stop is
  /// reported, which is the one a single-table pull page can contain.
  SyncOrphanStop? _orphanStop;

  /// Each person's password here when the page was asked for: see
  /// [passwordsNow].
  final Map<String, Object?>? passwordsBefore;

  SyncPullApplier(this.db, {this.passwordsBefore});

  static Future<Map<String, Object?>> passwordsNow(Database db) async => {
    for (final row in await db.query(
      'users',
      columns: const ['id', 'password_hash'],
    ))
      row['id'] as String: row['password_hash'],
  };

  /// Marker written into `users.password_hash` when the credential lives in the
  /// cloud pair instead. It is not a valid PBKDF2 string, so it can never match
  /// a typed password on its own: the account exists so foreign keys resolve
  /// and reports can name the cashier. Values are defined once, on
  /// [UserRepository], because the login path compares against them.
  static const String cloudAccountMarker = UserRepository.cloudAccountMarker;

  /// Placeholders used when a pulled row names a parent this device has never
  /// seen. `sales` is the only way a second till learns that another register
  /// (or a cashier created on it) exists, and its three foreign keys are NOT
  /// NULL, so an unresolved one does not merely look wrong — the whole sale is
  /// rejected by the trigger and silently disappears from this device's
  /// history. These ids are the smallest row that can satisfy them.
  static const String unknownUserId = 'cloud-unknown-user';
  static const String unknownShiftId = 'cloud-unknown-shift';
  static const String unknownDeviceId = 'cloud-unknown-device';

  /// Records the first row whose parent has not landed and stops that
  /// table's loop. The page still commits every row applied before it; the
  /// puller then saves the cursor of the last applied row instead of the
  /// page cursor, so this row is retried — never skipped past.
  void _noteOrphan(String table, int index, Map<String, dynamic> row) {
    _orphanStop ??= SyncOrphanStop(
      table: table,
      index: index,
      rowId: _orphanRowLabel(row),
    );
  }

  /// Identity of an orphan row for strike counting and logging. Single-key
  /// tables use `id`; the multi-key tables (product_images, stocktake_lines)
  /// have none, so their key columns stand in.
  static String? _orphanRowLabel(Map<String, dynamic> row) {
    final id = _str(row['id']);
    if (id != null && id.isNotEmpty) return id;
    final parts = <String>[
      for (final key in const [
        'product_id',
        'image_id',
        'operation_id',
        'sale_id',
        'picklist_id',
        'purchase_id',
        'store_id',
        'cloud_seq',
      ])
        if (row[key] != null) '$key=${row[key]}',
    ];
    return parts.isEmpty ? null : parts.join(',');
  }

  Future<SyncApplyReport> apply(SyncPullResult page) async {
    _orphanStop = null;
    var sales = 0,
        saleItems = 0,
        salePayments = 0,
        salePickups = 0,
        shifts = 0,
        cash = 0,
        voids = 0,
        users = 0,
        devices = 0,
        products = 0,
        picklists = 0,
        picklistItems = 0,
        stores = 0,
        storeInventory = 0,
        stockMovements = 0,
        stockOperations = 0,
        stocktakeLines = 0,
        suppliers = 0,
        purchaseOrders = 0,
        purchaseReceipts = 0,
        directPurchases = 0,
        inventoryConflicts = 0,
        inventoryStockAdjustments = 0,
        productImages = 0,
        productCategories = 0,
        posCustomers = 0,
        creditRepayments = 0,
        bulkOrders = 0,
        bulkCustomers = 0,
        fakturCities = 0,
        saleRevisions = 0,
        salesman = 0,
        shopProfile = 0,
        skipped = 0;

    await db.transaction((txn) async {
      await _rememberOnCloud(txn, page);
      users = await _applyUsers(txn, page.changes['users'] ?? const []);
      // Master data lands before anything that points at it: a pulled
      // collection names a person, and a person the owner created in the
      // browser has to exist here or the entry fails its foreign key.
      products = await _applyProducts(
        txn,
        page.changes['products'] ?? const [],
      );
      // Inventory: stores before their stock rows (the local FK on
      // `store_inventory.store_id` rejects an orphan), both after products
      // because a stock row also names a catalogue product.
      stores = await _applyStores(txn, page.changes['stores'] ?? const []);
      storeInventory = await _applyStoreInventory(
        txn,
        page.changes['store_inventory'] ?? const [],
        'store_inventory',
      );
      // Product photos land right after products: product_images foreign-keys
      // to products(id), and image bytes never ride the product row itself.
      productImages = await _applyProductImages(
        txn,
        page.changes['product_images'] ?? const [],
        'product_images',
      );
      // Categories land after products: a pulled product may already name a
      // category row this device has not seen yet, and the local FK-free
      // design means an orphan name is harmless — the row arrives on a later
      // tick with no foreign key to violate.
      productCategories = await _applyProductCategories(
        txn,
        page.changes['product_categories'] ?? const [],
      );
      // Credit directory lands before the repayment ledger that points at
      // it, and before sales so a pulled loan sale's customer_id resolves.
      posCustomers = await _applyPosCustomers(
        txn,
        page.changes['pos_customers'] ?? const [],
      );
      final repays = await _applyCreditRepayments(
        txn,
        page.changes['credit_repayments'] ?? const [],
        'credit_repayments',
      );
      creditRepayments = repays.$1;
      skipped += repays.$2;
      // Warehouse Picklists land here: independent of the ledger, but the
      // header must exist before its items point at it (the local FK on
      // `picklist_items.picklist_id` rejects an orphan).
      picklists = await _applyPicklists(
        txn,
        page.changes['picklists'] ?? const [],
      );
      picklistItems = await _applyPicklistItems(
        txn,
        page.changes['picklist_items'] ?? const [],
        'picklist_items',
      );
      devices = await _ensureDevices(txn, page.changes);
      shifts = await _applyShifts(txn, page.changes['shifts'] ?? const []);
      final applied = await _applySales(txn, page.changes['sales'] ?? const []);
      sales = applied.$1;
      skipped += applied.$2;
      final lines = await _applySaleItems(
        txn,
        page.changes['sale_items'] ?? const [],
        'sale_items',
      );
      saleItems = lines.$1;
      skipped += lines.$2;
      // Payment allocations land with the other sale children: the parent
      // sale must already be local or the row has nothing to attach to.
      final tenders = await _applySalePayments(
        txn,
        page.changes['sale_payments'] ?? const [],
        'sale_payments',
      );
      salePayments = tenders.$1;
      skipped += tenders.$2;
      // sale-edit ledger: immutable revisions and the signed payment
      // deltas land after the sale and its payments.
      saleRevisions += await _applySaleRevisions(
        txn,
        page.changes['sale_revisions'] ?? const [],
        page.changes['sale_payment_changes'] ?? const [],
      );
      final collected = await _applySalePickups(
        txn,
        page.changes['sale_pickups'] ?? const [],
        'sale_pickups',
      );
      salePickups = collected.$1;
      skipped += collected.$2;
      // Cities land before the customers that point at them.
      fakturCities += await _applyFakturCities(
        txn,
        page.changes['faktur_cities'] ?? const [],
      );
      // The bulk-order customer list and its price list land
      // before the orders that point at them (cloud-wins mutable rows).
      bulkCustomers += await _applyBulkCustomers(
        txn,
        page.changes['bulk_customers'] ?? const [],
      );
      // bulk orders land with the other sale children: orders and lines
      // upsert cloud-wins, takes and payments append. A pulled take never
      // moves local stock — the movements arrive through stock_movements.
      bulkOrders += await _applyBulkOrders(
        txn,
        page.changes['bulk_orders'] ?? const [],
      );
      bulkOrders += await _applyBulkOrderLines(
        txn,
        page.changes['bulk_order_lines'] ?? const [],
      );
      final takes = await _applyBulkOrderTakes(
        txn,
        page.changes['bulk_order_takes'] ?? const [],
        'bulk_order_takes',
      );
      bulkOrders += takes.$1;
      skipped += takes.$2;
      final payments = await _applyBulkOrderPayments(
        txn,
        page.changes['bulk_order_payments'] ?? const [],
        'bulk_order_payments',
      );
      bulkOrders += payments.$1;
      skipped += payments.$2;
      final cancels = await _applyBulkOrderCancels(
        txn,
        page.changes['bulk_order_cancels'] ?? const [],
      );
      bulkOrders += cancels.$1;
      skipped += cancels.$2;
      // shop profile: one mutable row, cloud-wins like bulk orders.
      shopProfile += await _applyShopProfile(
        txn,
        page.changes['shop_profile'] ?? const [],
      );
      for (final table in _salesmanEntities.keys) {
        salesman += await _applySalesman(txn, table, page.changes[table]);
      }
      // Stock operations land before their movements: a movement's
      // operation_id foreign-keys stock_operations, and a POSTED echo is
      // what tells this device its own queued op reached the cloud.
      stockOperations = await _applyStockOperations(
        txn,
        page.changes['stock_operations'] ?? const [],
      );
      stocktakeLines = await _applyStocktakeLines(
        txn,
        page.changes['stocktake_lines'] ?? const [],
        'stocktake_lines',
      );
      // Procurement parents before children: suppliers before orders,
      // orders before lines, receipts before receipt lines. All land before
      // stock_movements so a receipt's PURCHASE_RECEIPT movement always
      // finds its operation header and stock rows.
      suppliers = await _applySuppliers(
        txn,
        page.changes['suppliers'] ?? const [],
      );
      purchaseOrders = await _applyPurchaseOrders(
        txn,
        page.changes['purchase_orders'] ?? const [],
        page.changes['purchase_order_lines'] ?? const [],
      );
      purchaseReceipts = await _applyPurchaseReceipts(
        txn,
        page.changes['purchase_receipts'] ?? const [],
        page.changes['purchase_receipt_lines'] ?? const [],
      );
      // Direct purchases land with the other posted procurement documents,
      // before stock_movements so their PURCHASE_RECEIPT movements always
      // find their operation header and stock rows.
      directPurchases = await _applyDirectPurchases(
        txn,
        page.changes['direct_purchases'] ?? const [],
        page.changes['direct_purchase_lines'] ?? const [],
      );
      // Append-only purchase-edit revisions and workers' pay
      // entries land with their purchase/ledger rows, inserted by id — a
      // replay is a no-op, never an overwrite.
      await _applyPurchaseRevisions(
        txn,
        page.changes['purchase_revisions'] ?? const [],
      );
      for (final id in {
        for (final r in page.changes['direct_purchases'] ?? const [])
          _str(r['id']),
        for (final t in const ['direct_purchase_lines', 'purchase_revisions'])
          for (final r in page.changes[t] ?? const []) _str(r['purchase_id']),
      }) {
        if (id != null) await _linesOfLastEdit(txn, id);
      }
      await _applyWorkersPayEntries(
        txn,
        page.changes['workers_pay_entries'] ?? const [],
      );
      // Movements foreign-key their sale line. Applying them after sale_items
      // also guarantees an ordered restoration always sees its deduction.
      stockMovements = await _applyStockMovements(
        txn,
        page.changes['stock_movements'] ?? const [],
      );
      await _startProfitEarlier(
        txn,
        page.changes['sale_items'] ?? const [],
        page.changes['bulk_orders'] ?? const [],
      );
      inventoryConflicts = await _applyInventoryConflicts(
        txn,
        page.changes['inventory_sync_conflicts'] ?? const [],
        'inventory_sync_conflicts',
      );
      inventoryStockAdjustments = await _applyInventoryStockAdjustments(
        txn,
        page.changes['inventory_stock_adjustments'] ?? const [],
        'inventory_stock_adjustments',
      );
      cash = await _applyCashMovements(
        txn,
        page.changes['cash_movements'] ?? const [],
      );
      voids = await _applyVoidRequests(
        txn,
        page.changes['void_requests'] ?? const [],
        'void_requests',
      );
      await _applyActionRequests(
        txn,
        page.changes['action_requests'] ?? const [],
      );
    });

    // Conflicts are the only thing a caller can act on; keep them visible.
    // Discounting rows that are simply already present (the normal case after
    // the first sync) is why this is not counted per skipped insert.
    return SyncApplyReport(
      sales: sales,
      saleItems: saleItems,
      salePayments: salePayments,
      salePickups: salePickups,
      shifts: shifts,
      cashMovements: cash,
      voidRequests: voids,
      users: users,
      devices: devices,
      products: products,
      picklists: picklists,
      picklistItems: picklistItems,
      stores: stores,
      storeInventory: storeInventory,
      stockMovements: stockMovements,
      stockOperations: stockOperations,
      stocktakeLines: stocktakeLines,
      suppliers: suppliers,
      purchaseOrders: purchaseOrders,
      purchaseReceipts: purchaseReceipts,
      directPurchases: directPurchases,
      inventoryConflicts: inventoryConflicts,
      inventoryStockAdjustments: inventoryStockAdjustments,
      productImages: productImages,
      posCustomers: posCustomers,
      creditRepayments: creditRepayments,
      bulkOrders: bulkOrders,
      bulkCustomers: bulkCustomers,
      fakturCities: fakturCities,
      saleRevisions: saleRevisions,
      shopProfile: shopProfile,
      salesman: salesman,
      productCategories: productCategories,
      skipped: skipped,
      orphanStop: _orphanStop,
    );
  }

  /// Profit is shown from the day a device began to record costs. A device
  /// that joins the shop later gets the older goods with their costs, so its
  /// day moves back to theirs; else its profit page has no cost for them.
  Future<void> _startProfitEarlier(
    Transaction txn,
    List<Map<String, dynamic>> saleItems,
    List<Map<String, dynamic>> fakturs,
  ) async {
    final started = await txn.query(
      'settings',
      where: "key = 'profit_tracking_started_at'",
    );
    final before = started.isEmpty
        ? null
        : DateTime.tryParse('${started.first['value']}');
    if (before == null) return;
    var first = before;
    // A faktur has had its costs since the first one.
    for (final f in fakturs) {
      final at = DateTime.tryParse('${f['checked_at']}');
      if (at != null && at.isBefore(first)) first = at;
    }
    final sales = {
      for (final i in saleItems)
        if (i['unit_cost_mm'] != null) ?_str(i['sale_id']),
    }.toList();
    for (var i = 0; i < sales.length; i += 500) {
      final part = sales.skip(i).take(500).toList();
      final row = await txn.rawQuery(
        'SELECT MIN(created_at) AS at FROM sales '
        "WHERE id IN (${List.filled(part.length, '?').join(', ')})",
        part,
      );
      final at = DateTime.tryParse('${row.first['at']}');
      if (at != null && at.isBefore(first)) first = at;
    }
    if (!first.isBefore(before)) return;
    await txn.update('settings', {
      'value': first.toUtc().toIso8601String(),
    }, where: "key = 'profit_tracking_started_at'");
  }

  // ---------------------------------------------------------------------------
  // Reference rows (must land before anything that points at them).
  // ---------------------------------------------------------------------------

  Future<int> _applyUsers(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var created = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;

      // Login is verified offline, so a device that never created the account
      // can only sign it in if the credential travels with the identity. The
      // gateway releases this row to a device holding a VALID SIGNED LICENSE
      // for the same tenant — the same trust boundary the local database file
      // already sits behind — and the hash is still only usable after the same
      // offline brute-force an attacker who copied the SQLite file would face.
      //
      // `pos-api` hashes with its own iteration count and derives over the
      // decoded salt bytes, so the value cannot be written into the local
      // `password_hash`/`salt` pair (a different format, and one a password
      // reset on this PC would overwrite). It lands in the cloud pair instead,
      // which `UserRepository` also verifies.
      final hash = _str(row['pw_hash']);
      final salt = _str(row['pw_salt']);
      final hasCredential =
          hash != null && salt != null && hash.isNotEmpty && salt.isNotEmpty;
      final credential = hasCredential
          ? <String, Object?>{'cloud_pw_hash': hash, 'cloud_pw_salt': salt}
          : const <String, Object?>{};

      // The training account is ONE login whatever the row id says: the browser
      // seeds it server-side while this till seeds its own copy, so inserting a
      // second `demo` row would leave the owner's browser password unable to
      // open the demo here. Adopt the cloud credential onto the local demo.
      if (row['is_demo'] == true) {
        final demo = await _localDemo(txn, id);
        if (demo != null) {
          // Not `_safely` here. This is the one row on the page whose failure is
          // invisible and expensive: drop it and the owner's browser password
          // stops opening the demo on this till, with a sync that still reports
          // success. Try twice, then say so in the log with the row it was on.
          final values = <String, Object?>{
            ...credential,
            'is_demo': 1,
            // The ticks are the owner's training plan for this login, so
            // they follow the cloud even though the role cannot.
            'permissions': _permissionsJson(row['permissions']),
          };
          var landed = false;
          for (var attempt = 1; attempt <= 2 && !landed; attempt++) {
            try {
              await txn.update(
                'users',
                values,
                where: 'id = ?',
                whereArgs: [demo],
              );
              landed = true;
              if (attempt > 1) {
                AppLogger.info(
                  'Demo credential adopted on retry $attempt (local $demo).',
                );
              }
            } catch (error) {
              AppLogger.warn(
                'Demo credential for $demo failed on attempt $attempt/2: '
                '$error',
              );
            }
          }
          if (!landed) {
            AppLogger.error(
              'Demo credential for $demo (cloud $id) did not land: the '
              'browser password will not open the demo on this till.',
            );
          }
          continue;
        }
      }

      if (await _exists(txn, 'users', id)) {
        // A credential created, reset or rotated in the browser has to land or
        // the account can only sign in on the web.
        await _refreshUserState(txn, id, row, credential);
        continue;
      }

      var username = _str(row['username']) ?? '';
      // The login name IS the person: usernames are phone numbers and unique per
      // shop on both surfaces. A till registered the shop and the browser
      // registered it too, so the same human exists twice — once per surface,
      // under two ids. Inserting the cloud copy here would show the owner two
      // owner accounts on the Users screen and split the cashier's history.
      // Adopt it onto the account already here instead: the id stays this
      // device's own, and only what the cloud owns (the credential, the role,
      // the ticks, whether it may sign in at all) is refreshed onto it.
      if (username.isNotEmpty) {
        final twin = await _twinForUsername(txn, username);
        if (twin != null) {
          await _refreshUserState(txn, twin, row, credential);
          continue;
        }
      } else {
        username = 'user-$id';
      }

      final permissions = row['permissions'];

      created += await _insert(txn, 'users', {
        'id': id,
        'username': username,
        'password_hash': cloudAccountMarker,
        'salt': '',
        'cloud_pw_hash': hasCredential ? hash : null,
        'cloud_pw_salt': hasCredential ? salt : null,
        'role': _str(row['role']) ?? 'CASHIER',
        'is_active': row['active'] == false ? 0 : 1,
        // jsonb arrives as a decoded list; a text column arrives as the JSON
        // text itself. Both have to land as the local TEXT form.
        'permissions': _permissionsJson(permissions),
        'is_demo': row['is_demo'] == true ? 1 : 0,
        'deleted_at': _localIso(row['deleted_at']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
      });
    }
    return created;
  }

  /// Applies the parts of an account the cloud owns onto a row that is already
  /// here: the credential, the role, the feature ticks, whether it may sign in
  /// at all, and whether it was deleted.
  ///
  /// A till now uploads the accounts it created, so this is the merge half of
  /// that: an edit made in the browser (revoke, retick, reset password) has to
  /// reach every register, or a cashier switched off on the web could still sign
  /// in on a till that had already pulled them, forever.
  Future<void> _refreshUserState(
    Transaction txn,
    String id,
    Map<String, dynamic> row,
    Map<String, Object?> credential,
  ) async {
    // Changed on this device while the page was on its way: the page may still
    // carry the old password.
    final before = passwordsBefore;
    if (before != null && before.containsKey(id)) {
      final now = await txn.query(
        'users',
        columns: const ['password_hash'],
        where: 'id = ?',
        whereArgs: [id],
      );
      if (now.single['password_hash'] != before[id]) credential = const {};
    }
    final isDemo = row['is_demo'] == true;
    final role = _str(row['role']);
    final name = _str(row['username']);
    // The phone number they sign in with, unless another account here has it.
    final renamed =
        !isDemo &&
        name != null &&
        name.isNotEmpty &&
        await _twinForUsername(txn, name) == null;
    final values = <String, Object?>{
      ...credential,
      // A new password in the cloud ends the old one here too.
      if (!isDemo && await _newCredential(txn, id, credential)) ...{
        'password_hash': cloudAccountMarker,
        'salt': '',
      },
      if (renamed) 'username': name,
      // The training account keeps its role and can never be switched off;
      // everything else follows the cloud.
      if (!isDemo && role != null) 'role': role,
      if (!isDemo) 'is_active': row['active'] == false ? 0 : 1,
      if (!isDemo) 'deleted_at': _localIso(row['deleted_at']),
      'permissions': _permissionsJson(row['permissions']),
    };
    await _safely(txn, () async {
      await txn.update('users', values, where: 'id = ?', whereArgs: [id]);
    });
  }

  /// Whether [credential] is another password than the cloud one known here. An
  /// owner whose own change was refused (older versions queued it) keeps the
  /// local one: nobody could reset theirs if they forgot the one before.
  Future<bool> _newCredential(
    Transaction txn,
    String id,
    Map<String, Object?> credential,
  ) async {
    final hash = credential['cloud_pw_hash'];
    if (hash is! String || !_cloudHash.hasMatch(hash)) return false;
    final known = await txn.rawQuery(
      'SELECT 1 FROM users u WHERE u.id = ? AND (u.cloud_pw_hash = ? OR EXISTS '
      "(SELECT 1 FROM sync_outbox o WHERE o.entity_type = 'user' "
      "AND o.entity_id = u.id AND o.status = 'quarantined'))",
      [id, hash],
    );
    return known.isEmpty;
  }

  /// What `pos-api` stores for a password. Anything else signs nobody in.
  static final _cloudHash = RegExp(r'^\d{1,9}\$[A-Za-z0-9+/]+={0,2}$');

  /// jsonb arrives as a decoded list, a text column as the JSON text itself.
  static String _permissionsJson(Object? value) {
    if (value is String) return value.isEmpty ? '[]' : value;
    return jsonEncode(value is List ? value : const <String>[]);
  }

  /// The account this till already treats as the training login: the flagged
  /// row, else one that signs in as `demo`. [excludeId] is the incoming cloud
  /// row, which by definition is not the local one yet.
  Future<String?> _localDemo(Transaction txn, String excludeId) async {
    final rows = await txn.query(
      'users',
      columns: const ['id'],
      where:
          'deleted_at IS NULL AND (is_demo = 1 OR LOWER(username) = ?) '
          'AND id <> ?',
      whereArgs: ['demo', excludeId],
      orderBy: 'is_demo DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['id'] as String;
  }

  /// Another till's device id has to resolve for the sale's foreign key even
  /// though this PC knows nothing else about it.
  Future<int> _ensureDevices(
    Transaction txn,
    Map<String, List<Map<String, dynamic>>> changes,
  ) async {
    final ids = <String>{};
    for (final row in changes['sales'] ?? const <Map<String, dynamic>>[]) {
      final id = _str(row['device_id']);
      if (id != null && id.isNotEmpty) ids.add(id);
    }
    for (final row in changes['shifts'] ?? const <Map<String, dynamic>>[]) {
      final id = _str(row['device_id']);
      if (id != null && id.isNotEmpty) ids.add(id);
    }

    var created = 0;
    for (final id in ids) {
      if (await _exists(txn, 'devices', id)) continue;
      created += await _insert(txn, 'devices', {
        'id': id,
        'name': 'Device ${_short(id, 8)}',
        'platform': 'cloud',
        'license_key': null,
        'last_sync_at': null,
      });
    }
    return created;
  }

  /// The device a pulled sale names, created on demand. A sale's `device_id` is
  /// NOT NULL and references `devices`, so a register this PC has never talked
  /// to would otherwise cost the whole sale.
  Future<String> _ensureDevice(Transaction txn, Object? rawId) async {
    final id = _str(rawId) ?? unknownDeviceId;
    if (await _exists(txn, 'devices', id)) return id;
    await _insert(txn, 'devices', {
      'id': id,
      'name': id == unknownDeviceId
          ? 'Unknown register'
          : 'Device ${_short(id, 8)}',
      'platform': 'cloud',
      'license_key': null,
      'last_sync_at': null,
    });
    return id;
  }

  /// The cashier a pulled row names, created on demand. Accounts are uploaded
  /// now, but a sale recorded before this till ever saw the cashier still has to
  /// land here, and `sales.cashier_id` is a NOT NULL foreign key.
  ///
  /// The placeholder is inactive and soft-deleted on purpose: it resolves the
  /// foreign key and names the cashier in history, but it can never sign in and
  /// never shows up in the Users screen. It is replaced by the real row the
  /// moment the cloud ever publishes that id ([_refreshUserState] clears
  /// `deleted_at` and the flags).
  Future<String> _ensureUser(Transaction txn, Object? rawId) async {
    final id = _str(rawId) ?? unknownUserId;
    if (await _exists(txn, 'users', id)) return id;
    var username = id == unknownUserId
        ? 'cashier-unknown'
        : 'cashier-${_short(id, 8)}';
    if (await _twinForUsername(txn, username) != null) {
      username = '$username-${DateTime.now().microsecondsSinceEpoch}';
    }
    await _insert(txn, 'users', {
      'id': id,
      'username': username,
      'password_hash': cloudAccountMarker,
      'salt': '',
      'role': 'CASHIER',
      'is_active': 0,
      'permissions': '[]',
      'is_demo': 0,
      'deleted_at': _nowIso(),
      'created_at': _nowIso(),
    });
    return id;
  }

  /// The drawer a pulled row names. `sales.shift_id` and
  /// `cash_movements.shift_id` are NOT NULL foreign keys, and the cloud creates
  /// a shift on demand when it applies a push — so a sale can arrive one page
  /// before the shift it belongs to. A closed, zero-cash container is enough to
  /// keep the history: drawing cash is this register's own business.
  Future<String> _ensureShift(Transaction txn, Object? rawId) async {
    final id = _str(rawId) ?? unknownShiftId;
    if (await _exists(txn, 'shifts', id)) return id;
    await _insert(txn, 'shifts', {
      'id': id,
      'cashier_id': '',
      'opening_cash_minor_units': 0,
      'closing_cash_minor_units': null,
      'expected_cash_minor_units': null,
      'status': 'CLOSED',
      'opened_at': _nowIso(),
      'closed_at': _nowIso(),
    });
    return id;
  }

  // ---------------------------------------------------------------------------
  // Business rows.
  // ---------------------------------------------------------------------------

  Future<int> _applyShifts(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var created = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      if (await _exists(txn, 'shifts', id)) {
        await _refreshShiftState(txn, id, row);
        continue;
      }
      final values = <String, Object?>{
        'id': id,
        'cashier_id': await _ensureUser(txn, row['cashier_id']),
        'opening_cash_minor_units': _int(row['opening_cash_minor_units']),
        'closing_cash_minor_units': _nullableInt(
          row['closing_cash_minor_units'],
        ),
        'expected_cash_minor_units': _nullableInt(
          row['expected_cash_minor_units'],
        ),
        'status': _str(row['status']) ?? 'CLOSED',
        'opened_at': _localIso(row['opened_at']) ?? _nowIso(),
        'closed_at': _localIso(row['closed_at']),
      };
      _closeOut(values);
      if (values['status'] == 'OPEN') {
        // Fresh-install merge: a device that joined the shop starts with an
        // empty local OPEN shift while the real drawer lives in the cloud. The
        // `one_open_shift` index (and the insert trigger) allow exactly one OPEN
        // row, so the pulled cloud shift could not land alongside it. Keeping
        // the empty local shift open and the cloud shift closed left all pulled
        // sales on the closed row while the register read the empty open one —
        // a zero balance. Merge instead: move everything that referenced the
        // local shift onto the cloud shift, delete the empty local shift, then
        // insert the cloud shift as the one true OPEN drawer.
        final localOpen = await txn.query(
          'shifts',
          columns: const ['id'],
          where: "status = 'OPEN' AND id <> ?",
          whereArgs: [id],
          limit: 1,
        );
        if (localOpen.isNotEmpty) {
          final localId = localOpen.first['id'] as String;
          // Insert the cloud shift as CLOSED first so FK targets exist while
          // local OPEN is still present (the one_open_shift constraint allows
          // any number of CLOSED rows alongside the single OPEN row).
          final closedValues = Map<String, Object?>.from(values)
            ..['status'] = 'CLOSED';
          _closeOut(closedValues);
          await txn.insert('shifts', closedValues);
          // Pickups are append-only. Only the drawer's id changes here, so their
          // guard steps aside and comes back in the same transaction.
          final guards = await txn.query(
            'sqlite_master',
            columns: const ['name', 'sql'],
            where:
                "type = 'trigger' AND sql LIKE '%BEFORE UPDATE ON%' "
                "AND tbl_name IN ('sale_pickups', 'bulk_order_payments', 'bulk_order_cancels')",
          );
          for (final guard in guards) {
            await txn.execute('DROP TRIGGER ${guard['name']}');
          }
          for (final (table, column) in const [
            ('sales', 'shift_id'),
            ('sales', 'voided_shift_id'),
            ('cash_movements', 'shift_id'),
            ('credit_repayments', 'shift_id'),
            ('sale_pickups', 'shift_id'),
            ('sale_revisions', 'refund_shift_id'),
            ('bulk_order_payments', 'shift_id'),
            ('salesman_payments', 'shift_id'),
          ]) {
            await txn.update(
              table,
              {column: id},
              where: '$column = ?',
              whereArgs: [localId],
            );
          }
          for (final guard in guards) {
            await txn.execute(guard['sql'] as String);
          }
          await txn.delete('shifts', where: 'id = ?', whereArgs: [localId]);
          // Re-open the merged cloud shift; the trigger permits this because
          // no other OPEN shift remains.
          await txn.update(
            'shifts',
            {
              'status': 'OPEN',
              'closing_cash_minor_units': values['closing_cash_minor_units'],
              'expected_cash_minor_units': values['expected_cash_minor_units'],
              'closed_at': values['closed_at'],
            },
            where: 'id = ?',
            whereArgs: [id],
          );
          created++;
          continue;
        }
      }
      var inserted = await _insert(txn, 'shifts', values);
      if (inserted == 0 && values['status'] == 'OPEN') {
        // This register already has its OWN open drawer (the local trigger
        // allows exactly one). Another till's open shift still has to exist
        // here or every sale it recorded fails its foreign key, so it is kept
        // as a closed historical container. The local drawer state is the
        // register's own business; this row is only a parent for old sales.
        values['status'] = 'CLOSED';
        _closeOut(values);
        inserted = await _insert(txn, 'shifts', values);
      }
      created += inserted;
    }
    return created;
  }

  /// Makes a `CLOSED` row self-consistent before it is written.
  ///
  /// The cloud can send a shift that is closed but carries no closing count —
  /// a till that closed while its outbox row had no figure, or the OPEN-to-
  /// CLOSED fallback in [_applyShifts], which reuses a row that never had one.
  /// Every drawer report sums that column, so a null silently drops the whole
  /// session out of the totals: fall back to the expected figure, then zero.
  /// `closed_at` gets the same treatment, because a closed shift with no close
  /// time is missing from every date-ranged report.
  void _closeOut(Map<String, Object?> values) {
    if (values['status'] != 'CLOSED') return;
    values['closing_cash_minor_units'] ??=
        values['expected_cash_minor_units'] ?? 0;
    values['closed_at'] ??= _nowIso();
  }

  /// A drawer closed elsewhere has to close here too.
  ///
  /// The local `one_open_shift` index allows exactly one OPEN row for the whole
  /// database, so a shift this till pulled while it was OPEN and never learned
  /// was closed is not cosmetic — `ShiftRepository.openShift` refuses to start
  /// another drawer while it sits there, and the register is locked out of
  /// ringing up anything at all.
  ///
  /// One-way on purpose: only `CLOSED` is taken from the cloud, and only onto a
  /// row this device still has open, so a stale page can never reopen a drawer
  /// or rewrite the figures this register counted for its own session.
  Future<void> _refreshShiftState(
    Transaction txn,
    String id,
    Map<String, dynamic> row,
  ) async {
    if (_str(row['status']) != 'CLOSED') return;
    if (await _hasPending(txn, 'shift', id)) return;
    final closing = _nullableInt(row['closing_cash_minor_units']);
    final expected = _nullableInt(row['expected_cash_minor_units']);
    await _safely(txn, () async {
      await txn.update(
        'shifts',
        {
          'status': 'CLOSED',
          // Only take the cloud's figures when it actually sent them: this
          // register counted its own drawer, and a page whose closing count is
          // null must not wipe that count out of the day's totals.
          'closing_cash_minor_units': ?closing,
          'expected_cash_minor_units': ?expected,
          'closed_at': _localIso(row['closed_at']) ?? _nowIso(),
        },
        where: "id = ? AND status = 'OPEN'",
        whereArgs: [id],
      );
    });
  }

  /// True while this device still holds an unacked write for the entity, whose
  /// local copy is newer than anything the server can send back.
  Future<bool> _hasPending(
    Transaction txn,
    String entityType,
    String entityId,
  ) async {
    final pending = await txn.query(
      'sync_outbox',
      columns: const ['id'],
      where:
          'entity_type = ? AND entity_id = ? AND synced_at IS NULL '
          "AND COALESCE(status, '') <> 'quarantined'",
      whereArgs: [entityType, entityId],
      limit: 1,
    );
    return pending.isNotEmpty;
  }

  /// Returns `(inserted, skippedByLocalUniqueIndex)`.
  Future<(int, int)> _applySales(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var created = 0;
    var skipped = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;

      if (await _exists(txn, 'sales', id)) {
        // An edit refused here was taken back; the cloud knows what was paid.
        if (!await _hasPendingSaleEdit(txn, id)) {
          await txn.update(
            'sales',
            {
              'payment_method': ?_str(row['payment_method']),
              // The cloud corrects the day of a till whose clock was wrong.
              'created_at': ?_localIso(row['created_at']),
              for (final c in const [
                'subtotal_minor_units',
                'discount_minor_units',
                'total_minor_units',
                'amount_paid_minor_units',
                'change_minor_units',
              ])
                if (row[c] != null) c: _int(row[c]),
            },
            where: 'id = ? AND edit_count = ?',
            whereArgs: [id, _int(row['edit_count'])],
          );
          await txn.rawUpdate(
            'UPDATE sale_payments SET created_at = '
            '(SELECT created_at FROM sales WHERE id = sale_id) '
            'WHERE sale_id = ? AND substr(created_at, 1, 16) <> '
            '(SELECT substr(created_at, 1, 16) FROM sales WHERE id = sale_id)',
            [id],
          );
        }
        await _refreshVoidState(txn, id, row);
        continue;
      }

      // Order matters: `users` is never uploaded from a till, and the cloud
      // mints the shift when it applies a push, so either parent can be
      // unknown here. All three columns are NOT NULL foreign keys — resolving
      // them first is the difference between "the sale is on this device" and
      // the insert being refused and the sale vanishing without a trace.
      final cashierId = await _ensureUser(txn, row['cashier_id']);
      final shiftId = await _ensureShift(txn, row['shift_id']);
      final deviceId = await _ensureDevice(txn, row['device_id']);

      final inserted = await _insert(txn, 'sales', {
        'id': id,
        // Receipt numbers are allocated per till and are internal identifiers
        // (never shown in sales history), so two registers legitimately issue
        // the same one. The local column is UNIQUE, so the pulled copy is
        // namespaced instead of being dropped — losing the transaction would
        // defeat the whole point of the pull.
        'receipt_number': await _receiptFor(
          txn,
          _str(row['receipt_number']) ?? id,
          deviceId.isNotEmpty ? deviceId : id,
        ),
        'cashier_id': cashierId,
        'device_id': deviceId,
        'shift_id': shiftId,
        'customer_name': _str(row['customer_name']),
        // The server's `sales.customer_id` is the TENANT id; the debtor
        // is `credit_customer_id`. Copying customer_id here named the shop as
        // the debtor of every pulled loan sale.
        'customer_id': _str(row['credit_customer_id']),
        'payment_method': _str(row['payment_method']) ?? 'CASH',
        'subtotal_minor_units': _int(row['subtotal_minor_units']),
        'discount_minor_units': _int(row['discount_minor_units']),
        'total_minor_units': _int(row['total_minor_units']),
        'amount_paid_minor_units': _int(row['amount_paid_minor_units']),
        'change_minor_units': _int(row['change_minor_units']),
        'status': _str(row['status']) ?? 'COMPLETED',
        'void_reason': _str(row['void_reason']),
        'voided_at': _localIso(row['voided_at']),
        'voided_by': _str(row['voided_by']),
        'voided_shift_id': _str(row['voided_shift_id']),
        ..._refundColumns(row),
        // Finished-sale edit metadata rides with the pulled sale. The
        // lines, payments and totals themselves land through the pulled
        // sale_revisions rewrite below.
        'edited_at': _localIso(row['edited_at']),
        'edit_count': _int(row['edit_count']),
        'collect_later': row['collect_later'] == true ? 1 : 0,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        // It came from the cloud, so it is by definition already synced.
        'synced_at': _nowIso(),
      });
      if (inserted == 1) {
        created++;
      } else {
        skipped++;
      }
    }
    return (created, skipped);
  }

  /// The money given back, as `sales` and `sale_revisions` both hold it.
  static Map<String, Object?> _refundColumns(Map<String, dynamic> row) => {
    'refund_cash_minor_units': _int(row['refund_cash_minor_units']),
    'refund_bank_minor_units': _int(row['refund_bank_minor_units']),
    'refund_bank_name': _str(row['refund_bank_name']),
  };

  /// A void approved by the owner on another device must show as void here.
  /// Also when the sale itself still waits in the outbox: the cloud has it, only
  /// its answer was lost.
  ///
  /// One-way: only `VOIDED` is taken from the cloud. A sale is never un-voided
  /// server-side, so applying a stale `COMPLETED` page would put a voided sale
  /// back into this register's takings — the money would silently reappear.
  Future<void> _refreshVoidState(
    Transaction txn,
    String saleId,
    Map<String, dynamic> row,
  ) async {
    if (_str(row['status']) != 'VOIDED') return;

    await _safely(txn, () async {
      await txn.update(
        'sales',
        {
          'status': _str(row['status']) ?? 'COMPLETED',
          'void_reason': _str(row['void_reason']),
          'voided_at': _localIso(row['voided_at']),
          'voided_by': _str(row['voided_by']),
          'voided_shift_id': _str(row['voided_shift_id']),
          ..._refundColumns(row),
        },
        where: 'id = ?',
        whereArgs: [saleId],
      );
      // What this device thought came back with its own void. The cloud has
      // voided the sale and sends what really did.
      final guessed = await txn.query(
        'stock_movements',
        columns: ['id', 'store_id', 'product_id'],
        where: "sale_id = ? AND cloud_seq IS NULL AND status = 'PENDING' "
            "AND (kind = 'VOID_RESTORATION' OR id LIKE 'void-edit:%')",
        whereArgs: [saleId],
      );
      for (final m in guessed) {
        await txn.delete(
          'stock_movements',
          where: 'id = ?',
          whereArgs: [m['id']],
        );
        await _recomputeProjectedStock(
          txn,
          m['store_id'] as String,
          m['product_id'] as String,
        );
      }
    });
  }

  /// Returns `(inserted, skipped)`. A line whose sale is not here yet stops
  /// the page at that row — the puller saves the cursor of the last applied
  /// row, so the line is retried once its sale lands instead of being lost.
  Future<(int, int)> _applySaleItems(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var created = 0;
    var skipped = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final saleId = _str(row['sale_id']);
      if (await _exists(txn, 'sale_items', id)) {
        // The cloud names and costs a line that an edit added with its own
        // name and average, which know the work of every device.
        await txn.update(
          'sale_items',
          {
            'product_name_snapshot': ?_str(row['product_name_snapshot']),
            'unit_cost_mm': ?_nullableInt(row['unit_cost_mm']),
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        continue;
      }
      if (saleId == null) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'sales', saleId)) {
        _noteOrphan(table, i, row);
        break;
      }
      // A line an edit made here just took off, sent before the cloud knew.
      if (await _hasPendingSaleEdit(txn, saleId)) {
        _noteOrphan(table, i, row); // asked for again once the edit is through
        break;
      }
      created += await _insert(txn, 'sale_items', {
        'id': id,
        'sale_id': saleId,
        'product_id': _str(row['product_id']) ?? '',
        'stock_store_id': _str(row['stock_store_id']),
        'product_name_snapshot': _str(row['product_name_snapshot']) ?? '',
        'unit_price_snapshot_minor_units': _int(
          row['unit_price_snapshot_minor_units'],
        ),
        'quantity_text': _str(row['quantity_text']) ?? '1',
        'billing_quantity_milliunits': _nullableInt(
          row['billing_quantity_milliunits'],
        ),
        'unit_factor_milliunits': _nullableInt(row['unit_factor_milliunits']),
        'line_discount_minor_units': _int(row['line_discount_minor_units']),
        'line_total_minor_units': _int(row['line_total_minor_units']),
        'notes': _str(row['notes']),
        'unit_cost_mm': _nullableInt(row['unit_cost_mm']),
      });
    }
    return (created, skipped);
  }

  /// Payment allocation rows for mixed-payment sales. Same contract as
  /// [_applySaleItems]: additive only, skipped (never guessed) when the
  /// parent sale has not landed on this device yet.
  Future<(int, int)> _applySalePayments(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    if (rows.isEmpty) return (0, 0);
    var created = 0;
    var skipped = 0;
    final taken = <String, List<Map<String, dynamic>>>{};
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final saleId = _str(row['sale_id']);
      if (saleId == null) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'sales', saleId)) {
        _noteOrphan(table, i, row);
        break;
      }
      final known = await _exists(txn, 'sale_payments', id);
      if (await _hasPendingSaleEdit(txn, saleId)) {
        if (known) continue;
        _noteOrphan(table, i, row); // asked for again once the edit is through
        break;
      }
      (taken[saleId] ??= []).add(row);
      if (known) continue;
      created += await _insert(txn, 'sale_payments', {
        'id': id,
        'sale_id': saleId,
        'method': (_str(row['method']) ?? 'CASH').toUpperCase(),
        'amount_minor_units': _int(row['amount_minor_units']),
        'bank_name': _str(row['bank_name']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
      });
    }
    for (final MapEntry(key: saleId, value: rows) in taken.entries) {
      await _dropReplacedPayments(txn, saleId, rows);
    }
    return (created, skipped);
  }

  /// The cloud gives the payments of an edited sale ids of its own: its [rows]
  /// replace the ones kept here. A sale can have several banks and a page can
  /// end between them, so another bank only goes when the sale is overpaid.
  Future<void> _dropReplacedPayments(
    Transaction txn,
    String saleId,
    List<Map<String, dynamic>> rows,
  ) async {
    String method(Map<String, Object?> r) =>
        (_str(r['method']) ?? 'CASH').toUpperCase();
    final ids = {for (final r in rows) _str(r['id'])};
    final methods = {for (final r in rows) method(r)};
    final banks = {
      for (final r in rows) (method(r), _str(r['bank_name']) ?? ''),
    };
    final kept = await txn.query(
      'sale_payments',
      where: 'sale_id = ?',
      whereArgs: [saleId],
    );
    final total = _int(
      (await txn.query(
        'sales',
        columns: ['total_minor_units'],
        where: 'id = ?',
        whereArgs: [saleId],
      )).single['total_minor_units'],
    );
    final others = [
      for (final p in kept)
        if (!ids.contains(p['id']) && methods.contains(method(p))) p,
    ];
    bool sameBank(Map<String, Object?> p) =>
        banks.contains((method(p), _str(p['bank_name']) ?? ''));
    var paid = 0;
    for (final p in kept) {
      if (!others.contains(p) || !sameBank(p)) {
        paid += _int(p['amount_minor_units']);
      }
    }
    for (final p in others) {
      if (!sameBank(p) && paid <= total) continue;
      await txn.delete('sale_payments', where: 'id = ?', whereArgs: [p['id']]);
    }
  }

  /// collect-later ledger rows. Append-only and additive: an existing id
  /// is a replay and is ignored. Both parents (sale + sale_item) and the
  /// actor must already be local before a row is inserted.
  Future<(int, int)> _applySalePickups(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    if (rows.isEmpty) return (0, 0);
    var created = 0;
    var skipped = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      if (await _exists(txn, 'sale_pickups', id)) continue;
      final saleId = _str(row['sale_id']);
      final saleItemId = _str(row['sale_item_id']);
      final createdBy = _str(row['created_by']);
      final kind = (_str(row['kind']) ?? '').toUpperCase();
      if (saleId == null ||
          saleItemId == null ||
          createdBy == null ||
          (kind != 'PICKUP' && kind != 'UNDO_PICKUP' && kind != 'CANCEL')) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'sales', saleId) ||
          !await _exists(txn, 'sale_items', saleItemId) ||
          !await _exists(txn, 'users', createdBy)) {
        _noteOrphan(table, i, row);
        break;
      }
      created += await _insert(txn, 'sale_pickups', {
        'id': id,
        'sale_id': saleId,
        'sale_item_id': saleItemId,
        'kind': kind,
        'quantity_milliunits': _int(row['quantity_milliunits']),
        'refund_minor_units': _int(row['refund_minor_units']),
        'refund_method': _str(row['refund_method']),
        'bank_name': _str(row['bank_name']),
        'shift_id': _str(row['shift_id']),
        'created_by': createdBy,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'note': _str(row['note']),
      });
    }
    return (created, skipped);
  }

  /// shop profile: one mutable row, cloud-wins, gated by pending outbox
  /// so an un-acked local edit is never clobbered.
  Future<int> _applyShopProfile(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    var count = 0;
    for (final row in rows) {
      final values = <String, Object?>{
        'id': 'shop',
        'name': _str(row['name']),
        'phone': _str(row['phone']),
        'address': _str(row['address']),
        'tin': _str(row['tin']),
        'footer_note': _str(row['footer_note']),
        'logo_base64': _str(row['logo_base64']),
        'banks': _str(row['banks']),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'updated_by': _str(row['updated_by']),
      };
      if (!await _exists(txn, 'shop_profile', 'shop')) {
        count += await _insert(txn, 'shop_profile', values);
        continue;
      }
      if (await _hasPending(txn, 'shop_profile', 'shop')) continue;
      await _safely(txn, () async {
        await txn.update('shop_profile', values, where: "id = 'shop'");
      });
      count++;
    }
    return count;
  }

  /// Faktur cities, cloud-wins mutable rows guarded by a
  /// pending outbox entry.
  Future<int> _applyFakturCities(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      final name = _str(row['name']);
      final createdBy = _str(row['created_by']);
      if (id == null || id.isEmpty || name == null || createdBy == null) {
        continue;
      }
      final values = <String, Object?>{
        'id': id,
        'name': name,
        'created_by': createdBy,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'deleted_at': _localIso(row['deleted_at']),
      };
      if (await _hasPending(txn, 'faktur_city', id)) continue;
      if (!await _exists(txn, 'faktur_cities', id)) {
        await _safely(txn, () async {
          await txn.insert('faktur_cities', values);
        });
        count++;
        continue;
      }
      await _safely(txn, () async {
        await txn.update(
          'faktur_cities',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  /// Salesman tables, parents first, with the outbox entity of each.
  static const _salesmanEntities = {
    'salesman_items': SyncEntities.salesmanItem,
    'salesman_item_costs': SyncEntities.salesmanItemCost,
    'salesman_customers': SyncEntities.salesmanCustomer,
    'salesman_sales': SyncEntities.salesmanSale,
    'salesman_payments': SyncEntities.salesmanPayment,
    'salesman_returns': SyncEntities.salesmanReturn,
    'salesman_adjustments': SyncEntities.salesmanAdjustment,
  };

  /// The server's copy wins unless this device still has a change of the row
  /// to send, or holds a newer one. The S-number and the batch name are given
  /// by the server, so an equally old copy replaces the local one too.
  Future<int> _applySalesman(
    Transaction txn,
    String table,
    List<Map<String, dynamic>>? rows,
  ) async {
    if (rows == null || rows.isEmpty) return 0;
    final columns = [
      for (final c in await txn.rawQuery('PRAGMA table_info($table)'))
        c['name'] as String,
    ];
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null) continue;
      // The row's customer_id is the shop; the buyer travels beside it.
      final values = {
        for (final c in columns)
          c: c == 'customer_id'
              ? row['salesman_customer_id']
              : c.endsWith('_at')
              ? _localIso(row[c])
              : row[c],
      };
      // A refused change must not keep the server's answer away, so only a
      // change that is still on its way counts here.
      final waiting = await txn.query(
        'sync_outbox',
        columns: const ['id'],
        where:
            'entity_type = ? AND entity_id = ? AND synced_at IS NULL '
            "AND COALESCE(status, '') <> 'quarantined'",
        whereArgs: [_salesmanEntities[table], id],
        limit: 1,
      );
      if (waiting.isNotEmpty) continue;
      final local = await txn.query(table, where: 'id = ?', whereArgs: [id]);
      if (local.isEmpty) {
        final itemId = values['item_id'], saleId = values['sale_id'];
        final buyerId = values['customer_id'];
        if ((itemId != null &&
                !await _exists(txn, 'salesman_items', '$itemId')) ||
            (saleId != null &&
                !await _exists(txn, 'salesman_sales', '$saleId')) ||
            (buyerId != null &&
                !await _exists(txn, 'salesman_customers', '$buyerId'))) {
          _noteOrphan(table, i, row);
          break;
        }
        await txn.insert(table, values);
      } else {
        if (columns.every((c) => local.single[c] == values[c])) continue;
        await txn.update(table, values, where: 'id = ?', whereArgs: [id]);
      }
      count++;
    }
    return count;
  }

  /// Customers on the owner's bulk-order list. Mutable rows
  /// guarded by a pending outbox entry, newest updated_at wins.
  Future<int> _applyBulkCustomers(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      // The cloud row's own customer_id is the shop.
      final customerId = _str(row['pos_customer_id']);
      final addedBy = _str(row['added_by']);
      if (id == null ||
          id.isEmpty ||
          customerId == null ||
          customerId.isEmpty ||
          addedBy == null) {
        continue;
      }
      final values = <String, Object?>{
        'id': id,
        'customer_id': customerId,
        'added_by': addedBy,
        'city_id': row['city_id'] as String?,
        'discount_on': row['discount_on'] == true ? 1 : 0,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'deleted_at': _localIso(row['deleted_at']),
      };
      if (!await _exists(txn, 'bulk_customers', id)) {
        if (await _hasPending(txn, 'bulk_customer', id)) continue;
        await _safely(txn, () async {
          await txn.insert('bulk_customers', values);
        });
        count++;
        continue;
      }
      if (await _hasPending(txn, 'bulk_customer', id)) continue;
      await _safely(txn, () async {
        await txn.update(
          'bulk_customers',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  /// bulk orders are mutable master data: the server row wins when it is
  /// newer, gated by [_hasPending] on the order entity so an un-acked local
  /// edit is never clobbered. `order_no` and `unit_cost_mm` come from the
  /// server.
  Future<int> _applyBulkOrders(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      // The cloud row's own customer_id is the shop.
      final customerId = _str(row['pos_customer_id']);
      final storeId = _str(row['store_id']);
      final createdBy = _str(row['created_by']);
      if (id == null ||
          id.isEmpty ||
          customerId == null ||
          storeId == null ||
          createdBy == null) {
        continue;
      }
      final values = <String, Object?>{
        'id': id,
        'order_no': (row['order_no'] as num?)?.toInt(),
        'customer_id': customerId,
        'store_id': storeId,
        'status': (_str(row['status']) ?? 'OPEN').toUpperCase(),
        'note': _str(row['note']),
        'created_by': createdBy,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'checked_at': _localIso(row['checked_at']),
        'checked_by': _str(row['checked_by']),
        'released_at': _localIso(row['released_at']),
        'released_by': _str(row['released_by']),
        // The one-way Paid step travels with the order like every
        // other state stamp.
        'paid_step_at': _localIso(row['paid_step_at']),
        'paid_step_by': _str(row['paid_step_by']),
        'cancelled_at': _localIso(row['cancelled_at']),
        'cancelled_by': _str(row['cancelled_by']),
        'front_balance_minor_units': _int(row['front_balance_minor_units']),
        'discount_on': row['discount_on'] == true || row['discount_on'] == 1
            ? 1
            : 0,
        'archived_at': _localIso(row['archived_at']),
        'archived_by': _str(row['archived_by']),
        'rest_moved_at': _localIso(row['rest_moved_at']),
        'rest_moved_by': _str(row['rest_moved_by']),
      };
      if (!await _exists(txn, 'bulk_orders', id)) {
        count += await _insert(txn, 'bulk_orders', values);
        continue;
      }
      if (await _hasPending(txn, 'bulk_order', id)) continue;
      await _safely(txn, () async {
        await txn.update(
          'bulk_orders',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  /// Order lines ride the same cloud-wins upsert as the header, including
  /// `deleted_at` tombstones. A pending order write on this device outranks
  /// any pulled line because the outbox entity is the order itself.
  Future<int> _applyBulkOrderLines(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      final orderId = _str(row['order_id']);
      final productId = _str(row['product_id']);
      if (id == null || id.isEmpty || orderId == null || productId == null) {
        continue;
      }
      final values = <String, Object?>{
        'id': id,
        'order_id': orderId,
        'line_no': (row['line_no'] as num?)?.toInt() ?? 0,
        'product_id': productId,
        'product_name_snapshot': _str(row['product_name_snapshot']) ?? '',
        'unit_label': _str(row['unit_label']),
        'unit_factor_milliunits':
            (row['unit_factor_milliunits'] as num?)?.toInt() ?? 1000,
        'quantity_milliunits':
            (row['quantity_milliunits'] as num?)?.toInt() ?? 0,
        'list_price_minor_units':
            (row['list_price_minor_units'] as num?)?.toInt() ?? 0,
        'unit_price_minor_units':
            (row['unit_price_minor_units'] as num?)?.toInt() ?? 0,
        'workers_price_minor_units':
            (row['workers_price_minor_units'] as num?)?.toInt() ?? 0,
        'unit_cost_mm': (row['unit_cost_mm'] as num?)?.toInt(),
        'cancelled_milliunits':
            (row['cancelled_milliunits'] as num?)?.toInt() ?? 0,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'deleted_at': _localIso(row['deleted_at']),
      };
      if (!await _exists(txn, 'bulk_order_lines', id)) {
        count += await _insert(txn, 'bulk_order_lines', values);
        continue;
      }
      if (await _hasPending(txn, 'bulk_order', orderId)) continue;
      await _safely(txn, () async {
        await txn.update(
          'bulk_order_lines',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  /// Append-only take rows. A pulled take never moves local stock — the
  /// stock arrives through pulled `stock_movements` like every other
  /// operation. Both parents (order + line) must already be local.
  Future<(int, int)> _applyBulkOrderTakes(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    if (rows.isEmpty) return (0, 0);
    var created = 0;
    var skipped = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      if (await _exists(txn, 'bulk_order_takes', id)) continue;
      final orderId = _str(row['order_id']);
      final lineId = _str(row['line_id']);
      final createdBy = _str(row['created_by']);
      final kind = (_str(row['kind']) ?? '').toUpperCase();
      if (orderId == null ||
          lineId == null ||
          createdBy == null ||
          !const {'TAKE', 'RETURN', 'LATER'}.contains(kind)) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'bulk_orders', orderId) ||
          !await _exists(txn, 'bulk_order_lines', lineId) ||
          !await _exists(txn, 'users', createdBy)) {
        _noteOrphan(table, i, row);
        break;
      }
      created += await _insert(txn, 'bulk_order_takes', {
        'id': id,
        'order_id': orderId,
        'line_id': lineId,
        'kind': kind,
        'quantity_milliunits': _int(row['quantity_milliunits']),
        'stock_operation_id': _str(row['stock_operation_id']),
        'created_by': createdBy,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
      });
    }
    return (created, skipped);
  }

  /// Append-only payment/refund rows, same contract as
  /// [_applyBulkOrderTakes]: the order parent must already be local.
  Future<(int, int)> _applyBulkOrderPayments(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    if (rows.isEmpty) return (0, 0);
    var created = 0;
    var skipped = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      // Two devices that undo the same payment make the same row: the one the
      // cloud kept says who did it and when.
      final known = await _exists(txn, 'bulk_order_payments', id);
      if (known && !id.startsWith('undo:')) continue;
      final orderId = _str(row['order_id']);
      final createdBy = _str(row['created_by']);
      final kind = (_str(row['kind']) ?? '').toUpperCase();
      final method = (_str(row['method']) ?? '').toUpperCase();
      if (orderId == null ||
          createdBy == null ||
          !const {'PAYMENT', 'REFUND', 'UNDO'}.contains(kind) ||
          (method != 'CASH' && method != 'BANK')) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'bulk_orders', orderId) ||
          !await _exists(txn, 'users', createdBy)) {
        _noteOrphan(table, i, row);
        break;
      }
      final createdAt = _localIso(row['created_at']) ?? _nowIso();
      if (known) {
        await _withoutGuard(
          txn,
          'bulk_order_payments_no_update',
          () => txn.update(
            'bulk_order_payments',
            {'created_by': createdBy, 'created_at': createdAt},
            where: 'id = ?',
            whereArgs: [id],
          ),
        );
        continue;
      }
      created += await _insert(txn, 'bulk_order_payments', {
        'id': id,
        'order_id': orderId,
        'kind': kind,
        'method': method,
        'bank_name': _str(row['bank_name']),
        'amount_minor_units': _int(row['amount_minor_units']),
        'items_part_minor_units': _int(row['items_part_minor_units']),
        'workers_part_minor_units': _int(row['workers_part_minor_units']),
        'group_id': _str(row['group_id']),
        'shift_id': _str(row['shift_id']),
        'created_by': createdBy,
        'created_at': createdAt,
      });
    }
    return (created, skipped);
  }

  /// Faktur cancel rows are append-only: insert when the id is unknown, else skip.
  Future<(int, int)> _applyBulkOrderCancels(
    Transaction txn,
    List<dynamic> rows,
  ) async {
    if (rows.isEmpty) return (0, 0);
    var created = 0;
    var skipped = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      if (await _exists(txn, 'bulk_order_cancels', id)) continue;
      final orderId = _str(row['order_id']);
      final lineId = _str(row['line_id']);
      final createdBy = _str(row['created_by']);
      final qty = _int(row['quantity_milliunits']);
      if (orderId == null || lineId == null || createdBy == null || qty <= 0) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'bulk_orders', orderId) ||
          !await _exists(txn, 'users', createdBy)) {
        _noteOrphan('bulk_order_cancels', i, row);
        break;
      }
      created += await _insert(txn, 'bulk_order_cancels', {
        'id': id,
        'order_id': orderId,
        'line_id': lineId,
        'group_id': _str(row['group_id']) ?? '',
        'quantity_milliunits': qty,
        'was_pickup': _int(row['was_pickup']),
        // Empty, not null, as the device that cancelled wrote it.
        'refund_method': _str(row['refund_method']) ?? '',
        'created_by': createdBy,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
      });
    }
    return (created, skipped);
  }

  /// Credit customers are mutable master data: a rename or a soft-delete
  /// rides the upsert channel cloud-wins, like the
  /// Saved names.
  Future<int> _applyPosCustomers(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    if (rows.isEmpty) return 0;
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      final name = _str(row['name']);
      if (id == null || id.isEmpty || name == null || name.isEmpty) {
        continue;
      }
      final values = <String, Object?>{
        'id': id,
        'name': name,
        'phone': _str(row['phone']),
        'notes': _str(row['notes']),
        'customer_no': (row['customer_no'] as num?)?.toInt(),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'deleted_at': _localIso(row['deleted_at']),
      };
      if (!await _exists(txn, 'pos_customers', id)) {
        count += await _insert(txn, 'pos_customers', values);
        continue;
      }
      if (await _hasPending(txn, 'pos_customer', id)) continue;
      await _safely(txn, () async {
        await txn.update(
          'pos_customers',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  /// Repayments are append-only ledger rows: additive like
  /// [_applySalePayments], skipped when the customer has not landed on this
  /// device yet (a later page brings both).
  Future<(int, int)> _applyCreditRepayments(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    if (rows.isEmpty) return (0, 0);
    var created = 0;
    var skipped = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      if (await _exists(txn, 'credit_repayments', id)) {
        // A void refund ('refund:<sale id>') is written
        // by the till AND by the cloud when it applies the void; the cloud's
        // amount is authoritative (it sees every device's collections).
        if (id.startsWith('refund:')) {
          final cash = _int(row['cash_minor_units']);
          final bank = _int(row['bank_minor_units']);
          if (cash + bank < 0) {
            await txn.update(
              'credit_repayments',
              {
                'cash_minor_units': cash,
                'bank_minor_units': bank,
                // Two devices may have voided it, each at its own time.
                'created_at': ?_localIso(row['created_at']),
              },
              where: 'id = ?',
              whereArgs: [id],
            );
          }
        }
        continue;
      }
      // The cloud row's own customer_id is the shop.
      final customerId = _str(row['pos_customer_id']);
      final createdBy = _str(row['created_by']);
      if (customerId == null || createdBy == null) {
        skipped++;
        continue;
      }
      if (!await _exists(txn, 'pos_customers', customerId)) {
        _noteOrphan(table, i, row);
        break;
      }
      // The cashier and shift are NOT NULL foreign keys; resolve them like
      // a sale's parents so an unknown one becomes the placeholder row
      // instead of a silently dropped repayment.
      final shiftId = row['shift_id'] == null
          ? null
          : await _ensureShift(txn, row['shift_id']);
      await _ensureUser(txn, createdBy);
      created += await _insert(txn, 'credit_repayments', {
        'id': id,
        'customer_id': customerId,
        'cash_minor_units': _int(row['cash_minor_units']),
        'bank_minor_units': _int(row['bank_minor_units']),
        'note': _str(row['note']),
        'shift_id': shiftId,
        'created_by': createdBy,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
      });
    }
    return (created, skipped);
  }

  /// The immutable sale-edit ledger. Revisions and payment deltas
  /// are append-only — a row that already exists locally is never rewritten,
  /// because the local copy may carry an edit the cloud has not seen yet.
  Future<int> _applySaleRevisions(
    Transaction txn,
    List<Map<String, dynamic>> revisionRows,
    List<Map<String, dynamic>> changeRows,
  ) async {
    if (revisionRows.isEmpty && changeRows.isEmpty) return 0;
    var created = 0;
    for (var i = 0; i < revisionRows.length; i++) {
      final row = revisionRows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final known = await _exists(txn, 'sale_revisions', id);
      final saleId = _str(row['sale_id']);
      if (saleId == null || saleId.isEmpty) continue;
      final revisionNo = _int(row['revision_no']);
      final localSale = await txn.query(
        'sales',
        columns: const ['edit_count'],
        where: 'id = ?',
        whereArgs: [saleId],
        limit: 1,
      );
      if (localSale.isEmpty) continue;
      // Asked for again once the edit made here is answered: it has the number
      // of this one, and the pull would pass over it.
      if (!known && await _hasPendingSaleEdit(txn, saleId)) {
        _noteOrphan('sale_revisions', i, row);
        break;
      }
      final localCount = (localSale.first['edit_count'] as num?)?.toInt() ?? 0;
      // Known but not in the sale yet: something on this device stood in the
      // way the first time.
      if (!known) {
        created += await _insert(txn, 'sale_revisions', {
          'id': id,
          'sale_id': saleId,
          'revision_no': revisionNo,
          'edited_by': _str(row['edited_by']) ?? 'cloud',
          'edited_at': _localIso(row['edited_at']) ?? _nowIso(),
          'kind': _str(row['kind']) ?? 'ITEMS',
          // PostgREST hands jsonb over decoded; the SQLite column is TEXT.
          'before_json': _jsonText(row['before_json']) ?? '{}',
          'after_json': _jsonText(row['after_json']) ?? '{}',
          'note': _str(row['note']),
          ..._refundColumns(row),
          'refund_shift_id': _str(row['refund_shift_id']),
        });
      }
      // A sale that was pulled after its edit already holds the new lines;
      // only the revision itself was missing.
      if (revisionNo <= localCount) continue;
      // A revision newer than the local edit_count IS the edit. The
      // lines and payments land from after_json; the stock difference does
      // not post here — it arrives through the pulled stock movements (the
      // server posted it once under the revision's stock operation), so
      // applying it again would double the adjustment.
      await _safely(txn, () async {
        await _rewriteSaleFromRevision(
          txn,
          saleId,
          _jsonText(row['after_json']) ?? '{}',
          revisionNo,
          _localIso(row['edited_at']) ?? _nowIso(),
        );
      });
    }
    for (final row in changeRows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final saleId = _str(row['sale_id']);
      final revisionId = _str(row['revision_id']);
      if (saleId == null || revisionId == null) continue;
      // One change per method and edit, under an id of the cloud's own.
      await txn.delete(
        'sale_payment_changes',
        where: 'revision_id = ? AND method = ? AND id <> ?',
        whereArgs: [revisionId, _str(row['method']) ?? 'CASH', id],
      );
      if (await _exists(txn, 'sale_payment_changes', id)) continue;
      created += await _insert(txn, 'sale_payment_changes', {
        'id': id,
        'sale_id': saleId,
        'revision_id': revisionId,
        'method': _str(row['method']) ?? 'CASH',
        'delta_minor_units': _int(row['delta_minor_units']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'user_id': _str(row['user_id']) ?? 'cloud',
      });
    }
    return created;
  }

  /// The cloud refused what this device did without a connection. Whatever it
  /// changed here is taken back, and the cloud sends its own rows again, so
  /// this device shows what all the others show. The entry itself stays in the
  /// list of refused changes.
  Future<void> undoRefused(
    Transaction txn,
    String type,
    String id,
    String payload,
  ) async {
    switch (type) {
      case SyncEntities.saleEdit:
        await undoSaleEdit(txn, id);
      case SyncEntities.purchaseEdit:
        await _undoPurchaseEdit(txn, id);
      case SyncEntities.bulkOrder:
        // The cloud never had the lines this change added. Everything else on
        // the faktur comes with its next answer; a new one stays as it is.
        final sent = jsonDecode(payload) as Map;
        final base = sent['base_lines'];
        if (base is! List) return;
        final before = {for (final l in base) (l as Map)['id']};
        for (final l in sent['lines'] as List) {
          final line = (l as Map)['id'];
          if (before.contains(line)) continue;
          await txn.delete(
            'bulk_order_lines',
            where: 'id = ? AND id NOT IN (SELECT line_id FROM bulk_order_takes)',
            whereArgs: [line],
          );
        }
      case SyncEntities.bulkOrderReserve:
        // Not enough goods for the faktur: the cloud takes what there is.
        await _dropOwnMovements(txn, id);
        await txn.delete('stock_operations', where: 'id = ?', whereArgs: [id]);
      case SyncEntities.salePickup:
        await _deleteFromLedger(txn, 'sale_pickups', id);
      case SyncEntities.bulkOrderPayment:
        // Another device had given this money back already.
        await _deleteFromLedger(txn, 'bulk_order_payments', id);
        // Refused with its payment: there is nothing to take back.
        await _deleteFromLedger(txn, 'bulk_order_payments', 'undo:$id');
      case SyncEntities.bulkOrderCancel:
        await _deleteFromLedger(txn, 'bulk_order_cancels', id);
      case SyncEntities.salesmanReturn:
        // Another device had taken these goods back already.
        await txn.delete('salesman_returns', where: 'id = ?', whereArgs: [id]);
      case SyncEntities.salesmanSale || SyncEntities.salesmanPayment:
        // The cloud's row did not change, so ask for it again.
        await txn.delete(
          'settings',
          where: 'key IN (?, ?)',
          whereArgs: [
            CloudSyncPuller.cursorKeyFor('salesman_sales'),
            CloudSyncPuller.cursorKeyFor('salesman_payments'),
          ],
        );
      case SyncEntities.bulkOrderTake:
        // Another device had given these goods already.
        // The workers' price recorded with it goes too. The cloud may have
        // that row from the other device, so ask for the ledger again.
        await txn.rawDelete(
          "DELETE FROM workers_pay_entries WHERE id LIKE 'wp:faktur:%' "
          'AND EXISTS (SELECT 1 FROM bulk_order_takes t '
          'JOIN bulk_order_lines l ON l.order_id = t.order_id '
          'WHERE t.id = ? AND t.created_at = workers_pay_entries.created_at '
          'AND l.id = workers_pay_entries.source_id)',
          [id],
        );
        await txn.delete(
          'settings',
          where: 'key = ?',
          whereArgs: [CloudSyncPuller.cursorKeyFor('workers_pay_entries')],
        );
        await _deleteFromLedger(txn, 'bulk_order_takes', id);
        await txn.delete(
          'workers_pay_entries',
          where: 'id IN (?, ?)',
          whereArgs: ['wp:load:$id', 'wp:return:$id'],
        );
      case SyncEntities.picklistItem:
        // Goods of a line that is not in the sale any more: the cloud never
        // had this row. One it does have comes back with its next answer.
        final sent = await txn.query(
          'sync_outbox',
          columns: ['id'],
          where: 'entity_type = ? AND entity_id = ? AND synced_at IS NOT NULL',
          whereArgs: [type, id],
          limit: 1,
        );
        if (sent.isEmpty) {
          await txn.delete('picklist_items', where: 'id = ?', whereArgs: [id]);
        }
    }
  }

  /// What the cloud sent is on the cloud, which a refused change to it needs
  /// to know (see discard_refused.dart).
  Future<void> _rememberOnCloud(Transaction txn, SyncPullResult page) async {
    final batch = txn.batch();
    for (final MapEntry(key: table, value: type) in const {
      'sales': SyncEntities.sale,
      'products': SyncEntities.product,
      'product_images': SyncEntities.productImage,
      'product_categories': SyncEntities.productCategory,
      'pos_customers': SyncEntities.posCustomer,
      'stores': SyncEntities.store,
      'store_inventory': SyncEntities.storeInventory,
      'users': SyncEntities.user,
      'shop_profile': SyncEntities.shopProfile,
      'suppliers': SyncEntities.supplier,
      'picklists': SyncEntities.picklist,
      'bulk_customers': SyncEntities.bulkCustomer,
      'bulk_customer_prices': SyncEntities.bulkCustomerPrice,
      'faktur_cities': SyncEntities.fakturCity,
    }.entries) {
      for (final row in page.changes[table] ?? const []) {
        batch.insert('settings', {
          'key': onCloudKey(type, row['id'] ?? row['product_id']),
          'value': '1',
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    }
    await batch.commit(noResult: true);
  }

  /// The ledger has a guard against deleting; it is put back at once.
  Future<void> _deleteFromLedger(Transaction txn, String table, String id) =>
      _withoutGuard(
        txn,
        '${table}_no_delete',
        () => txn.delete(table, where: 'id = ?', whereArgs: [id]),
      );

  Future<void> _withoutGuard(
    Transaction txn,
    String guard,
    Future<void> Function() body,
  ) async {
    final sql = (await txn.query(
      'sqlite_master',
      columns: ['sql'],
      where: "type = 'trigger' AND name = ?",
      whereArgs: [guard],
    )).firstOrNull?['sql'] as String?;
    if (sql != null) await txn.execute('DROP TRIGGER $guard');
    await body();
    if (sql != null) await txn.execute(sql);
  }

  /// Takes back what this device guessed for [operationId].
  Future<void> _dropOwnMovements(Transaction txn, String operationId) async {
    const own = 'operation_id = ? AND cloud_seq IS NULL';
    final moved = await txn.query(
      'stock_movements',
      where: own,
      whereArgs: [operationId],
    );
    if (moved.isEmpty) return;
    await txn.delete('stock_movements', where: own, whereArgs: [operationId]);
    for (final m in moved) {
      await _recomputeProjectedStock(
        txn,
        m['store_id'] as String,
        m['product_id'] as String,
      );
    }
  }

  /// The owner voided a purchase here, and the cloud kept it: its goods were
  /// already sold elsewhere, or somebody changed it first. [why] goes to the
  /// list of refused changes, so the owner knows.
  Future<void> undoPurchaseVoid(Transaction txn, String id, String why) async {
    final op = 'pv-$id';
    await _dropOwnMovements(txn, op);
    await txn.delete('stock_operations', where: 'id = ?', whereArgs: [op]);
    await txn.delete(
      'workers_pay_entries',
      where: 'id = ?',
      whereArgs: ['wp:pvoid:$id'],
    );
    await txn.update(
      'direct_purchases',
      {
        'status': 'POSTED',
        for (final c in const [
          'void_status',
          'void_reason',
          'void_requested_by',
          'void_requested_at',
          'void_decided_by',
          'void_decided_at',
        ])
          c: null,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    final now = _nowIso();
    await txn.insert('sync_outbox', {
      'id': '$op:$now',
      'entity_type': 'purchase_void',
      'entity_id': id,
      'operation': 'upsert',
      'payload': '{}',
      'created_at': now,
      'status': 'quarantined',
      'last_error': why,
      'quarantined_at': now,
    });
  }

  Future<void> _undoPurchaseEdit(Transaction txn, String revisionId) async {
    final edit = await txn.query(
      'purchase_revisions',
      where: 'id = ?',
      whereArgs: [revisionId],
    );
    if (edit.isEmpty) return; // gone with an earlier one
    final purchaseId = edit.single['purchase_id'] as String;
    final revisionNo = _int(edit.single['revision_no']);
    final pairs = <(String, String)>{};
    for (final r in await txn.query(
      'purchase_revisions',
      columns: ['id'],
      where: 'purchase_id = ? AND revision_no >= ?',
      whereArgs: [purchaseId, revisionNo],
    )) {
      final id = r['id'] as String;
      for (final m in await txn.query(
        'stock_movements',
        where: 'operation_id = ?',
        whereArgs: [id],
      )) {
        pairs.add((m['store_id'] as String, m['product_id'] as String));
      }
      await txn.delete(
        'stock_movements',
        where: 'operation_id = ?',
        whereArgs: [id],
      );
      await txn.delete('stock_operations', where: 'id = ?', whereArgs: [id]);
      await txn.delete(
        'workers_pay_entries',
        where: 'id = ?',
        whereArgs: ['wp:pedit:$id'],
      );
      await txn.delete('purchase_revisions', where: 'id = ?', whereArgs: [id]);
    }
    await txn.delete(
      'direct_purchase_lines',
      where: 'purchase_id = ?',
      whereArgs: [purchaseId],
    );
    for (final l in jsonDecode(edit.single['old_lines_json'] as String) as List) {
      await txn.insert('direct_purchase_lines', Map<String, Object?>.from(l as Map));
    }
    await txn.update(
      'direct_purchases',
      {
        'store_id': edit.single['old_store_id'],
        'edit_count': revisionNo - 1,
        if (revisionNo == 1) 'edited_at': null,
      },
      where: 'id = ?',
      whereArgs: [purchaseId],
    );
    for (final (store, product) in pairs) {
      await _recomputeProjectedStock(txn, store, product);
    }
  }

  /// The cloud refused this device's edit: somebody else edited or voided the
  /// sale first. The sale goes back to what it was before the edit, and the
  /// cloud sends its own version again. Later edits made here on top of it go
  /// too, for the cloud will refuse them as well.
  Future<void> undoSaleEdit(Transaction txn, String revisionId) async {
    final edit = await txn.query(
      'sale_revisions',
      where: 'id = ?',
      whereArgs: [revisionId],
    );
    if (edit.isEmpty) return; // gone with an earlier one
    final saleId = edit.single['sale_id'] as String;
    final revisionNo = _int(edit.single['revision_no']);
    final before = edit.single['before_json'] as String;
    final pairs = <(String, String)>{};
    for (final r in await txn.query(
      'sale_revisions',
      columns: ['id'],
      where: 'sale_id = ? AND revision_no >= ?',
      whereArgs: [saleId, revisionNo],
    )) {
      final id = r['id'] as String;
      final moved = await txn.query(
        'stock_movements',
        where: 'id LIKE ? AND cloud_seq IS NULL',
        whereArgs: ['$id:edit:%'],
      );
      for (final m in moved) {
        pairs.add((m['store_id'] as String, m['product_id'] as String));
        await txn.delete(
          'stock_movements',
          where: 'id = ?',
          whereArgs: [m['id']],
        );
      }
      await txn.delete(
        'sale_payment_changes',
        where: 'revision_id = ?',
        whereArgs: [id],
      );
      await txn.delete('sale_revisions', where: 'id = ?', whereArgs: [id]);
      await txn.delete(
        'credit_repayments',
        where: 'id = ?',
        whereArgs: ['refund:$id'],
      );
    }
    final lines = [
      for (final l in (jsonDecode(before) as Map)['lines'] as List)
        (l as Map)['id'] as String,
    ];
    final marks = List.filled(lines.length, '?').join(', ');
    // The warehouse list of goods the edit had added.
    await txn.rawDelete(
      'DELETE FROM picklist_items WHERE sale_item_id IN '
      '(SELECT id FROM sale_items WHERE sale_id = ? AND id NOT IN ($marks))',
      [saleId, ...lines],
    );
    await txn.rawDelete(
      'DELETE FROM picklists WHERE sale_id = ? AND id NOT IN '
      '(SELECT picklist_id FROM picklist_items)',
      [saleId],
    );
    await _rewriteSaleFromRevision(txn, saleId, before, revisionNo - 1, null);
    // Lines that are back get their own deduction back.
    for (final line in lines) {
      await txn.update(
        'stock_movements',
        {
          'kind': 'SALE_DEDUCTION',
          'sale_item_id': line,
          'operation_id': null,
        },
        where: "id = ? AND kind = 'ADJUSTMENT_OUT'",
        whereArgs: ['stock:$line:deduct'],
      );
    }
    for (final (store, product) in pairs) {
      await _recomputeProjectedStock(txn, store, product);
    }
  }

  /// Restates a pulled edit on this device: the sale's lines and payments
  /// are replaced with the revision's after_json, and the header totals and
  /// edit metadata follow. Money figures come only from the recomputed
  /// totals object; quantities are kept in base milliunits as pulled.
  Future<void> _rewriteSaleFromRevision(
    Transaction txn,
    String saleId,
    String afterJson,
    int revisionNo,
    String? editedAtIso,
  ) async {
    Map<String, dynamic> after;
    try {
      final decoded = jsonDecode(afterJson);
      after = decoded is Map<String, dynamic>
          ? decoded
          : (decoded as Map).cast<String, dynamic>();
    } catch (_) {
      return;
    }
    final lines = (after['lines'] as List?) ?? const [];
    final payments = (after['payments'] as List?) ?? const [];
    final totals = (after['totals'] as Map<String, dynamic>?) ?? const {};

    // Rewritten in place: the stock ledger and pickups point at these rows.
    final gone = {
      for (final row in await txn.query(
        'sale_items',
        columns: ['id'],
        where: 'sale_id = ?',
        whereArgs: [saleId],
      ))
        row['id'] as String,
    };
    for (final entry in lines) {
      if (entry is! Map) continue;
      final item = Map<String, dynamic>.from(entry);
      if (_str(item['id']) == null || (_str(item['id']) ?? '').isEmpty) {
        continue;
      }
      final values = {
        'id': item['id'],
        'sale_id': saleId,
        'product_id': item['product_id'],
        'stock_store_id': item['stock_store_id'],
        'product_name_snapshot': item['product_name_snapshot'],
        'unit_price_snapshot_minor_units':
            _int(item['unit_price_snapshot_minor_units']),
        'quantity_text': _str(item['quantity_text']) ?? '0',
        'billing_quantity_milliunits': _int(
          item['billing_quantity_milliunits'],
        ),
        // Old sales have none; 0 would make the quantity nothing.
        'unit_factor_milliunits': _nullableInt(
          item['unit_factor_milliunits'],
        ),
        'line_discount_minor_units':
            _int(item['line_discount_minor_units']),
        'line_total_minor_units': _int(item['line_total_minor_units']),
        'notes': item['notes'],
        'unit_cost_mm': _nullableInt(item['unit_cost_mm']),
      };
      if (gone.remove(item['id'])) {
        await txn.update(
          'sale_items',
          values,
          where: 'id = ?',
          whereArgs: [item['id']],
        );
      } else {
        await txn.insert('sale_items', values);
      }
    }
    for (final id in gone) {
      // A void made here before the edit was known: the cloud sends what
      // really came back.
      await txn.delete(
        'stock_movements',
        where: 'sale_item_id = ? AND cloud_seq IS NULL '
            "AND kind = 'VOID_RESTORATION'",
        whereArgs: [id],
      );
      await SqfliteSaleRepository.removeSaleLine(txn, id);
    }

    await txn.delete(
      'sale_payments',
      where: 'sale_id = ?',
      whereArgs: [saleId],
    );
    var cash = 0;
    var bank = 0;
    var loan = 0;
    for (final entry in payments) {
      if (entry is! Map) continue;
      final payment = Map<String, dynamic>.from(entry);
      final method = (_str(payment['method']) ?? '').toUpperCase();
      final amount = _int(payment['amount_minor_units']);
      if (amount <= 0) continue;
      if (method == 'CASH') {
        cash += amount;
      } else if (method == 'BANK') {
        bank += amount;
      } else if (method == 'LOAN') {
        loan += amount;
      } else {
        continue;
      }
      await txn.insert('sale_payments', {
        'id': _str(payment['id']) ?? const Uuid().v4(),
        'sale_id': saleId,
        'method': method,
        'amount_minor_units': amount,
        'bank_name': _str(payment['bank_name']),
        'created_at': _localIso(payment['created_at']) ?? _nowIso(),
      });
    }
    final paymentMethod = loan > 0 && cash == 0 && bank == 0
        ? 'LOAN'
        : cash > 0 && bank > 0
        ? 'MIXED'
        : bank > 0
        ? 'BANK'
        : 'CASH';

    final subtotal = _int(totals['subtotal']);
    final total =
        _int(totals['total']);
    await txn.update(
      'sales',
      {
        'subtotal_minor_units': subtotal,
        'total_minor_units': total,
        'amount_paid_minor_units': total,
        'change_minor_units': 0,
        'payment_method': paymentMethod,
        'edited_at': editedAtIso,
        'edit_count': revisionNo,
      },
      where: 'id = ?',
      whereArgs: [saleId],
    );
  }

  Future<int> _applyCashMovements(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var created = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final voidStatus = _str(row['void_status']);
      final voidValues = <String, Object?>{
        'void_status': voidStatus,
        'void_reason': _str(row['void_reason']),
        'void_requested_by': _str(row['void_requested_by']),
        'void_requested_at': _localIso(row['void_requested_at']),
        'voided_by': _str(row['voided_by']),
        'voided_at': _localIso(row['voided_at']),
      };
      if (await _exists(txn, 'cash_movements', id)) {
        final at = _localIso(row['created_at']);
        if (at != null) {
          await txn.update(
            'cash_movements',
            {'created_at': at},
            where: 'id = ?',
            whereArgs: [id],
          );
        }
        // An owner decision taken on another device (or on the web) must
        // land here too: only the void state is refreshed, never the money.
        if (voidStatus != null &&
            !(await _hasPending(txn, SyncEntities.cashVoid, id))) {
          await _safely(txn, () async {
            await txn.update(
              'cash_movements',
              voidValues,
              where: 'id = ?',
              whereArgs: [id],
            );
          });
        }
        continue;
      }
      // Same NOT NULL foreign keys as a sale: the drawer it belongs to and the
      // person who moved the cash.
      final shiftId = await _ensureShift(txn, row['shift_id']);
      final userId = _str(row['user_id']);
      if (userId != null) await _ensureUser(txn, userId);
      final createdAt = _localIso(row['created_at']) ?? _nowIso();
      created += await _insert(txn, 'cash_movements', {
        'id': id,
        'shift_id': shiftId,
        'type': _str(row['type']) ?? 'CREDIT',
        'amount_minor_units': _int(row['amount_minor_units']),
        'reason': _str(row['reason']),
        'created_at': createdAt,
        'user_id': userId,
        'purpose': _str(row['purpose']),
        ...voidValues,
      });
      // A push never carries the photo (it is stripped from the outbox
      // payload), but an older cloud row may still hold the base64 copy. Keep
      // it as a BLOB in the schema-16 table instead of the dead TEXT column.
      final photo = _str(row['photo']);
      if (photo != null && photo.isNotEmpty && photo.length <= 200 * 1024) {
        try {
          await txn.insert('cash_movement_photos', {
            'movement_id': id,
            'jpeg_bytes': base64Decode(photo),
            'created_at': createdAt,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        } catch (_) {
          // A corrupt pulled photo must not fail the whole page.
        }
      }
    }
    return created;
  }

  Future<int> _applyVoidRequests(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var created = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      if (await _exists(txn, 'void_requests', id)) {
        await _refreshVoidRequestState(txn, id, row);
        continue;
      }
      final saleId = _str(row['sale_id']);
      if (saleId == null) continue;
      if (!await _exists(txn, 'sales', saleId)) {
        _noteOrphan(table, i, row);
        break;
      }
      final requestedBy = await _ensureUser(txn, row['requested_by']);
      final decidedBy = _str(row['decided_by']);
      if (decidedBy != null) await _ensureUser(txn, decidedBy);
      created += await _insert(txn, 'void_requests', {
        'id': id,
        'sale_id': saleId,
        'requested_by': requestedBy,
        'reason': _str(row['reason']) ?? '',
        'status': _str(row['status']) ?? 'PENDING',
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'decided_by': decidedBy,
        'decided_at': _localIso(row['decided_at']),
      });
    }
    return created;
  }

  /// The server's line and answer. `wanted` stays as this device wrote it.
  Future<void> _applyActionRequests(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || await _hasPending(txn, 'action_request', id)) continue;
      final values = <String, Object?>{
        'action': _str(row['action']),
        'target_type': _str(row['target_type']),
        'target_id': _str(row['target_id']),
        'line': _str(row['line']) ?? '',
        'asked_by': await _ensureUser(txn, row['asked_by']),
        'asked_at': _localIso(row['asked_at']) ?? _nowIso(),
        'status': _str(row['status']) ?? 'PENDING',
        'decided_by': _str(row['decided_by']),
        'decided_at': _localIso(row['decided_at']),
        'note': _str(row['note']),
      };
      final changed = await txn.update(
        'action_requests',
        values,
        where: 'id = ?',
        whereArgs: [id],
      );
      if (changed == 0) await _insert(txn, 'action_requests', {'id': id, ...values});
    }
  }

  /// A void request decided in the browser has to stop showing as pending on
  /// every till, or the cashier keeps asking the owner about a decision that was
  /// already made. Never back to PENDING, for the same reason a void is never
  /// undone.
  Future<void> _refreshVoidRequestState(
    Transaction txn,
    String id,
    Map<String, dynamic> row,
  ) async {
    final status = _str(row['status']);
    if (status == null) return;
    // Two people asked: the first to arrive is the one who asked. The cloud
    // does not send this row again after our own, so take it now.
    await txn.update(
      'void_requests',
      {
        'requested_by': await _ensureUser(txn, row['requested_by']),
        'reason': _str(row['reason']) ?? '',
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    if (status == 'PENDING' || await _hasPending(txn, 'void_request', id)) {
      return;
    }
    // Decided here and not told yet: the cloud says later which one stands.
    try {
      final waiting = await PendingOwnerActions.load(txn);
      if (waiting.any((a) => a.targetId == id)) return;
    } on PendingOwnerActionsCorrupt {
      return;
    }
    final decidedBy = _str(row['decided_by']);
    if (decidedBy != null) await _ensureUser(txn, decidedBy);
    await _safely(txn, () async {
      await txn.update(
        'void_requests',
        {
          'status': status,
          'decided_by': decidedBy,
          'decided_at': _localIso(row['decided_at']) ?? _nowIso(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
    });
  }

  // ---------------------------------------------------------------------------
  // Master data: mutable rows, applied cloud-wins.
  //
  // The ledger rule ("a local row is never overwritten") exists because a sale
  // is immutable money and a stale page must not restate it. A saved name, a
  // person or a collection is the opposite: the shop edits them from whichever
  // screen is nearest, so the copy that is simply older is the one that loses.
  // `updated_at` decides, and an entity this device has not finished uploading
  // is left alone — its own edit is the newer one.
  // ---------------------------------------------------------------------------

  Future<int> _applyProducts(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final name = _str(row['name']);
      if (name == null || name.isEmpty) continue;

      // `products.code` is NOT NULL and UNIQUE here, while the browser leaves
      // a saved name without a barcode. The id is a stable stand-in: unique by
      // construction. A code that another product here already claims moves to
      // the same stand-in, or the UNIQUE index would refuse the whole row and
      // the name would keep its stale price.
      var code = _str(row['code']) ?? id;
      if (code != id && await _codeTaken(txn, code, id)) code = id;
      final values = <String, Object?>{
        'id': id,
        'name': name,
        'code': code,
        'category': _str(row['category']),
        'unit': _str(row['unit']) ?? '',
        'selling_price_minor_units': _int(row['selling_price_minor_units']),
        'discount_price_minor_units': _nullableInt(
          row['discount_price_minor_units'],
        ),
        'bought_price_minor_units': _int(row['bought_price_minor_units']),
        'workers_price_minor_units': _int(row['workers_price_minor_units']),
        // Server-authoritative derived cost: written on insert and on
        // every accepted update, and applied alone even when the rest of
        // the row loses the updated_at race (see below).
        'avg_cost_mm': _nullableInt(row['avg_cost_mm']),
        'is_active': row['is_active'] == 0 ? 0 : 1,
        // Reference fields. A cloud row that does not carry a photo or
        // text fields is authoritative for them (the server is the newest
        // copy when the update passes the _outdated gate), so absent keys
        // write NULL rather than freezing the local value.
        'weight_text': _str(row['weight_text']),
        'description_text': _str(row['description_text']),
        'image_id': _str(row['image_id']),
        'pack_units_json': _str(row['pack_units_json']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
      };

      final local = await txn.query(
        'products',
        columns: const ['updated_at'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (local.isEmpty) {
        count += await _insert(txn, 'products', values);
        continue;
      }
      if (await _hasPending(txn, 'product', id)) continue;
      await _safely(txn, () async {
        await txn.update('products', values, where: 'id = ?', whereArgs: [id]);
      });
      count++;
    }
    return count;
  }

  Future<int> _applyProductCategories(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final name = _str(row['name']);
      if (name == null || name.isEmpty) continue;
      final values = <String, Object?>{
        'id': id,
        'name': name,
        'archived': row['archived'] == 1 ? 1 : 0,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
      };

      if (!await _exists(txn, 'product_categories', id)) {
        count += await _insert(txn, 'product_categories', values);
        continue;
      }
      if (await _hasPending(txn, 'product_category', id)) continue;
      await _safely(txn, () async {
        await txn.update(
          'product_categories',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  // Warehouse Picklists: mutable master-style rows, applied cloud-wins, exactly
  // like saved names and money persons. A picklist header and its items are
  // edited from whichever surface is nearest (a worker ticking stock), so the
  // cloud's copy counts, and an entity this device has not finished uploading
  // is left alone.

  Future<int> _applyPicklists(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final customerName = _str(row['customer_name']);
      if (customerName == null || customerName.isEmpty) continue;
      final values = <String, Object?>{
        'id': id,
        'customer_name': customerName,
        'status': _str(row['status']) ?? 'PENDING',
        'created_by': _str(row['created_by']) ?? '',
        'sale_id': _str(row['sale_id']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        // Soft-delete tombstone: a list removed on any device leaves this row
        // in place so the deletion reaches every other device; reads filter it.
        'deleted_at': _localIso(row['deleted_at']),
      };

      if (!await _exists(txn, 'picklists', id)) {
        count += await _insert(txn, 'picklists', values);
        continue;
      }
      if (await _hasPending(txn, 'picklist', id)) continue;
      await _safely(txn, () async {
        await txn.update('picklists', values, where: 'id = ?', whereArgs: [id]);
      });
      count++;
    }
    return count;
  }

  Future<int> _applyPicklistItems(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final productName = _str(row['product_name']);
      if (productName == null || productName.isEmpty) continue;
      // `picklist_id` is a NOT NULL foreign key. [CloudSyncPuller.tableOrder]
      // walks `picklists` before this table; a header that has not landed
      // stops the page here so the line is retried, never skipped past.
      final picklistId = _str(row['picklist_id']);
      if (picklistId == null || picklistId.isEmpty) continue;
      if (!await _exists(txn, 'picklists', picklistId)) {
        _noteOrphan(table, i, row);
        break;
      }
      final values = <String, Object?>{
        'id': id,
        'picklist_id': picklistId,
        'product_name': productName,
        'requested_qty': _int(row['requested_qty']),
        'taken_qty': _int(row['taken_qty']),
        'undone_qty': _int(row['undone_qty']),
        'qty_scale': row['qty_scale'] == null ? 1 : _int(row['qty_scale']),
        // Schema 21 pricing. These ride the cloud row and must land here too,
        // otherwise a list created in the PWA shows 0.00 Br on the till even
        // though the cloud has the price.
        'unit': _str(row['unit']),
        'unit_price_minor_units': _int(row['unit_price_minor_units']),
        'line_total_minor_units': _int(row['line_total_minor_units']),
        'pickup_milliunits': row['pickup_milliunits'] == null
            ? null
            : _int(row['pickup_milliunits']),
        'pickup_store_id': _str(row['pickup_store_id']),
        'sale_item_id': _str(row['sale_item_id']),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        // Tombstone for a line deleted on another device.
        'deleted_at': _localIso(row['deleted_at']),
      };

      if (!await _exists(txn, 'picklist_items', id)) {
        count += await _insert(txn, 'picklist_items', values);
        continue;
      }
      if (await _hasPending(txn, 'picklist_item', id)) continue;
      await _safely(txn, () async {
        await txn.update(
          'picklist_items',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      count++;
    }
    return count;
  }

  // Inventory foundation: mutable master-style rows applied cloud-wins,
  // exactly like products and picklists. A store tombstone (`deleted_at`)
  // arrives as an ordinary update so every device hides it together.

  Future<int> _applyStores(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      final name = _str(row['name']);
      if (name == null || name.isEmpty) continue;
      final values = <String, Object?>{
        'id': id,
        'name': name,
        'code': _str(row['code']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'deleted_at': _localIso(row['deleted_at']),
        // Missing classification on an older cloud row fails closed.
        'pos_direct_deduction': _int(row['pos_direct_deduction']),
        'auto_picklist': _int(row['auto_picklist']),
      };

      if (!await _exists(txn, 'stores', id)) {
        count += await _insert(txn, 'stores', values);
        continue;
      }
      if (await _hasPending(txn, 'store', id)) continue;
      await _safely(txn, () async {
        await txn.update('stores', values, where: 'id = ?', whereArgs: [id]);
      });
      count++;
    }
    return count;
  }

  Future<int> _applyStoreInventory(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      if (id == null || id.isEmpty) continue;
      // Both parents are foreign keys. `stores` is walked before this table
      // and `products` before that; a parent that has not landed stops the
      // page here so the stock row is retried, never skipped past.
      final storeId = _str(row['store_id']);
      final productId = _str(row['product_id']);
      if (storeId == null ||
          storeId.isEmpty ||
          productId == null ||
          productId.isEmpty) {
        continue;
      }
      if (!await _exists(txn, 'stores', storeId) ||
          !await _exists(txn, 'products', productId)) {
        _noteOrphan(table, i, row);
        break;
      }
      final incomingSeq = _int(row['movement_sync_seq']);
      if (incomingSeq < 0) {
        throw StateError('Cloud stock has an invalid movement sequence.');
      }
      final values = <String, Object?>{
        'id': id,
        'store_id': storeId,
        'product_id': productId,
        'on_hand_milliunits': _int(row['on_hand_milliunits']),
        'cloud_on_hand_milliunits': _int(row['on_hand_milliunits']),
        'reorder_milliunits': _int(row['reorder_milliunits']),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'deleted_at': _localIso(row['deleted_at']),
        'movement_sync_seq': incomingSeq,
      };

      // Goods moved into a store for the first time get their stock row on the
      // device and in the cloud, each with an id of its own. It is one row.
      await txn.rawUpdate(
        'UPDATE store_inventory SET id = ?1 '
        'WHERE store_id = ?2 AND product_id = ?3 AND id <> ?1 AND NOT EXISTS '
        '(SELECT 1 FROM store_inventory x WHERE x.id = ?1)',
        [id, storeId, productId],
      );
      if (!await _exists(txn, 'store_inventory', id)) {
        count += await _insert(txn, 'store_inventory', values);
        continue;
      }
      if (await _hasPending(txn, 'store_inventory', id)) continue;
      final local = await txn.query(
        'store_inventory',
        columns: const ['updated_at', 'movement_sync_seq'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (local.isEmpty) continue;
      final localSeq = _int(local.first['movement_sync_seq']);
      final pendingMovements = await txn.query(
        'stock_movements',
        columns: const ['id'],
        where: "store_id = ? AND product_id = ? AND status = 'PENDING' AND cloud_seq IS NULL",
        whereArgs: [storeId, productId],
        limit: 1,
      );
      final anyMovements = await txn.query(
        'stock_movements',
        columns: const ['id'],
        where: 'store_id = ? AND product_id = ?',
        whereArgs: [storeId, productId],
        limit: 1,
      );
      final hasLocalMovements =
          pendingMovements.isNotEmpty || anyMovements.isNotEmpty;

      // Before any movement exists, sequence-zero opening-stock snapshots keep
      // their legacy cloud-wins behavior. Afterwards the balance is changed
      // only by the movement feed or a strictly newer cloud snapshot that has no
      // unsynchronized local movement which it could already contain.
      final acceptSnapshot = incomingSeq > localSeq
          ? pendingMovements.isEmpty
          : incomingSeq == 0 &&
                localSeq == 0 &&
                !hasLocalMovements &&
                _outdated(local.first['updated_at'], values['updated_at']);
      if (!acceptSnapshot) {
        values.remove('on_hand_milliunits');
        values.remove('cloud_on_hand_milliunits');
        values.remove('movement_sync_seq');
      } else if (_int(values['on_hand_milliunits']) < 0) {
        throw StateError('Cloud stock cannot be negative.');
      }
      await _safely(txn, () async {
        await txn.update(
          'store_inventory',
          values,
          where: 'id = ?',
          whereArgs: [id],
        );
      });
      // Only a row that remains live has a balance to project. A tombstoned
      // association must not recompute — there is no live stock row left and
      // pending local movements keep their own projection semantics.
      if (acceptSnapshot && values['deleted_at'] == null) {
        await _recomputeProjectedStock(txn, storeId, productId);
      }
      count++;
    }
    return count;
  }

  /// Applies the ordered, applied-only cloud movement feed exactly once.
  /// Invalid rows or a projected negative balance abort the page transaction so
  /// its cursor is not advanced past data that was not safely applied.
  /// Signed effect of a movement kind on a store balance. Keep in sync with
  /// [StockMovementEntry.signedDeltaMilliunits] and the cloud apply path.
  static int _movementDelta(String kind, int quantityMilliunits) {
    return switch (kind) {
      'SALE_DEDUCTION' ||
      'ADJUSTMENT_OUT' ||
      'TRANSFER_OUT' ||
      'STOCKTAKE_OUT' => -quantityMilliunits,
      _ => quantityMilliunits,
    };
  }

  /// Suppliers are mutable master data: archive/unarchive and profile edits
  /// upsert cloud-wins. Rows are never deleted — purchase history keeps
  /// its references.
  Future<int> _applySuppliers(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      final name = _str(row['name']);
      final createdBy = _str(row['created_by']);
      if (id == null || name == null || name.trim().isEmpty) {
        throw StateError('Cloud returned an invalid supplier.');
      }
      if (createdBy != null) await _ensureUser(txn, createdBy);
      final incoming = {
        'id': id,
        'name': name.trim(),
        'contact_person': _str(row['contact_person']),
        'phone': _str(row['phone']),
        'email': _str(row['email']),
        'address': _str(row['address']),
        'notes': _str(row['notes']),
        'archived_at': _localIso(row['archived_at']),
        'created_by': createdBy ?? '',
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
      };
      await _save(txn, 'suppliers', incoming, (old) => {
        'name': incoming['name'],
        'contact_person': incoming['contact_person'],
        'phone': incoming['phone'],
        'email': incoming['email'],
        'address': incoming['address'],
        'notes': incoming['notes'],
        'archived_at': incoming['archived_at'],
        'updated_at': incoming['updated_at'],
      });
      count++;
    }
    return count;
  }

  /// Purchase-order headers and their lines. Status only moves forward in
  /// the lifecycle (or to CANCELLED); `received_milliunits` takes the max
  /// of local and cloud so this device's own pending receipts are never
  /// regressed by an older cloud snapshot — the outbox upload converges
  /// them afterwards.
  Future<int> _applyPurchaseOrders(
    Transaction txn,
    List<Map<String, dynamic>> headers,
    List<Map<String, dynamic>> lines,
  ) async {
    var count = 0;
    const rank = {
      'DRAFT': 0,
      'ORDERED': 1,
      'PARTIALLY_RECEIVED': 2,
      'FULLY_RECEIVED': 3,
      'CANCELLED': 4,
    };
    for (final row in headers) {
      final id = _str(row['id']);
      final supplierId = _str(row['supplier_id']);
      final storeId = _str(row['store_id']);
      final status = _str(row['status']);
      final createdBy = _str(row['created_by']);
      if (id == null ||
          supplierId == null ||
          storeId == null ||
          status == null ||
          !rank.containsKey(status)) {
        throw StateError('Cloud returned an invalid purchase order.');
      }
      if (createdBy != null) await _ensureUser(txn, createdBy);
      final existing = await txn.query(
        'purchase_orders',
        columns: const ['status'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      var effective = status;
      if (existing.isNotEmpty) {
        final localStatus = _str(existing.single['status']) ?? 'DRAFT';
        final localRank = rank[localStatus] ?? 0;
        final cloudRank = rank[status] ?? 0;
        // Never regress: a pending local receipt/submit is ahead of the
        // cloud snapshot; CANCELLED is always allowed through because it
        // is the terminal abandon state on both sides.
        if (status != 'CANCELLED' && cloudRank < localRank) {
          effective = localStatus;
        }
      }
      final incoming = {
        'id': id,
        'supplier_id': supplierId,
        'store_id': storeId,
        'status': effective,
        'notes': _str(row['notes']),
        'created_by': createdBy ?? '',
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'updated_at': _localIso(row['updated_at']) ?? _nowIso(),
        'submitted_at': _localIso(row['submitted_at']),
        'cancelled_at': _localIso(row['cancelled_at']),
        'completed_at': _localIso(row['completed_at']),
      };
      await _save(txn, 'purchase_orders', incoming, (old) => {
        'supplier_id': incoming['supplier_id'],
        'store_id': incoming['store_id'],
        'status': incoming['status'],
        'notes': incoming['notes'],
        'updated_at': incoming['updated_at'],
        'submitted_at': old['submitted_at'] ?? incoming['submitted_at'],
        'cancelled_at': old['cancelled_at'] ?? incoming['cancelled_at'],
        'completed_at': old['completed_at'] ?? incoming['completed_at'],
      });
      count++;
    }
    for (final row in lines) {
      final id = _str(row['id']);
      final orderId = _str(row['order_id']);
      final productId = _str(row['product_id']);
      final ordered = _nullableInt(row['ordered_milliunits']);
      final received = _nullableInt(row['received_milliunits']);
      final cost = _nullableInt(row['unit_cost_minor_units']);
      if (id == null ||
          orderId == null ||
          productId == null ||
          ordered == null ||
          ordered <= 0 ||
          received == null ||
          received < 0 ||
          cost == null ||
          cost < 0) {
        throw StateError('Cloud returned an invalid purchase order line.');
      }
      // A draft restated on another device (or by an older app) can give
      // a product a new line id. Drop the superseded, unreceived local line
      // for that product so the one-line-per-product key holds.
      await txn.delete(
        'purchase_order_lines',
        where:
            'order_id = ? AND product_id = ? AND id <> ? '
            'AND received_milliunits = 0',
        whereArgs: [orderId, productId, id],
      );
      final incoming = {
        'id': id,
        'order_id': orderId,
        'product_id': productId,
        'line_no': _nullableInt(row['line_no']) ?? 0,
        'description': _str(row['description']),
        'ordered_milliunits': ordered,
        'received_milliunits': received,
        'unit_cost_minor_units': cost,
      };
      await _save(txn, 'purchase_order_lines', incoming, (old) => {
        'ordered_milliunits': incoming['ordered_milliunits'],
        'unit_cost_minor_units': incoming['unit_cost_minor_units'],
        'description': incoming['description'],
        'line_no': incoming['line_no'],
        'received_milliunits': max(
          old['received_milliunits'] as int,
          received,
        ),
      });
      count++;
    }
    return count;
  }

  /// Posted receipts and their lines are immutable: insert-or-ignore is
  /// the whole apply. The stock effect arrives separately through the
  /// stock_movements feed (cloud_seq watermark) — never re-applied here.
  Future<int> _applyPurchaseReceipts(
    Transaction txn,
    List<Map<String, dynamic>> receipts,
    List<Map<String, dynamic>> lines,
  ) async {
    var count = 0;
    for (final row in receipts) {
      final id = _str(row['id']);
      final orderId = _str(row['order_id']);
      final storeId = _str(row['store_id']);
      final receivedBy = _str(row['received_by']);
      final receivedAt = _localIso(row['received_at']);
      if (id == null ||
          orderId == null ||
          storeId == null ||
          receivedBy == null ||
          receivedAt == null) {
        throw StateError('Cloud returned an invalid purchase receipt.');
      }
      await _ensureUser(txn, receivedBy);
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO purchase_receipts (
          id, order_id, store_id, destination_override_reason, notes,
          received_by, received_at, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ''',
        [
          id,
          orderId,
          storeId,
          _str(row['destination_override_reason']),
          _str(row['notes']),
          receivedBy,
          receivedAt,
          _localIso(row['created_at']) ?? receivedAt,
        ],
      );
      count++;
    }
    for (final row in lines) {
      final id = _str(row['id']);
      final receiptId = _str(row['receipt_id']);
      final orderLineId = _str(row['order_line_id']);
      final productId = _str(row['product_id']);
      final qty = _nullableInt(row['quantity_milliunits']);
      final cost = _nullableInt(row['unit_cost_minor_units']);
      if (id == null ||
          receiptId == null ||
          orderLineId == null ||
          productId == null ||
          qty == null ||
          qty <= 0 ||
          cost == null ||
          cost < 0) {
        throw StateError('Cloud returned an invalid receipt line.');
      }
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO purchase_receipt_lines (
          id, receipt_id, order_line_id, product_id,
          quantity_milliunits, unit_cost_minor_units
        ) VALUES (?, ?, ?, ?, ?, ?)
      ''',
        [id, receiptId, orderLineId, productId, qty, cost],
      );
      count++;
    }
    return count;
  }

  /// Direct purchases and their lines are immutable once posted:
  /// insert-or-ignore is the whole apply. The stock effect arrives
  /// separately through the stock_movements feed (cloud_seq watermark) —
  /// never re-applied here.
  Future<int> _applyDirectPurchases(
    Transaction txn,
    List<Map<String, dynamic>> purchases,
    List<Map<String, dynamic>> lines,
  ) async {
    var count = 0;
    for (final row in purchases) {
      final id = _str(row['id']);
      final storeId = _str(row['store_id']);
      final method = _str(row['payment_method']);
      final purchasedBy = _str(row['purchased_by']);
      final purchasedAt = _localIso(row['purchased_at']);
      if (id == null ||
          storeId == null ||
          method == null ||
          !{'CASH', 'BANK', 'LOAN'}.contains(method) ||
          purchasedBy == null ||
          purchasedAt == null) {
        throw StateError('Cloud returned an invalid direct purchase.');
      }
      await _ensureUser(txn, purchasedBy);
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO direct_purchases (
          id, store_id, payment_method, notes, status,
          purchased_by, purchased_at, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ''',
        [
          id,
          storeId,
          method,
          _str(row['notes']),
          _str(row['status']) ?? 'POSTED',
          purchasedBy,
          purchasedAt,
          _localIso(row['created_at']) ?? purchasedAt,
        ],
      );
      if (!await _hasPending(txn, 'direct_purchase', id) &&
          !await _hasPendingPurchaseVoid(txn, id)) {
        await txn.update(
          'direct_purchases',
          {
            'status': _str(row['status']) ?? 'POSTED',
            'void_status': _str(row['void_status']),
            'void_request_id': _str(row['void_request_id']),
            'void_reason': _str(row['void_reason']),
            'void_requested_by': _str(row['void_requested_by']),
            'void_requested_at': _localIso(row['void_requested_at']),
            'void_decided_by': _str(row['void_decided_by']),
            'void_decided_at': _localIso(row['void_decided_at']),
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        // Voided here without a connection while somebody else edited it: the
        // cloud took the edited goods out, so this device's guess goes.
        if (row['status'] == 'VOIDED') await _dropOwnMovements(txn, 'pv-$id');
      }
      // An edited purchase pulls its replacement wholesale.
      // When the pulled header's edit_count is greater than the local one,
      // another device's edit landed: drop the local lines (their ids are
      // obsolete — the replacement lines below carry device-generated ids)
      // and stamp the header (store, notes, edit bookkeeping).
      final pulledEditCount = _nullableInt(row['edit_count']) ?? 0;
      final localRows = await txn.query(
        'direct_purchases',
        columns: ['edit_count'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      final localEditCount =
          (localRows.firstOrNull?['edit_count'] as num?)?.toInt() ?? 0;
      // An edit of this device that still waits builds on the older one. If the
      // cloud refuses it, [undoRefused] goes back and the cloud sends again.
      if (pulledEditCount >= localEditCount &&
          !await _hasPendingPurchaseEdit(txn, id)) {
        if (pulledEditCount > localEditCount) {
          await txn.delete(
            'direct_purchase_lines',
            where: 'purchase_id = ?',
            whereArgs: [id],
          );
        }
        await txn.rawUpdate(
          '''
          UPDATE direct_purchases
             SET store_id = ?, notes = ?, edited_at = ?, edit_count = ?
           WHERE id = ?
        ''',
          [
            storeId,
            _str(row['notes']),
            _localIso(row['edited_at']),
            pulledEditCount,
            id,
          ],
        );
      }
      count++;
    }
    for (var i = 0; i < lines.length; i++) {
      final row = lines[i];
      final id = _str(row['id']);
      final purchaseId = _str(row['purchase_id']);
      final productId = _str(row['product_id']);
      final productName = _str(row['product_name']);
      final unit = _str(row['unit']);
      final qty = _nullableInt(row['quantity_milliunits']);
      final cost = _nullableInt(row['unit_cost_minor_units']);
      final unitFactor = _nullableInt(row['unit_factor_milliunits']);
      final lineNo = _nullableInt(row['line_no']);
      if (id == null ||
          purchaseId == null ||
          productId == null ||
          productName == null ||
          unit == null ||
          qty == null ||
          qty <= 0 ||
          cost == null ||
          cost < 0 ||
          lineNo == null ||
          lineNo <= 0) {
        throw StateError('Cloud returned an invalid purchase line.');
      }
      // The line foreign-keys its purchase header; `direct_purchases` is
      // walked before this table. A header that has not landed stops the
      // page here so the line is retried, never ignored past the cursor.
      if (!await _exists(txn, 'direct_purchases', purchaseId)) {
        _noteOrphan('direct_purchase_lines', i, row);
        break;
      }
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO direct_purchase_lines (
          id, purchase_id, line_no, product_id, product_name, unit,
          quantity_milliunits, unit_cost_minor_units, unit_factor_milliunits,
          workers_price_minor_units
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
        [
          id,
          purchaseId,
          lineNo,
          productId,
          productName,
          unit,
          qty,
          cost,
          unitFactor,
          _nullableInt(row['workers_price_minor_units']),
        ],
      );
      // An edit carries no item name: the cloud's line replaces the guess of
      // the device that made it. An edit always makes new line ids.
      await txn.update(
        'direct_purchase_lines',
        {
          'product_name': productName,
          'unit': unit,
          'quantity_milliunits': qty,
          'unit_cost_minor_units': cost,
          'unit_factor_milliunits': unitFactor,
          'workers_price_minor_units': _nullableInt(
            row['workers_price_minor_units'],
          ),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      count++;
    }
    return count;
  }

  /// A purchase, its lines and its edits come in separate pages, so an edit
  /// made in between left the old lines beside the new ones, or none. The edit
  /// itself says which lines count.
  Future<void> _linesOfLastEdit(Transaction txn, String purchaseId) async {
    final edit = await txn.rawQuery(
      'SELECT r.new_lines_json FROM direct_purchases p '
      'JOIN purchase_revisions r '
      'ON r.purchase_id = p.id AND r.revision_no = p.edit_count '
      'WHERE p.id = ?',
      [purchaseId],
    );
    if (edit.length != 1 || await _hasPendingPurchaseEdit(txn, purchaseId)) {
      return;
    }
    final lines = [
      for (final l in jsonDecode(edit.single['new_lines_json'] as String) as List)
        l as Map,
    ];
    if (lines.isEmpty || lines.any((l) => l['id'] is! String)) return;
    await txn.delete(
      'direct_purchase_lines',
      where: 'purchase_id = ? '
          'AND id NOT IN (${List.filled(lines.length, '?').join(', ')})',
      whereArgs: [purchaseId, for (final l in lines) l['id']],
    );
    for (final l in lines) {
      if (await _exists(txn, 'direct_purchase_lines', l['id'] as String) ||
          !await _exists(txn, 'products', '${l['product_id']}')) {
        continue;
      }
      await txn.insert('direct_purchase_lines', {
        'purchase_id': purchaseId,
        for (final column in const [
          'id',
          'line_no',
          'product_id',
          'product_name',
          'unit',
          'quantity_milliunits',
          'unit_cost_minor_units',
          'unit_factor_milliunits',
          'workers_price_minor_units',
        ])
          column: l[column],
      });
    }
  }

  /// Append-only purchase-edit revisions, one row per id. The
  /// cloud's lines replace this device's guess. The
  /// revision foreign-keys its purchase header; an orphan stops the page
  /// so the row is retried, never skipped past the cursor.
  Future<int> _applyPurchaseRevisions(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      final purchaseId = _str(row['purchase_id']);
      final revisionNo = _nullableInt(row['revision_no']);
      final oldJson = row['old_lines_json'];
      final newJson = row['new_lines_json'];
      final editedBy = _str(row['edited_by']);
      final createdAt = _localIso(row['created_at']);
      if (id == null ||
          purchaseId == null ||
          revisionNo == null ||
          oldJson == null ||
          newJson == null ||
          editedBy == null ||
          createdAt == null) {
        throw StateError('Cloud returned an invalid purchase revision.');
      }
      if (!await _exists(txn, 'direct_purchases', purchaseId) ||
          // As for sales: asked for again once the edit made here is answered.
          (!await _exists(txn, 'purchase_revisions', id) &&
              await _hasPendingPurchaseEdit(txn, purchaseId))) {
        _noteOrphan('purchase_revisions', i, row);
        break;
      }
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO purchase_revisions (
          id, purchase_id, revision_no, old_lines_json, new_lines_json,
          old_store_id, new_store_id, edited_by, created_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
        [
          id,
          purchaseId,
          revisionNo,
          jsonEncode(oldJson),
          jsonEncode(newJson),
          _str(row['old_store_id']),
          _str(row['new_store_id']),
          editedBy,
          createdAt,
        ],
      );
      await txn.update(
        'purchase_revisions',
        {
          'old_lines_json': jsonEncode(oldJson),
          'new_lines_json': jsonEncode(newJson),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      count++;
    }
    return count;
  }

  /// The append-only workers' pay ledger. INSERT OR IGNORE by
  /// id; the deterministic entry ids mean the device row and its server
  /// copy are the same row, so a replay never double-counts.
  /// True while this device's own void request or owner decision on the
  /// purchase has not reached the server: the pulled row is still the old one.
  Future<bool> _hasPendingSaleEdit(Transaction txn, String saleId) async =>
      (await txn.rawQuery(
        "SELECT 1 FROM sync_outbox o JOIN sale_revisions r ON r.id = o.entity_id "
        "WHERE o.entity_type = 'sale_edit' AND o.synced_at IS NULL "
        'AND r.sale_id = ? LIMIT 1',
        [saleId],
      )).isNotEmpty;

  Future<bool> _hasPendingPurchaseEdit(
    Transaction txn,
    String purchaseId,
  ) async =>
      (await txn.rawQuery(
        'SELECT 1 FROM sync_outbox o JOIN purchase_revisions r '
        "ON r.id = o.entity_id WHERE o.entity_type = 'purchase_edit' "
        "AND o.synced_at IS NULL AND COALESCE(o.status, '') <> 'quarantined' "
        'AND r.purchase_id = ? LIMIT 1',
        [purchaseId],
      )).isNotEmpty;

  Future<bool> _hasPendingPurchaseVoid(Transaction txn, String id) async {
    final rows = await txn.query(
      'direct_purchases',
      columns: const ['void_request_id'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    final requestId = rows.firstOrNull?['void_request_id'] as String?;
    if (requestId != null &&
        await _hasPending(txn, SyncEntities.purchaseVoidRequest, requestId)) {
      return true;
    }
    try {
      return (await PendingOwnerActions.load(txn)).any(
        (a) =>
            PendingOwnerActions.purchaseKinds.contains(a.kind) &&
            (a.targetId == id || a.targetId == requestId),
      );
    } on PendingOwnerActionsCorrupt {
      return true;
    }
  }

  Future<int> _applyWorkersPayEntries(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      final kind = _str(row['kind']);
      final amount = _nullableInt(row['amount_minor_units']);
      final createdBy = _str(row['created_by']);
      final createdAt = _localIso(row['created_at']);
      if (id == null ||
          kind == null ||
          !{
            'PURCHASE',
            'PURCHASE_EDIT',
            'BULK_LOAD',
            'BULK_RETURN',
            'PAYOUT',
            'PAYOUT_VOID',
          }.contains(kind) ||
          amount == null ||
          createdBy == null ||
          createdAt == null) {
        throw StateError('Cloud returned an invalid workers pay entry.');
      }
      await _ensureUser(txn, createdBy);
      // A void made here did not know of an edit on another device.
      final incoming = {
        'id': id,
        'kind': kind,
        'source_id': _str(row['source_id']),
        'amount_minor_units': amount,
        'note': _str(row['note']),
        'created_by': createdBy,
        'created_at': createdAt,
      };
      // Two devices can write the same entry; the server kept one of them.
      await _save(txn, 'workers_pay_entries', incoming, (old) => incoming);
      if (id.startsWith('wp:pedit:')) {
        await _fitPurchaseVoidPay(txn, incoming['source_id'] as String?);
      }
      count++;
    }
    return count;
  }

  /// A void made here did not know of edit [revisionId] of another device. When
  /// that edit left no workers' pay, the cloud has no row for the void at all,
  /// so this device works its own row out again.
  Future<void> _fitPurchaseVoidPay(Transaction txn, String? revisionId) async {
    final edit = await txn.query(
      'purchase_revisions',
      columns: ['purchase_id'],
      where: 'id = ?',
      whereArgs: [revisionId],
    );
    if (edit.isEmpty) return;
    final purchaseId = edit.single['purchase_id'];
    final own = ['wp:pvoid:$purchaseId'];
    await txn.rawUpdate(
      'UPDATE workers_pay_entries SET amount_minor_units = '
      '(SELECT -COALESCE(SUM(w.amount_minor_units), 0) '
      'FROM workers_pay_entries w '
      "WHERE (w.kind = 'PURCHASE' AND w.source_id = ?1) "
      "OR (w.kind = 'PURCHASE_EDIT' AND w.source_id IN "
      '(SELECT id FROM purchase_revisions WHERE purchase_id = ?1))) '
      'WHERE id = ?2',
      [purchaseId, ...own],
    );
    await txn.delete(
      'workers_pay_entries',
      where: 'id = ? AND amount_minor_units = 0',
      whereArgs: own,
    );
  }

  /// Stock operation headers. DRAFT -> POSTED/CANCELLED is the only legal
  /// transition, so a replayed older payload can never reopen or undo a
  /// posted operation; POSTED and CANCELLED are terminal locally just as
  /// they are on the server.
  Future<int> _applyStockOperations(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (final row in rows) {
      final id = _str(row['id']);
      final kind = _str(row['kind']);
      final status = _str(row['status']);
      final storeId = _str(row['store_id']);
      if (id == null ||
          storeId == null ||
          !{
            'ADJUSTMENT',
            'TRANSFER',
            'STOCKTAKE',
            'PURCHASE_RECEIPT',
          }.contains(kind) ||
          !{'DRAFT', 'POSTED', 'CANCELLED'}.contains(status)) {
        throw StateError('Cloud returned an invalid stock operation.');
      }
      final toStoreId = _str(row['to_store_id']);
      final createdBy = _str(row['created_by']);
      if (createdBy != null) await _ensureUser(txn, createdBy);
      final pending = await _hasPending(txn, SyncEntities.stockOperation, id);
      final incoming = {
        'id': id,
        'kind': kind,
        'status': status,
        'store_id': storeId,
        'to_store_id': toStoreId,
        'notes': _str(row['notes']),
        'created_by': createdBy ?? '',
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'posted_at': _localIso(row['posted_at']),
        'source_kind': _str(row['source_kind']),
        'source_id': _str(row['source_id']),
      };
      await _save(txn, 'stock_operations', incoming, (old) => {
        'status': pending ? old['status'] : status,
        'notes': incoming['notes'],
        'posted_at': old['posted_at'] ?? incoming['posted_at'],
        'source_kind': old['source_kind'] ?? incoming['source_kind'],
        'source_id': old['source_id'] ?? incoming['source_id'],
      });
      count++;
    }
    return count;
  }

  /// Stocktake count lines are immutable once written — insert-or-ignore is
  /// the whole apply.
  Future<int> _applyStocktakeLines(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final operationId = _str(row['operation_id']);
      final productId = _str(row['product_id']);
      final counted = _nullableInt(row['counted_milliunits']);
      final system = _nullableInt(row['system_milliunits']);
      if (operationId == null ||
          productId == null ||
          counted == null ||
          counted < 0 ||
          system == null ||
          system < 0) {
        throw StateError('Cloud returned an invalid stocktake line.');
      }
      // The count line foreign-keys its stocktake header; `stock_operations`
      // is walked before this table. A header that has not landed stops the
      // page here so the line is retried, never silently ignored past it.
      if (!await _exists(txn, 'stock_operations', operationId)) {
        _noteOrphan(table, i, row);
        break;
      }
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO stocktake_lines (
          operation_id, product_id, counted_milliunits, system_milliunits
        ) VALUES (?, ?, ?, ?)
      ''',
        [operationId, productId, counted, system],
      );
      count++;
    }
    return count;
  }

  /// One cloud movement produced by a stock operation (`{opId}:mv:{seq}`;
  /// faktur goods write `{takeId}:{seq}`, a purchase edit `{purchaseId}:edit:…`).
  /// Same watermark discipline as sale movements: the cloud_seq feed
  /// advances `cloud_on_hand_milliunits` exactly once per sequence, and a
  /// matching local PENDING row (this device's own queued write) is
  /// reconciled to APPLIED instead of duplicated.
  /// Returns null when the movement's parent has not landed: the caller
  /// stops the page at that row so the feed is retried, never skipped past.
  Future<int?> _applyOperationMovement(
    Transaction txn,
    Map<String, dynamic> row,
    int rowIndex,
  ) async {
    final id = _str(row['id']);
    final operationId = _str(row['operation_id']);
    final kind = _str(row['kind']);
    final storeId = _str(row['store_id']);
    final productId = _str(row['product_id']);
    final quantity = _nullableInt(row['quantity_milliunits']);
    final cloudSeq = _nullableInt(row['cloud_seq']);
    if (id == null ||
        operationId == null ||
        storeId == null ||
        productId == null ||
        quantity == null ||
        quantity <= 0 ||
        cloudSeq == null ||
        cloudSeq <= 0 ||
        _str(row['status']) != 'APPLIED' ||
        // A sale edit that drops a line takes over that line's own movement.
        !(id.startsWith('$operationId:') || id.startsWith('stock:')) ||
        !const {
          'ADJUSTMENT_IN',
          'ADJUSTMENT_OUT',
          'TRANSFER_OUT',
          'TRANSFER_IN',
          'STOCKTAKE_IN',
          'STOCKTAKE_OUT',
          'PURCHASE_RECEIPT',
          'SALE_RETURN',
        }.contains(kind)) {
      throw StateError('Cloud returned an invalid stock operation movement.');
    }
    final ops = await txn.query(
      'stock_operations',
      columns: const ['id'],
      where: 'id = ?',
      whereArgs: [operationId],
      limit: 1,
    );
    if (ops.isEmpty) {
      _noteOrphan('stock_movements', rowIndex, row);
      return null;
    }
    var stockRows = await txn.query(
      'store_inventory',
      columns: const ['id', 'cloud_on_hand_milliunits', 'movement_sync_seq'],
      where: 'store_id = ? AND product_id = ?',
      orderBy: 'deleted_at IS NOT NULL', // a closed store still has a past
      whereArgs: [storeId, productId],
      limit: 1,
    );
    if (stockRows.isEmpty &&
        (kind == 'TRANSFER_IN' || kind == 'PURCHASE_RECEIPT')) {
      // A transfer destination may never have been stocked on this device.
      // The cloud apply creates the row inheriting the source reorder
      // threshold; mirror that here so the movement has somewhere to land.
      final opRows = await txn.query(
        'stock_operations',
        columns: const ['store_id'],
        where: 'id = ?',
        whereArgs: [operationId],
        limit: 1,
      );
      var reorder = 0;
      if (opRows.isNotEmpty) {
        final source = await txn.query(
          'store_inventory',
          columns: const ['reorder_milliunits'],
          where: 'store_id = ? AND product_id = ?',
          orderBy: 'deleted_at IS NOT NULL', // a closed store still has a past
          whereArgs: [opRows.single['store_id'], productId],
          limit: 1,
        );
        reorder = _int(
          source.isEmpty ? null : source.single['reorder_milliunits'],
        );
      }
      final now = _nowIso();
      await txn.rawInsert(
        '''
        INSERT OR IGNORE INTO store_inventory (
          id, store_id, product_id, on_hand_milliunits,
          cloud_on_hand_milliunits, reorder_milliunits, movement_sync_seq,
          created_at, updated_at, deleted_at
        ) VALUES (?, ?, ?, 0, 0, ?, 0, ?, ?, NULL)
      ''',
        ['si-pull-$storeId-$productId', storeId, productId, reorder, now, now],
      );
      stockRows = await txn.query(
        'store_inventory',
        columns: const ['id', 'cloud_on_hand_milliunits', 'movement_sync_seq'],
        where: 'store_id = ? AND product_id = ?',
        orderBy: 'deleted_at IS NOT NULL', // a closed store still has a past
        whereArgs: [storeId, productId],
        limit: 1,
      );
    }
    if (stockRows.isEmpty) {
      _noteOrphan('stock_movements', rowIndex, row);
      return null;
    }
    final stockId = stockRows.single['id'] as String;
    final watermark = _int(stockRows.single['movement_sync_seq']);
    final cloudOnHand = _int(stockRows.single['cloud_on_hand_milliunits']);
    // The cloud numbers a purchase edit's movements itself. This device's own
    // waiting row for the same goods is that movement, not a second one.
    if (!await _exists(txn, 'stock_movements', id)) {
      final own = await txn.query(
        'stock_movements',
        columns: const ['id'],
        where:
            'operation_id = ? AND kind = ? AND store_id = ? '
            "AND product_id = ? AND quantity_milliunits = ? "
            "AND cloud_seq IS NULL AND status = 'PENDING'",
        whereArgs: [operationId, kind, storeId, productId, quantity],
        limit: 1,
      );
      if (own.isNotEmpty) {
        await txn.update(
          'stock_movements',
          {'id': id},
          where: 'id = ?',
          whereArgs: [own.single['id']],
        );
      }
    }
    final existing = await txn.query(
      'stock_movements',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (existing.isNotEmpty) {
      final local = existing.single;
      final localSeq = _nullableInt(local['cloud_seq']);
      // A sale edit or its void made on this device has no operation yet.
      final localOperation = local['operation_id'];
      if (localSeq != null &&
          ((localOperation != null && localOperation != operationId) ||
              local['kind'] != kind ||
              local['store_id'] != storeId ||
              local['product_id'] != productId ||
              _int(local['quantity_milliunits']) != quantity ||
              localSeq != cloudSeq)) {
        throw StateError('Stock movement $id has conflicting immutable data.');
      }
    }
    if (cloudSeq > watermark) {
      final nextCloud = cloudOnHand + _movementDelta(kind!, quantity);
      if (nextCloud < 0) {
        throw StateError(
          'Cloud movement $id would corrupt the stock baseline.',
        );
      }
      final changed = await txn.update(
        'store_inventory',
        {
          'cloud_on_hand_milliunits': nextCloud,
          'movement_sync_seq': cloudSeq,
          'updated_at': _nowIso(),
        },
        where: 'id = ? AND movement_sync_seq = ?',
        whereArgs: [stockId, watermark],
      );
      if (changed != 1) {
        throw StateError('Local stock changed while applying movement $id.');
      }
    }
    final values = <String, Object?>{
      'id': id,
      'sale_id': null,
      'sale_item_id': null,
      'operation_id': operationId,
      'kind': kind,
      'store_id': storeId,
      'product_id': productId,
      'quantity_milliunits': quantity,
      'unit_cost_mm': _nullableInt(row['unit_cost_mm']),
      'occurred_at': _localIso(row['occurred_at']) ?? _nowIso(),
      'created_at': _localIso(row['created_at']) ?? _nowIso(),
      'created_by': _str(row['created_by']),
      'cloud_seq': cloudSeq,
      'status': 'APPLIED',
    };
    final actor = values['created_by'] as String?;
    if (actor != null) await _ensureUser(txn, actor);
    if (existing.isNotEmpty) {
      await _takeCloudMovement(txn, existing.single, {
        'operation_id': operationId,
        'kind': kind,
        'store_id': storeId,
        'product_id': productId,
        'quantity_milliunits': quantity,
        'status': 'APPLIED',
        // Two people may have finished the same count.
        'created_by': ?actor,
        'cloud_seq': cloudSeq,
        // The cloud's average knows the purchases of every device.
        'unit_cost_mm': ?_nullableInt(row['unit_cost_mm']),
      });
    } else {
      await txn.insert('stock_movements', values);
    }
    await _recomputeProjectedStock(txn, storeId, productId);
    return existing.isEmpty ? 1 : 0;
  }

  /// This device guessed the movement while it had no connection; the cloud
  /// decided it. They differ when somebody else changed the sale meanwhile.
  Future<void> _takeCloudMovement(
    Transaction txn,
    Map<String, Object?> local,
    Map<String, Object?> cloud,
  ) async {
    await txn.update(
      'stock_movements',
      cloud,
      where: 'id = ?',
      whereArgs: [local['id']],
    );
    if (local['store_id'] != cloud['store_id'] ||
        local['product_id'] != cloud['product_id']) {
      await _recomputeProjectedStock(
        txn,
        local['store_id'] as String,
        local['product_id'] as String,
      );
    }
  }

  Future<int> _applyStockMovements(
    Transaction txn,
    List<Map<String, dynamic>> rows,
  ) async {
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (_str(row['operation_id']) != null) {
        final applied = await _applyOperationMovement(txn, row, i);
        if (applied == null) break;
        count += applied;
        continue;
      }
      final id = _str(row['id']);
      final saleId = _str(row['sale_id']);
      final saleItemId = _str(row['sale_item_id']);
      final kind = _str(row['kind']);
      final storeId = _str(row['store_id']);
      final productId = _str(row['product_id']);
      final quantity = _nullableInt(row['quantity_milliunits']);
      final cloudSeq = _nullableInt(row['cloud_seq']);
      final suffix = kind == 'SALE_DEDUCTION'
          ? 'deduct'
          : kind == 'VOID_RESTORATION'
          ? 'restore'
          : null;
      if (id == null ||
          saleId == null ||
          saleItemId == null ||
          storeId == null ||
          productId == null ||
          suffix == null ||
          id != 'stock:$saleItemId:$suffix' ||
          quantity == null ||
          quantity <= 0 ||
          cloudSeq == null ||
          cloudSeq <= 0 ||
          _str(row['status']) != 'APPLIED') {
        throw StateError('Cloud returned an invalid applied stock movement.');
      }

      final lines = await txn.query(
        'sale_items',
        columns: const ['sale_id', 'product_id', 'stock_store_id'],
        where: 'id = ?',
        whereArgs: [saleItemId],
        limit: 1,
      );
      if (lines.isEmpty) {
        // The sale line has not landed yet — stop the feed here so this
        // movement is retried once `sale_items` catches up.
        _noteOrphan('stock_movements', i, row);
        break;
      }
      if (lines.single['sale_id'] != saleId ||
          lines.single['product_id'] != productId ||
          (kind == 'SALE_DEDUCTION' &&
              lines.single['stock_store_id'] != storeId)) {
        throw StateError('Stock movement $id does not match its sale line.');
      }
      final stock = await txn.query(
        'store_inventory',
        columns: const ['id', 'cloud_on_hand_milliunits', 'movement_sync_seq'],
        where: 'store_id = ? AND product_id = ?',
        orderBy: 'deleted_at IS NOT NULL', // a closed store still has a past
        whereArgs: [storeId, productId],
        limit: 1,
      );
      if (stock.isEmpty) {
        _noteOrphan('stock_movements', i, row);
        break;
      }
      final stockId = stock.single['id'] as String;
      final watermark = _int(stock.single['movement_sync_seq']);
      final cloudOnHand = _int(stock.single['cloud_on_hand_milliunits']);
      final existing = await txn.query(
        'stock_movements',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      final values = <String, Object?>{
        'id': id,
        'sale_id': saleId,
        'sale_item_id': saleItemId,
        'kind': kind,
        'store_id': storeId,
        'product_id': productId,
        'quantity_milliunits': quantity,
        'unit_cost_mm': _nullableInt(row['unit_cost_mm']),
        'occurred_at': _localIso(row['occurred_at']) ?? _nowIso(),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'created_by': _str(row['created_by']),
        'cloud_seq': cloudSeq,
        'status': 'APPLIED',
      };
      final actor = values['created_by'] as String?;
      if (actor != null) await _ensureUser(txn, actor);

      if (existing.isNotEmpty) {
        final local = existing.single;
        final localSeq = _nullableInt(local['cloud_seq']);
        if (localSeq != null &&
            (local['sale_id'] != saleId ||
                local['sale_item_id'] != saleItemId ||
                local['kind'] != kind ||
                local['store_id'] != storeId ||
                local['product_id'] != productId ||
                _int(local['quantity_milliunits']) != quantity ||
                localSeq != cloudSeq)) {
          throw StateError(
            'Stock movement $id has conflicting immutable data.',
          );
        }
      }

      // Only advance the authoritative balance for a sequence not already
      // covered by this stock row's watermark.
      if (cloudSeq > watermark) {
        final nextCloud = cloudOnHand + _movementDelta(kind!, quantity);
        if (nextCloud < 0 || nextCloud > 9223372036854775807) {
          throw StateError(
            'Cloud movement $id would corrupt the stock baseline.',
          );
        }
        final changed = await txn.update(
          'store_inventory',
          {
            'cloud_on_hand_milliunits': nextCloud,
            'movement_sync_seq': cloudSeq,
            'updated_at': _nowIso(),
          },
          where: 'id = ? AND movement_sync_seq = ?',
          whereArgs: [stockId, watermark],
        );
        if (changed != 1) {
          throw StateError('Local stock changed while applying movement $id.');
        }
      }

      if (existing.isNotEmpty) {
        // Matching local movement was already reflected in the visible
        // projection. Mark it APPLIED so it is no longer projected as pending.
        await _takeCloudMovement(txn, existing.single, {
          'sale_id': saleId,
          'sale_item_id': saleItemId,
          'kind': kind,
          'store_id': storeId,
          'product_id': productId,
          'quantity_milliunits': quantity,
          'status': 'APPLIED',
          'cloud_seq': cloudSeq,
          'unit_cost_mm': ?_nullableInt(row['unit_cost_mm']),
        });
      } else {
        await txn.insert('stock_movements', values);
        count++;
      }
      await _recomputeProjectedStock(txn, storeId, productId);
    }
    return count;
  }

  /// Visible stock = cloud-authoritative baseline + unacknowledged local
  /// movements + open rejected-sale reservations. Remote movements never
  /// subtract directly from an already-projected local balance. Shared with
  /// the outbox, which re-projects when the cloud refuses a stock operation.
  Future<void> _recomputeProjectedStock(
    Transaction txn,
    String storeId,
    String productId,
  ) => recomputeProjectedStock(txn, storeId, productId);

  /// Conflict feed follows sale lines and movements. Rejected movements
  /// remain rejected; OPEN/RESOLVED controls only the local reservation.
  Future<int> _applyInventoryConflicts(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var count = 0;
    final touched = <String>{};
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      final movementId = _str(row['movement_id']);
      final saleId = _str(row['sale_id']);
      final saleItemId = _str(row['sale_item_id']);
      final kind = _str(row['kind']);
      final storeId = _str(row['store_id']);
      final productId = _str(row['product_id']);
      final status = _str(row['status']);
      final requested = _nullableInt(row['requested_milliunits']);
      if (id == null ||
          movementId == null ||
          saleId == null ||
          saleItemId == null ||
          !{'SALE_DEDUCTION', 'VOID_RESTORATION'}.contains(kind) ||
          storeId == null ||
          productId == null ||
          !{'OPEN', 'RESOLVED'}.contains(status) ||
          requested == null ||
          requested <= 0) {
        throw StateError('Cloud returned an invalid inventory conflict.');
      }
      final line = await txn.query(
        'sale_items',
        columns: const ['sale_id', 'product_id', 'stock_store_id'],
        where: 'id = ?',
        whereArgs: [saleItemId],
        limit: 1,
      );
      if (line.isEmpty) {
        _noteOrphan(table, i, row);
        break;
      }
      if (line.single['sale_id'] != saleId ||
          line.single['product_id'] != productId ||
          (kind == 'SALE_DEDUCTION' &&
              line.single['stock_store_id'] != storeId)) {
        throw StateError(
          'Inventory conflict $id does not match its sale line.',
        );
      }
      final stock = await txn.query(
        'store_inventory',
        columns: const ['id'],
        where: 'store_id = ? AND product_id = ?',
        orderBy: 'deleted_at IS NOT NULL', // a closed store still has a past
        whereArgs: [storeId, productId],
        limit: 1,
      );
      if (stock.isEmpty) {
        _noteOrphan(table, i, row);
        break;
      }
      final conflictValues = <String, Object?>{
        'id': id,
        'movement_id': movementId,
        'sale_id': saleId,
        'sale_item_id': saleItemId,
        'kind': kind,
        'store_id': storeId,
        'product_id': productId,
        'requested_milliunits': requested,
        'available_milliunits': _nullableInt(row['available_milliunits']),
        'reason_code': _str(row['reason_code']) ?? 'UNKNOWN',
        'details': _str(row['details']) ?? '',
        'status': status,
        'resolution_note': _str(row['resolution_note']),
        'resolved_by': _str(row['resolved_by']),
        'resolved_at': _localIso(row['resolved_at']),
        'counted_on_hand_milliunits': _nullableInt(
          row['counted_on_hand_milliunits'],
        ),
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'received_at': _localIso(row['received_at']) ?? _nowIso(),
      };
      final existingConflict = await txn.query(
        'inventory_sync_conflicts',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (existingConflict.isEmpty) {
        await txn.insert('inventory_sync_conflicts', conflictValues);
        count++;
      } else {
        final local = existingConflict.single;
        for (final key in [
          'movement_id',
          'sale_id',
          'sale_item_id',
          'kind',
          'store_id',
          'product_id',
          'requested_milliunits',
        ]) {
          if (local[key] != conflictValues[key]) {
            throw StateError('Inventory conflict $id changed immutable data.');
          }
        }
        final changed =
            local['status'] != conflictValues['status'] ||
            local['resolution_note'] != conflictValues['resolution_note'] ||
            local['resolved_by'] != conflictValues['resolved_by'] ||
            local['resolved_at'] != conflictValues['resolved_at'] ||
            local['counted_on_hand_milliunits'] !=
                conflictValues['counted_on_hand_milliunits'];
        await txn.update(
          'inventory_sync_conflicts',
          conflictValues..remove('id'),
          where: 'id = ?',
          whereArgs: [id],
        );
        if (changed) count++;
      }
      final localMovement = await txn.query(
        'stock_movements',
        columns: const [
          'sale_id',
          'sale_item_id',
          'kind',
          'store_id',
          'product_id',
          'quantity_milliunits',
          'status',
        ],
        where: 'id = ?',
        whereArgs: [movementId],
        limit: 1,
      );
      if (localMovement.isNotEmpty) {
        final local = localMovement.single;
        if (local['sale_id'] != saleId ||
            local['sale_item_id'] != saleItemId ||
            local['kind'] != kind ||
            local['store_id'] != storeId ||
            local['product_id'] != productId ||
            _int(local['quantity_milliunits']) != requested) {
          throw StateError(
            'Inventory conflict $id does not match its local movement.',
          );
        }
        if (local['status'] == 'APPLIED') {
          throw StateError(
            'Cloud rejected movement $movementId after it was applied.',
          );
        }
        await txn.update(
          'stock_movements',
          {'status': 'REJECTED'},
          where: 'id = ?',
          whereArgs: [movementId],
        );
      } else {
        // Rejected movements are intentionally absent from the cloud's
        // applied-only stock_movements feed. Other tills still need a durable
        // local identity so the conflict and its later physical adjustment
        // can be restored/backed up without violating the local FK ledger.
        await txn.insert('stock_movements', {
          'id': movementId,
          'sale_id': saleId,
          'sale_item_id': saleItemId,
          'kind': kind,
          'store_id': storeId,
          'product_id': productId,
          'quantity_milliunits': requested,
          'occurred_at': _localIso(row['created_at']) ?? _nowIso(),
          'created_at': _localIso(row['created_at']) ?? _nowIso(),
          'created_by': null,
          'cloud_seq': null,
          'status': 'REJECTED',
        });
      }
      touched.add('$storeId|$productId');
    }
    for (final key in touched) {
      final parts = key.split('|');
      await _recomputeProjectedStock(txn, parts[0], parts[1]);
    }
    return count;
  }

  /// Applies an immutable owner-count adjustment as a new authoritative
  /// stock baseline. The shared sequence makes this safe beside movement
  /// pages, stale inventory snapshots and local offline provisional sales.
  Future<int> _applyInventoryStockAdjustments(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var count = 0;
    final touched = <String>{};
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final id = _str(row['id']);
      final conflictId = _str(row['conflict_id']);
      final movementId = _str(row['movement_id']);
      final saleId = _str(row['sale_id']);
      final saleItemId = _str(row['sale_item_id']);
      final storeId = _str(row['store_id']);
      final productId = _str(row['product_id']);
      final previous = _nullableInt(row['previous_on_hand_milliunits']);
      final counted = _nullableInt(row['counted_on_hand_milliunits']);
      final sequence = _nullableInt(row['adjustment_seq']);
      final note = _str(row['resolution_note']);
      final actorId = _str(row['created_by']);
      if (id == null ||
          conflictId == null ||
          movementId == null ||
          saleId == null ||
          saleItemId == null ||
          storeId == null ||
          productId == null ||
          previous == null ||
          previous < 0 ||
          counted == null ||
          counted < 0 ||
          sequence == null ||
          sequence <= 0 ||
          note == null ||
          note.trim().isEmpty ||
          actorId == null ||
          id != 'reconcile:$conflictId') {
        throw StateError(
          'Cloud returned an invalid physical stock adjustment.',
        );
      }

      final conflict = await txn.query(
        'inventory_sync_conflicts',
        columns: const [
          'movement_id',
          'sale_id',
          'sale_item_id',
          'store_id',
          'product_id',
          'status',
          'counted_on_hand_milliunits',
        ],
        where: 'id = ?',
        whereArgs: [conflictId],
        limit: 1,
      );
      if (conflict.isEmpty) {
        _noteOrphan(table, i, row);
        break;
      }
      if (conflict.single['movement_id'] != movementId ||
          conflict.single['sale_id'] != saleId ||
          conflict.single['sale_item_id'] != saleItemId ||
          conflict.single['store_id'] != storeId ||
          conflict.single['product_id'] != productId ||
          conflict.single['status'] != 'RESOLVED' ||
          _nullableInt(conflict.single['counted_on_hand_milliunits']) !=
              counted) {
        throw StateError(
          'Stock adjustment $id does not match its resolved conflict.',
        );
      }

      final line = await txn.query(
        'sale_items',
        columns: const ['sale_id', 'product_id'],
        where: 'id = ?',
        whereArgs: [saleItemId],
        limit: 1,
      );
      if (line.isEmpty) {
        _noteOrphan(table, i, row);
        break;
      }
      if (line.single['sale_id'] != saleId ||
          line.single['product_id'] != productId) {
        throw StateError('Stock adjustment $id does not match its sale line.');
      }

      final stock = await txn.query(
        'store_inventory',
        columns: const ['id', 'cloud_on_hand_milliunits', 'movement_sync_seq'],
        where: 'store_id = ? AND product_id = ? AND deleted_at IS NULL',
        whereArgs: [storeId, productId],
        limit: 1,
      );
      if (stock.isEmpty) {
        _noteOrphan(table, i, row);
        break;
      }

      final existing = await txn.query(
        'inventory_stock_adjustments',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      final values = <String, Object?>{
        'id': id,
        'conflict_id': conflictId,
        'movement_id': movementId,
        'sale_id': saleId,
        'sale_item_id': saleItemId,
        'store_id': storeId,
        'product_id': productId,
        'previous_on_hand_milliunits': previous,
        'counted_on_hand_milliunits': counted,
        'adjustment_seq': sequence,
        'resolution_note': note,
        'created_by': actorId,
        'created_at': _localIso(row['created_at']) ?? _nowIso(),
        'received_at': _localIso(row['received_at']) ?? _nowIso(),
      };
      await _ensureUser(txn, actorId);

      if (existing.isNotEmpty) {
        final local = existing.single;
        for (final key in [
          'conflict_id',
          'movement_id',
          'sale_id',
          'sale_item_id',
          'store_id',
          'product_id',
          'previous_on_hand_milliunits',
          'counted_on_hand_milliunits',
          'adjustment_seq',
          'resolution_note',
          'created_by',
        ]) {
          if (local[key] != values[key]) {
            throw StateError(
              'Physical stock adjustment $id changed immutable data.',
            );
          }
        }
      } else {
        await txn.insert('inventory_stock_adjustments', values);
        count++;
      }

      final watermark = _int(stock.single['movement_sync_seq']);
      if (sequence > watermark) {
        final changed = await txn.update(
          'store_inventory',
          {
            'cloud_on_hand_milliunits': counted,
            'movement_sync_seq': sequence,
            'updated_at': _nowIso(),
          },
          where: 'id = ? AND movement_sync_seq = ? AND deleted_at IS NULL',
          whereArgs: [stock.single['id'], watermark],
        );
        if (changed != 1) {
          throw StateError('Stock changed while applying adjustment $id.');
        }
      }
      touched.add('$storeId|$productId');
    }

    for (final key in touched) {
      final parts = key.split('|');
      await _recomputeProjectedStock(txn, parts[0], parts[1]);
    }
    return count;
  }

  /// Product photos: one BLOB row per product, applied cloud-wins on
  /// `updated_at` exactly like the other mutable master rows. A cloud
  /// tombstone (`deleted_at` set) removes the local bytes; a pending local
  /// `product_image` outbox entry always wins over the cloud copy.
  Future<int> _applyProductImages(
    Transaction txn,
    List<Map<String, dynamic>> rows,
    String table,
  ) async {
    var count = 0;
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      final productId = _str(row['product_id']);
      if (productId == null || productId.isEmpty) continue;
      // The photo is meaningless without its product; products are walked
      // before this table. A product that has not landed stops the page at
      // this row so the image is retried, never skipped past the cursor.
      if (!await _exists(txn, 'products', productId)) {
        _noteOrphan(table, i, row);
        break;
      }
      // The image identity comes from the payload; a row without one is the
      // item's only image, 'primary'.
      final imageId = _str(row['image_id']) ?? 'primary';
      final sortOrder = _int(row['sort_order']);

      final deletedAt = _localIso(row['deleted_at']);
      final imageEntityId = '${productId}:${imageId}';
      if (deletedAt != null) {
        if (await _hasPending(txn, 'product_image', productId) ||
            await _hasPending(txn, 'product_image', imageEntityId) ||
            (imageId != productId &&
                await _hasPending(txn, 'product_image', imageId))) {
          continue;
        } // Newest-wins like the upload path: a stale tombstone must not
        // delete a newer local/cloud image.
        final tombUpdated =
            _localIso(row['updated_at']) ??
            _localIso(row['created_at']) ??
            deletedAt;
        final local = await txn.query(
          'product_images',
          columns: const ['updated_at'],
          where: 'product_id = ? AND image_id = ?',
          whereArgs: [productId, imageId],
          limit: 1,
        );
        if (local.isNotEmpty &&
            !_outdated(local.first['updated_at'], tombUpdated)) {
          continue;
        }
        // Keep a version marker: jpeg_bytes is emptied but updated_at is
        // stamped with the tombstone's version, so a replayed older upload
        // (T2 < T3) hits the newest-wins guard below instead of resurrecting
        // the image, while a genuinely newer upload (T4) still restores it.
        // When no local row exists yet, INSERT the marker — otherwise the
        // missing row would let a stale replayed upload create the image.
        await _safely(txn, () async {
          final updated = await txn.update(
            'product_images',
            {'jpeg_bytes': Uint8List(0), 'updated_at': tombUpdated},
            where: 'product_id = ? AND image_id = ?',
            whereArgs: [productId, imageId],
          );
          if (updated == 0) {
            await txn.insert('product_images', {
              'product_id': productId,
              'image_id': imageId,
              'sort_order': sortOrder,
              'jpeg_bytes': Uint8List(0),
              'created_at': _localIso(row['created_at']) ?? tombUpdated,
              'updated_at': tombUpdated,
            });
          }
        });
        continue;
      }

      final imageData = _str(row['image_data']);
      if (imageData == null || imageData.isEmpty) continue;
      final List<int> bytes;
      try {
        bytes = base64Decode(imageData);
      } on FormatException {
        continue; // malformed payload — skip the row, never the page
      }
      if (bytes.isEmpty) continue;
      final updatedAt =
          _localIso(row['updated_at']) ??
          _localIso(row['created_at']) ??
          _nowIso();
      final createdAt = _localIso(row['created_at']) ?? _nowIso();

      // A queued local write of this image (by product id or by image id) wins over the cloud copy.
      if (await _hasPending(txn, 'product_image', productId) ||
          await _hasPending(txn, 'product_image', imageEntityId) ||
          (imageId != productId &&
              await _hasPending(txn, 'product_image', imageId))) {
        continue;
      }
      final local = await txn.query(
        'product_images',
        columns: const ['updated_at'],
        where: 'product_id = ? AND image_id = ?',
        whereArgs: [productId, imageId],
        limit: 1,
      );
      if (local.isNotEmpty &&
          !_outdated(local.first['updated_at'], updatedAt)) {
        continue;
      }
      await _safely(txn, () async {
        await txn.insert('product_images', {
          'product_id': productId,
          'image_id': imageId,
          'sort_order': sortOrder,
          'jpeg_bytes': bytes,
          'created_at': createdAt,
          'updated_at': updatedAt,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      });
      count++;
    }
    return count;
  }

  /// True when the row already here was last touched at or before [incoming],
  /// so the incoming copy is the newer one. Both sides are the local naive ISO
  /// form ([_localIso] has already converted the cloud's `timestamptz`), which
  /// sorts as text.
  static bool _outdated(Object? local, Object? incoming) {
    if (incoming == null) return false;
    final here = '$local';
    if (here.isEmpty) return true;
    return here.compareTo('$incoming') <= 0;
  }

  Future<bool> _codeTaken(Transaction txn, String code, String id) async {
    final rows = await txn.query(
      'products',
      columns: const ['id'],
      where: 'code = ? AND id <> ?',
      whereArgs: [code, id],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  // ---------------------------------------------------------------------------
  // Helpers.
  // ---------------------------------------------------------------------------

  /// Writes [incoming], or what [change] makes of the row already kept here.
  /// Not `ON CONFLICT DO UPDATE`: Android 10 and older can not read that.
  Future<void> _save(
    Transaction txn,
    String table,
    Map<String, Object?> incoming,
    Map<String, Object?> Function(Map<String, Object?> old) change,
  ) async {
    final old = await txn.query(
      table,
      where: 'id = ?',
      whereArgs: [incoming['id']],
      limit: 1,
    );
    if (old.isEmpty) {
      await txn.insert(table, incoming);
    } else {
      await txn.update(
        table,
        change(old.single),
        where: 'id = ?',
        whereArgs: [incoming['id']],
      );
    }
  }

  Future<bool> _exists(Transaction txn, String table, String id) async {
    final rows = await txn.query(
      table,
      columns: const ['id'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Returns [receipt] unchanged when this till has not used it, otherwise a
  /// device/id-tagged variant that is guaranteed to be free. A receipt number
  /// is internal (sales history searches never match on it), so a rename is
  /// invisible to the operator and far preferable to dropping a sale.
  Future<String> _receiptFor(
    Transaction txn,
    String receipt,
    String tagSource,
  ) async {
    if (!await _receiptTaken(txn, receipt)) return receipt;
    final tag = _short(tagSource, 8);
    final tagged = '$receipt#$tag';
    if (!await _receiptTaken(txn, tagged)) return tagged;
    return '$receipt#$tag-${DateTime.now().microsecondsSinceEpoch}';
  }

  Future<bool> _receiptTaken(Transaction txn, String receipt) async {
    final rows = await txn.query(
      'sales',
      columns: const ['id'],
      where: 'receipt_number = ?',
      whereArgs: [receipt],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// The live-or-binned account already using this login, under a different id.
  Future<String?> _twinForUsername(Transaction txn, String username) async {
    final rows = await txn.query(
      'users',
      columns: const ['id'],
      where: 'username = ?',
      whereArgs: [username],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['id'] as String;
  }

  /// Inserts one row, returning 1 when it landed and 0 when a unique index
  /// refused it (skipped instead of aborting the whole page).
  Future<int> _insert(
    Transaction txn,
    String table,
    Map<String, Object?> values,
  ) async {
    var ok = 0;
    await _safely(txn, () async {
      await txn.insert(table, values);
      ok = 1;
    });
    return ok;
  }

  Future<void> _safely(Transaction txn, Future<void> Function() body) async {
    try {
      await body();
    } on DatabaseException {
      // A conflict the local schema owns: duplicate receipt number, a second
      // OPEN shift, an orphaned foreign key. Counted by the caller, never
      // fatal — the rest of the page still has to arrive.
    }
  }

  static String _nowIso() => DateTime.now().toIso8601String();

  static String _short(String value, int length) =>
      value.length <= length ? value : value.substring(0, length);

  /// Cloud `timestamptz` → the local convention (local time, no zone suffix),
  /// so date-range filters keep comparing like with like.
  static String? _localIso(Object? value) {
    if (value == null) return null;
    final raw = '$value'.trim();
    if (raw.isEmpty) return null;
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return raw;
    return parsed.toLocal().toIso8601String();
  }

  static String? _str(Object? value) {
    if (value == null) return null;
    final text = '$value';
    return text.isEmpty ? null : text;
  }

  /// PostgREST hands jsonb columns over decoded (Map/List); the SQLite
  /// ledger columns are TEXT, so encode whatever shape arrives.
  static String? _jsonText(Object? value) {
    if (value == null) return null;
    if (value is String) return value.isEmpty ? null : value;
    return jsonEncode(value);
  }

  static int _int(Object? value) => _nullableInt(value) ?? 0;

  static int? _nullableInt(Object? value) {
    if (value == null) return null;
    if (value is bool) return value ? 1 : 0;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse('$value');
  }
}

/// Drives a pull from start to finish: read the stored cursor, page through the
/// backend, apply each page, persist the cursor after every page.
///
/// Paging matters even for a young shop: the gateway caps a page at `limit`
/// rows per table, and a first sync of a year of trading is far more than one.
/// Persisting the cursor per page means a crash or a closed laptop resumes
/// where it stopped instead of re-reading everything.
class CloudSyncPuller {
  /// Cloud tables in dependency order: a parent row must exist before anything
  /// that points at it, so users land first and void requests last.
  static const List<String> tableOrder = kSyncTableOrder;

  /// Prefix of the settings key holding one table's last committed cursor.
  static const String cursorSettingKey = 'sync_cursor';

  /// Ceiling per run, per table, so one enormous backlog cannot pin the till on
  /// the network. The next tick continues from the stored cursor.
  static const int maxPagesPerRun = 20;

  final SyncBackend backend;
  final Database db;

  /// Who is signed in. Only an owner's device keeps the Salesman bought
  /// prices; the server checks that person's grant again.
  final String? Function()? currentUserId;

  const CloudSyncPuller({
    required this.backend,
    required this.db,
    this.currentUserId,
  });

  static String cursorKeyFor(String table) => '$cursorSettingKey.$table';

  Future<SyncApplyReport> pullNow({int pageSize = 1000}) async {
    if (!backend.isConfigured) return SyncApplyReport.empty;


    // One cursor per table. A keyset cursor only orders rows within a single
    // table, so paging them together would let a busy table push the cursor
    // past rows a quieter one has not delivered yet — silently losing sales.
    //
    // Dependency order is also a stop condition: `sale_items` cannot be
    // attached to a sale that is still queued behind [maxPagesPerRun] pages of
    // `sales`, and `cash_movements` / `void_requests` need the same parents.
    // When a table runs out of pages this run, the walk stops there and the
    // next tick resumes it, rather than pulling children into a gap.
    var total = SyncApplyReport.empty;
    var tables = [
      ...tableOrder,
      if (await _keepsSalesmanCosts()) _salesmanCosts,
    ];
    final cloud = backend;
    if (cloud is SyncBatchPullBackend) {
      final batch = cloud as SyncBatchPullBackend;
      while (tables.isNotEmpty) {
        final passwords = await SyncPullApplier.passwordsNow(db);
        final answer = await batch.pullMany({
          for (final table in tables) table: await _readCursor(table),
        }, limit: pageSize);
        for (final (table, page) in answer.pages) {
          final (report, complete) = await _pullTable(
            table,
            pageSize,
            first: page,
            passwords: passwords,
          );
          total = total + report;
          if (!complete) return total;
        }
        // Always past the first table asked for, so this ends.
        final next = answer.next == null ? -1 : tables.indexOf(answer.next!);
        tables = next < 1 ? const [] : tables.sublist(next);
      }
      return total;
    }
    for (final table in tables) {
      final (report, complete) = await _pullTable(table, pageSize);
      total = total + report;
      if (!complete) return total;
    }
    return total;
  }

  static const String _salesmanCosts = 'salesman_item_costs';

  /// Whether this device may hold the Salesman bought prices. A device that a
  /// non-owner signed in to forgets the ones it has.
  Future<bool> _keepsSalesmanCosts() async {
    final userId = currentUserId?.call();
    if (userId == null) return false;
    final owner = await db.query(
      'users',
      columns: const ['id'],
      // The owner, or cost prices together with changing Salesman items.
      where:
          "id = ? AND is_active = 1 AND (role = 'OWNER' OR "
          "(permissions LIKE '%\"cost_profit\"%' AND "
          "permissions LIKE '%\"salesman_items:yes\"%'))",
      whereArgs: [userId],
    );
    if (owner.isNotEmpty) return true;
    if (await SqfliteSalesmanRepository(db).forgetCosts() > 0) {
      await db.delete(
        'settings',
        where: 'key = ?',
        whereArgs: [cursorKeyFor(_salesmanCosts)],
      );
    }
    return false;
  }

  /// Returns `(applied, exhaustedTheTable)`. `false` means the table still had
  /// pages left when the per-run ceiling was reached — or that it stopped at
  /// an orphan row, which the walk treats as done for this cycle so later
  /// tables still pull; the orphan is retried on the next run.
  /// [first] is a page already fetched from the stored cursor, and [passwords]
  /// what [SyncPullApplier.passwordsNow] said before that.
  Future<(SyncApplyReport, bool)> _pullTable(
    String table,
    int pageSize, {
    SyncPullResult? first,
    Map<String, Object?>? passwords,
  }) async {
    var cursor = await _readCursor(table);
    var applied = SyncApplyReport.empty;

    for (var page = 0; page < maxPagesPerRun; page++) {
      final fetched = page == 0 && first != null;
      final applier = SyncPullApplier(
        db,
        passwordsBefore: fetched || table != 'users'
            ? passwords
            : await SyncPullApplier.passwordsNow(db),
      );
      final result = fetched
          ? first
          : await backend.pull(
              cursor: cursor,
              limit: pageSize,
              tables: [table],
            );
      if (!result.isEmpty) {
        final report = await applier.apply(result);
        applied = applied + report;
        final stop = report.orphanStop;
        if (stop != null) {
          return (applied, await _holdAtOrphan(table, result, stop));
        }
      }

      final next = result.nextCursor;
      // Without a new cursor the loop would re-read the same page forever.
      if (next == null) {
        await _clearOrphanStrikes(table);
        return (applied, true);
      }
      cursor = next;
      await _writeCursor(table, next);
      if (!result.hasMore) {
        await _clearOrphanStrikes(table);
        return (applied, true);
      }
    }
    await _clearOrphanStrikes(table);
    return (applied, false);
  }

  /// Handles a page that stopped at a missing-parent row.
  ///
  /// The cursor moves only to the LAST APPLIED row — never the page cursor —
  /// so the orphan is the first thing the next pull sees again. If the same
  /// orphan blocks the table for [orphanStrikeLimit] consecutive pulls it is
  /// genuinely unlandable (its parent was rejected or never published): the
  /// cursor advances past it once, logged, so one bad row cannot stall the
  /// shop's sync forever. Returns whether the walk may move on.
  Future<bool> _holdAtOrphan(
    String table,
    SyncPullResult result,
    SyncOrphanStop stop,
  ) async {
    final rows = result.changes[table] ?? const <Map<String, dynamic>>[];
    final orphanRow = stop.index < rows.length ? rows[stop.index] : null;
    final strikes = await _bumpOrphanStrike(table, stop.rowId);
    if (strikes >= orphanStrikeLimit) {
      // Skip the blocker: its own cursor becomes the resume point, so the
      // next pull starts strictly after it and the rest of the page is
      // re-read and applied then.
      final skipCursor = orphanRow == null
          ? null
          : cursorForRow(table, orphanRow);
      if (skipCursor != null) await _writeCursor(table, skipCursor);
      await _clearOrphanStrikes(table);
      // ignore: avoid_print -- pos_local_engine has no logger; this is the
      // only signal an operator gets that a cloud row was refused forever.
      print(
        'sync: skipping $table row ${stop.rowId ?? '?'} '
        'after $orphanStrikeLimit blocked pulls',
      );
      return true;
    }
    // Save the cursor of the last applied row. Index 0 means nothing on the
    // page was applicable — keep the stored cursor so the whole page retries.
    if (stop.index > 0) {
      final lastCursor = cursorForRow(table, rows[stop.index - 1]);
      if (lastCursor != null) await _writeCursor(table, lastCursor);
    }
    return true;
  }

  /// Consecutive pulls one orphan may block its table before it is skipped.
  static const int orphanStrikeLimit = 20;

  /// Settings-key prefix for per-table orphan strike counters.
  static const String orphanStrikesKeyPrefix = 'sync_orphan_strikes.';

  /// Cloud tables whose pull cursor is not `{received_at, id}`: the two
  /// multi-key tables mirror the server's PULL_TABLES `keys`, and
  /// stock_movements keeps its `{seq}` cloud_seq cursor.
  static Map<String, dynamic>? cursorForRow(
    String table,
    Map<String, dynamic> row,
  ) {
    if (table == 'stock_movements') {
      final seq = row['cloud_seq'];
      return seq == null ? null : {'seq': '$seq'};
    }
    final receivedAt = row['received_at'];
    if (receivedAt == null) return null;
    const multiKey = {
      'product_images': ['product_id', 'image_id'],
      'stocktake_lines': ['operation_id', 'product_id'],
    };
    final keys = multiKey[table] ?? const ['id'];
    if (keys.length == 1) {
      final id = row[keys[0]];
      return id == null ? null : {'received_at': '$receivedAt', 'id': '$id'};
    }
    final k = <String, dynamic>{};
    for (final key in keys) {
      final value = row[key];
      if (value == null) return null;
      k[key] = '$value';
    }
    return {'received_at': '$receivedAt', 'k': k};
  }

  /// Reads `sync_orphan_strikes.<table>` as `{"n": count, "id": rowId}`.
  /// A different blocking row restarts the count — only the SAME orphan
  /// reaching the limit is skipped.
  Future<int> _bumpOrphanStrike(String table, String? rowId) async {
    var count = 0;
    final rows = await db.query(
      'settings',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: ['${orphanStrikesKeyPrefix}$table'],
      limit: 1,
    );
    if (rows.isNotEmpty) {
      try {
        final decoded = jsonDecode('${rows.first['value']}');
        if (decoded is Map && decoded['id'] == rowId && decoded['n'] is num) {
          count = (decoded['n'] as num).toInt();
        }
      } on FormatException {
        // A corrupt counter restarts at one — safe either way.
      }
    }
    count++;
    await db.insert('settings', {
      'key': '${orphanStrikesKeyPrefix}$table',
      'value': jsonEncode({'n': count, 'id': rowId}),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return count;
  }

  Future<void> _clearOrphanStrikes(String table) async {
    await db.delete(
      'settings',
      where: 'key = ?',
      whereArgs: ['${orphanStrikesKeyPrefix}$table'],
    );
  }

  Future<Map<String, dynamic>?> _readCursor(String table) async {
    final rows = await db.query(
      'settings',
      columns: const ['value'],
      where: 'key = ?',
      whereArgs: [cursorKeyFor(table)],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final raw = rows.first['value'];
    if (raw is! String || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      // The cursor is opaque — {seq}, {received_at, id} or
      // {received_at, k:{…}} — so accept any map carrying one of the two
      // families the server emits and hand it back untouched.
      if (decoded is Map &&
          (decoded['seq'] != null || decoded['received_at'] != null)) {
        return Map<String, dynamic>.from(decoded);
      }
    } on FormatException {
      // A corrupt cursor costs one full re-read; it can never lose data,
      // because applying a known row is a no-op.
    }
    return null;
  }

  Future<void> _writeCursor(String table, Map<String, dynamic> cursor) async {
    await db.insert('settings', {
      'key': cursorKeyFor(table),
      'value': jsonEncode(cursor),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
