import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/local_database.dart';
import 'data_exporter.dart';

class DataImporter {
  static Future<void> importFromJson(
    Database db,
    String filePath, {
    required String requestingUserId,
  }) async {
    final user = await db.query(
      'users',
      columns: ['role', 'is_active'],
      where: 'id = ?',
      whereArgs: [requestingUserId],
      limit: 1,
    );
    if (user.isEmpty ||
        user.first['role'] != 'OWNER' ||
        user.first['is_active'] != 1) {
      throw Exception('Only an active owner can restore a backup.');
    }
    final file = File(filePath);
    if (!await file.exists()) throw Exception('Backup file not found.');

    final bytes = await file.readAsBytes();
    // The Google Drive backup is the same file, compressed.
    final zipped = bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b;
    final jsonString = utf8.decode(zipped ? gzip.decode(bytes) : bytes);
    final Map<String, dynamic> data = jsonDecode(jsonString);

    // Schema 8 backups restore directly. Schema 6 backups are accepted and
    // normalized on import (sale-item quantities are converted to the new
    // flexible columns); anything older is rejected rather than guessed at.
    final backupVersion = data['version'];
    if (backupVersion is! int ||
        backupVersion < 6 ||
        backupVersion > LocalDatabase.schemaVersion) {
      throw Exception(
        'Only schema version 6 through ${LocalDatabase.schemaVersion} '
        'backups are supported. Older backups are not guessed at.',
      );
    }
    for (final table in [
      'users',
      'products',
      'sales',
      'sale_items',
      'shifts',
      'cash_movements',
      'audit_logs',
      'devices',
      'counters',
      'settings',
    ]) {
      if (data[table] is! List) {
        throw Exception('Backup is missing the $table table.');
      }
    }
    // void_requests arrived in schema 8; older backups start with none.
    // Legacy finance keys in old backups are silently ignored.
    final voidRequests = data['void_requests'] is List
        ? data['void_requests'] as List
        : <dynamic>[];
    // Inventory tables arrived in schema 23; older backups simply start empty.
    final stores = data['stores'] is List
        ? data['stores'] as List
        : <dynamic>[];
    final storeInventory = data['store_inventory'] is List
        ? data['store_inventory'] as List
        : <dynamic>[];
    // The stock ledger arrived in schema 28. Older backups contain no POS
    // deductions and restore with an empty ledger; a v28 backup must carry it
    // or restoring would silently discard movement identities.
    final stockMovements = data['stock_movements'] is List
        ? data['stock_movements'] as List
        : <dynamic>[];
    if (backupVersion >= 28 && data['stock_movements'] is! List) {
      throw Exception('Backup is missing the stock_movements table.');
    }
    if (backupVersion < 28 && data.containsKey('stock_movements')) {
      throw Exception(
        'Backup version predates stock movements but contains movement data.',
      );
    }
    final inventorySyncConflicts = data['inventory_sync_conflicts'] is List
        ? data['inventory_sync_conflicts'] as List
        : <dynamic>[];
    if (backupVersion >= 29 && data['inventory_sync_conflicts'] is! List) {
      throw Exception('Backup is missing the inventory_sync_conflicts table.');
    }
    // Procurement arrived in schema 32. An older backup predates suppliers and
    // purchase history, so those tables restore empty; a backup that claims
    // v32 or later must carry them, because silently dropping purchase history
    // while restoring the receipt stock movements leaves the ledger
    // unexplained. The rejection happens just before the replacement
    // transaction so the pre-restore recovery snapshot is still written.
    List<dynamic> purchasingRows(String key) =>
        data[key] is List ? data[key] as List : const <dynamic>[];
    final suppliers = purchasingRows('suppliers');
    final purchaseOrders = purchasingRows('purchase_orders');
    final purchaseOrderLines = purchasingRows('purchase_order_lines');
    final purchaseReceipts = purchasingRows('purchase_receipts');
    final purchaseReceiptLines = purchasingRows('purchase_receipt_lines');
    final inventoryStockAdjustments =
        data['inventory_stock_adjustments'] is List
        ? data['inventory_stock_adjustments'] as List
        : <dynamic>[];
    if (backupVersion >= 30 && data['inventory_stock_adjustments'] is! List) {
      throw Exception(
        'Backup is missing the inventory_stock_adjustments table.',
      );
    }
    if (backupVersion < 30 && data.containsKey('inventory_stock_adjustments')) {
      throw Exception(
        'Backup version predates physical stock adjustments but contains adjustment data.',
      );
    }

    // Stock operations and stocktake lines arrived in schema v31 and direct
    // purchases in v33, but the JSON exporter only began carrying them at
    // v33. A v33 backup must include all four keys or the restore would
    // silently drop purchase history and orphan stock_movements'
    // operation_id references. Older backups legitimately lack the keys
    // (the exporter only began carrying them at v33) and restore these
    // tables empty, like every other replaced business table; a pre-v33
    // backup claiming to carry them is malformed and rejected.
    const operationsAndPurchaseTables = [
      'stock_operations',
      'stocktake_lines',
      'direct_purchases',
      'direct_purchase_lines',
    ];
    final restoreOperationsAndPurchases = backupVersion >= 33;
    if (restoreOperationsAndPurchases) {
      for (final table in operationsAndPurchaseTables) {
        if (data[table] is! List) {
          throw Exception('Backup is missing the $table table.');
        }
      }
    } else {
      for (final table in operationsAndPurchaseTables) {
        if (data.containsKey(table)) {
          throw Exception(
            'Backup version predates $table but contains $table data.',
          );
        }
      }
    }
    List<dynamic> readOperationsTable(String table) {
      if (!restoreOperationsAndPurchases) return <dynamic>[];
      final rows = data[table];
      if (rows is! List) {
        throw Exception('Backup has an invalid $table table.');
      }
      return rows;
    }

    final stockOperations = readOperationsTable('stock_operations');
    final stocktakeLines = readOperationsTable('stocktake_lines');
    final directPurchases = readOperationsTable('direct_purchases');
    final directPurchaseLines = readOperationsTable('direct_purchase_lines');

    // Warehouse tables were introduced in schema v20 (picklists/items) and
    // v21 (reusable customer directory). The first v20-v24 JSON exporters did
    // not include these keys. For backward compatibility, an older backup
    // with *all* warehouse keys absent remains restorable and preserves the
    // target's current warehouse rows (the backup contains no information
    // with which to replace them). Partial key sets are malformed and rejected.
    final expectedPicklistTables = <String>[
      if (backupVersion >= 20) 'picklists',
      if (backupVersion >= 20) 'picklist_items',
      if (backupVersion >= 21) 'picklist_customers',
    ];
    final presentPicklistTables = expectedPicklistTables
        .where(data.containsKey)
        .toList();
    if (presentPicklistTables.isNotEmpty &&
        presentPicklistTables.length != expectedPicklistTables.length) {
      throw Exception('Backup contains an incomplete set of warehouse tables.');
    }
    if (backupVersion < 20 &&
        const [
          'picklists',
          'picklist_items',
          'picklist_customers',
        ].any(data.containsKey)) {
      throw Exception(
        'Backup version predates warehouse tables but contains warehouse data.',
      );
    }
    final replacePicklistTables =
        backupVersion < 20 ||
        presentPicklistTables.length == expectedPicklistTables.length;
    List<dynamic> readPicklistTable(String table) {
      if (!data.containsKey(table)) return <dynamic>[];
      final rows = data[table];
      if (rows is! List) {
        throw Exception('Backup has an invalid $table table.');
      }
      return rows;
    }

    final picklists = readPicklistTable('picklists');
    final picklistItems = readPicklistTable('picklist_items');
    final picklistCustomers = readPicklistTable('picklist_customers');

    final requiredFields = <String, List<String>>{
      // password_hash / salt are intentionally NOT required: the plaintext
      // backup never carries them (audit #7). Missing credentials are re-seeded
      // on restore below (owner keeps their live password; everyone else is
      // locked until the owner resets it).
      'users': ['id', 'username', 'role', 'is_active', 'created_at'],
      'products': [
        'id',
        'name',
        'code',
        'unit',
        'selling_price_minor_units',
        'is_active',
        'created_at',
        'updated_at',
      ],
      'sales': [
        'id',
        'receipt_number',
        'cashier_id',
        'device_id',
        'subtotal_minor_units',
        'discount_minor_units',
        'total_minor_units',
        'amount_paid_minor_units',
        'change_minor_units',
        'status',
        'created_at',
      ],
      'sale_items': [
        'id',
        'sale_id',
        'product_name_snapshot',
        'unit_price_snapshot_minor_units',
        'line_total_minor_units',
        if (backupVersion >= 7) 'quantity_text',
        if (backupVersion < 7) 'quantity',
      ],
      'shifts': [
        'id',
        'cashier_id',
        'opening_cash_minor_units',
        'status',
        'opened_at',
      ],
      'cash_movements': [
        'id',
        'shift_id',
        'type',
        'amount_minor_units',
        'created_at',
      ],
      'audit_logs': ['id', 'action', 'created_at'],
      'devices': ['id', 'name', 'platform'],
      'counters': ['name', 'value'],
      'settings': ['key', 'value'],
    };
    for (final entry in requiredFields.entries) {
      for (final row in data[entry.key] as List) {
        if (row is! Map ||
            entry.value.any((field) => !row.containsKey(field))) {
          throw Exception('Backup has an invalid ${entry.key} record.');
        }
      }
    }
    const stockMovementRequired = [
      'id',
      'sale_id',
      'sale_item_id',
      'kind',
      'store_id',
      'product_id',
      'quantity_milliunits',
      'occurred_at',
      'created_at',
    ];
    for (final row in stockMovements) {
      if (row is! Map ||
          stockMovementRequired.any((field) => !row.containsKey(field))) {
        throw Exception('Backup has an invalid stock_movements record.');
      }
    }
    // void_requests is optional (introduced in schema 8). When present its
    // rows reference sales and users, so they are validated here and restored
    // after those parents.
    const voidRequestRequired = [
      'id',
      'sale_id',
      'requested_by',
      'reason',
      'status',
      'created_at',
    ];
    for (final row in voidRequests) {
      if (row is! Map ||
          voidRequestRequired.any((field) => !row.containsKey(field))) {
        throw Exception('Backup has an invalid void_requests record.');
      }
    }
    const operationRequiredFields = <String, List<String>>{
      'stock_operations': [
        'id',
        'kind',
        'status',
        'store_id',
        'created_by',
        'created_at',
      ],
      'stocktake_lines': [
        'operation_id',
        'product_id',
        'counted_milliunits',
        'system_milliunits',
      ],
      'direct_purchases': [
        'id',
        'store_id',
        'payment_method',
        'status',
        'purchased_by',
        'purchased_at',
        'created_at',
      ],
      'direct_purchase_lines': [
        'id',
        'purchase_id',
        'line_no',
        'product_id',
        'product_name',
        'unit',
        'quantity_milliunits',
        'unit_cost_minor_units',
      ],
    };
    final operationRows = <String, List<dynamic>>{
      'stock_operations': stockOperations,
      'stocktake_lines': stocktakeLines,
      'direct_purchases': directPurchases,
      'direct_purchase_lines': directPurchaseLines,
    };
    for (final entry in operationRequiredFields.entries) {
      for (final row in operationRows[entry.key]!) {
        if (row is! Map ||
            entry.value.any((field) => !row.containsKey(field))) {
          throw Exception('Backup has an invalid ${entry.key} record.');
        }
      }
    }

    const picklistRequiredFields = <String, List<String>>{
      'picklists': [
        'id',
        'customer_name',
        'status',
        'created_by',
        'created_at',
        'updated_at',
      ],
      'picklist_items': [
        'id',
        'picklist_id',
        'product_name',
        'requested_qty',
        'taken_qty',
        'updated_at',
      ],
      'picklist_customers': ['id', 'name', 'created_at'],
    };
    for (final entry in picklistRequiredFields.entries) {
      final rows = switch (entry.key) {
        'picklists' => picklists,
        'picklist_items' => picklistItems,
        _ => picklistCustomers,
      };
      for (final row in rows) {
        if (row is! Map ||
            entry.value.any((field) => !row.containsKey(field))) {
          throw Exception('Backup has an invalid ${entry.key} record.');
        }
      }
    }

    // Normalize sale items to the schema 7 shape. Rows from schema 6 backups
    // carried an integer `quantity`; schema 7 rows pass through unchanged.
    final saleItems = (data['sale_items'] as List)
        .map((row) => _normalizeSaleItem(row as Map))
        .toList();
    // v35 mixed-payment allocations. Optional: backups taken before the
    // table existed simply carry no payment rows (their sales keep the
    // legacy single-method header semantics).
    final salePayments = data['sale_payments'] is List
        ? data['sale_payments'] as List
        : <dynamic>[];
    // v50 sale-edit ledger. Optional in backups taken before schema v50.
    final saleRevisions = data['sale_revisions'] is List
        ? data['sale_revisions'] as List
        : <dynamic>[];
    final salePaymentChanges = data['sale_payment_changes'] is List
        ? data['sale_payment_changes'] as List
        : <dynamic>[];
    // F1 collect-later ledger. Optional in backups taken before schema v46.
    final salePickups = data['sale_pickups'] is List
        ? data['sale_pickups'] as List
        : <dynamic>[];
    // v48 bulk orders. Optional in backups taken before schema v48.
    final bulkOrders = data['bulk_orders'] is List
        ? data['bulk_orders'] as List
        : <dynamic>[];
    final bulkOrderLines = data['bulk_order_lines'] is List
        ? data['bulk_order_lines'] as List
        : <dynamic>[];
    final bulkOrderTakes = data['bulk_order_takes'] is List
        ? data['bulk_order_takes'] as List
        : <dynamic>[];
    final bulkOrderPayments = data['bulk_order_payments'] is List
        ? data['bulk_order_payments'] as List
        : <dynamic>[];
    // v49 shop print header. Optional in pre-v49 backups.
    final shopProfile = data['shop_profile'] is List
        ? data['shop_profile'] as List
        : <dynamic>[];
    // v36 customer credit tables. Optional: backups taken before the credit
    // domain existed restore with an empty directory and ledger.
    final posCustomers = data['pos_customers'] is List
        ? data['pos_customers'] as List
        : <dynamic>[];
    final creditRepayments = data['credit_repayments'] is List
        ? data['credit_repayments'] as List
        : <dynamic>[];
    // v51 Round 4 tables. Optional: pre-v51 backups carry neither the
    // workers' pay ledger (H1) nor the purchase edit revisions (G1), and
    // restoring without them loses no business state — the ledger balance
    // and the edits' history simply start from what the backup holds.
    final workersPayEntries = data['workers_pay_entries'] is List
        ? data['workers_pay_entries'] as List
        : <dynamic>[];
    final purchaseRevisions = data['purchase_revisions'] is List
        ? data['purchase_revisions'] as List
        : <dynamic>[];
    final bulkCustomers = data['bulk_customers'] is List
        ? data['bulk_customers'] as List
        : <dynamic>[];
    final bulkCustomerPrices = data['bulk_customer_prices'] is List
        ? data['bulk_customer_prices'] as List
        : <dynamic>[];
    final fakturCities = data['faktur_cities'] is List
        ? data['faktur_cities'] as List
        : <dynamic>[];

    final users = data['users'] as List;
    // The actor must be an active owner — enforced against the live database
    // at the top of this function. When the backup also contains that owner,
    // their row keeps their live credentials. A backup that does NOT contain
    // the actor (for example a fresh-install demo seed created on another
    // machine, or a backup migrating to a new device) is still restorable:
    // their live credentials are transferred onto the backup's first active
    // owner row instead, so the person who performed the restore can sign in
    // with the password they just set.
    final backupHasRequester = users.any(
      (row) =>
          row is Map &&
          row['id'] == requestingUserId &&
          row['role'] == 'OWNER' &&
          row['is_active'] == 1,
    );
    String? credentialTargetId;
    if (!backupHasRequester) {
      for (final row in users) {
        if (row is Map &&
            row['role'] == 'OWNER' &&
            row['is_active'] == 1 &&
            row['deleted_at'] == null) {
          credentialTargetId = row['id'] as String?;
          break;
        }
      }
      if (credentialTargetId == null) {
        throw Exception(
          'Backup must retain an active owner account to restore onto.',
        );
      }
    }

    // Capture the restoring owner's live credentials before the table replace
    // so a hash-free backup cannot lock the owner out of their own machine.
    final ownerCred = await db.query(
      'users',
      columns: ['password_hash', 'salt'],
      where: 'id = ?',
      whereArgs: [requestingUserId],
      limit: 1,
    );
    var reseededCount = 0;

    // Persist a recoverable snapshot before the replacement transaction starts.
    final recoveryPath = await DataExporter.exportToJson(
      db,
      requestingUserId: requestingUserId,
    );

    // A backup that claims v32+ must carry the procurement tables. Checked
    // after the recovery snapshot exists, so a rejected file still leaves the
    // operator a way back.
    if (backupVersion >= 32) {
      for (final key in const [
        'suppliers',
        'purchase_orders',
        'purchase_order_lines',
        'purchase_receipts',
        'purchase_receipt_lines',
      ]) {
        if (data[key] is! List) {
          throw Exception(
            'Backup claims schema version $backupVersion but is missing the '
            '$key table.',
          );
        }
      }
    }

    await db.transaction((txn) async {
      // Clear existing data
      await txn.delete('audit_logs');
      await txn.delete('cash_movements');
      await txn.delete('cash_movement_photos');
      await txn.delete('void_requests');
      await txn.delete('inventory_stock_adjustments');
      // Procurement children before parents, and before the stores, products
      // and users they reference — otherwise the replace fails on the
      // supplier/order foreign keys and the whole restore rolls back.
      await txn.delete('purchase_receipt_lines');
      await txn.delete('purchase_receipts');
      await txn.delete('purchase_order_lines');
      await txn.delete('purchase_orders');
      await txn.delete('suppliers');
      await txn.delete('stock_movements');
      await txn.delete('inventory_sync_conflicts');
      // Children before parents: stocktake/direct-purchase lines reference
      // their headers, and stock_movements (already cleared above)
      // references stock_operations. Pre-v33 backups carry no rows for
      // these tables, so they restore empty like every other replaced
      // business table.
      await txn.delete('direct_purchase_lines');
      await txn.delete('purchase_revisions');
      await txn.delete('direct_purchases');
      await txn.delete('workers_pay_entries');
      await txn.delete('stocktake_lines');
      await txn.delete('stock_operations');
      await txn.delete('sale_payments');
      await txn.delete('sale_payment_changes');
      await txn.delete('sale_revisions');
      await txn.delete('sale_pickups');
      // v48 bulk orders: children (takes, payments, lines) before the
      // order headers they reference.
      await txn.delete('bulk_order_takes');
      await txn.delete('bulk_order_payments');
      await txn.delete('shop_profile');
      await txn.delete('bulk_order_lines');
      await txn.delete('bulk_orders');
      await txn.delete('sale_items');
      await txn.delete('sales');
      // Credit children before their customer parents.
      await txn.delete('bulk_customer_prices');
      await txn.delete('bulk_customers');
      await txn.delete('faktur_cities');
      for (final table in LocalDatabase.salesmanTables.reversed) {
        await txn.delete(table);
      }
      await txn.delete('credit_repayments');
      await txn.delete('pos_customers');
      await txn.delete('shifts');
      // Backups captured before the picklist-export fix contain no
      // warehouse keys. Preserve the target's existing warehouse rows rather
      // than silently destroying them; pre-v20 backups explicitly predate
      // these tables and therefore restore them as empty.
      if (replacePicklistTables) {
        await txn.delete('picklist_items');
        await txn.delete('picklists');
        await txn.delete('picklist_customers');
      }
      await txn.delete('product_categories');
      await txn.delete('product_images');
      await txn.delete('store_inventory');
      await txn.delete('stores');
      await txn.delete('devices');
      await txn.delete('products');
      await txn.delete('settings');
      await txn.delete('counters');
      await txn.delete('users');

      // Insert new data
      for (var row in (data['users'] as List)) {
        final user = Map<String, dynamic>.from(row);
        // Backups omit password_hash / salt by design. Re-seed:
        //  - the restoring owner keeps their live credentials (no lock-out);
        //  - every other account gets a structurally-valid but random digest
        //    that no password can match, so it stays unusable until the owner
        //    resets it from the Users screen.
        if (user['password_hash'] == null || user['salt'] == null) {
          if ((user['id'] == requestingUserId ||
                  user['id'] == credentialTargetId) &&
              ownerCred.isNotEmpty) {
            user['password_hash'] = ownerCred.first['password_hash'];
            user['salt'] = ownerCred.first['salt'];
          } else {
            user['password_hash'] = _unusableHash();
            user['salt'] = _randomSalt();
            reseededCount++;
          }
        }
        // Backups taken before the permissions column default it here so a
        // restored staff account keeps today's cashier matrix and owners stay
        // tick-free (owners bypass the list). The column is stored as JSON text.
        if (!user.containsKey('permissions') || user['permissions'] == null) {
          user['permissions'] = jsonEncode(
            user['role'] == 'OWNER'
                ? const <String>[]
                : const ['pos', 'register', 'reports'],
          );
        }
        await txn.insert('users', user);
      }
      for (var row in (data['devices'] as List)) {
        await txn.insert('devices', Map<String, dynamic>.from(row));
      }
      for (var row in stores) {
        await txn.insert('stores', Map<String, dynamic>.from(row as Map));
      }
      for (var row in (data['products'] as List)) {
        final m = Map<String, dynamic>.from(row);
        // Backups predating schema 34 carry no code; the id is the stable
        // stand-in every other no-code path uses.
        if (m['code'] == null || m['code'] == '') {
          m['code'] = m['id'];
        }
        // Assumption A3: a pre-v38 backup carries the v37 pack-unit format,
        // which is indistinguishable from the flipped v38 one. Clear it the
        // same way the v38 migration step does, so the product falls back to
        // its single unit instead of converting quantities wrongly.
        if (backupVersion < 38) {
          m['pack_units_json'] = null;
        }
        await txn.insert('products', m);
      }
      // v34: category names are optional in older backups.
      for (var row in (data['product_categories'] as List? ?? const [])) {
        await txn.insert(
          'product_categories',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in storeInventory) {
        await txn.insert(
          'store_inventory',
          Map<String, dynamic>.from(row as Map),
        );
      }
      // Optional: backups predating product images simply restore none.
      // A malformed row or one naming a product the backup does not carry is
      // skipped, never allowed to fail the whole restore.
      final productIds = {
        for (final row in (data['products'] as List? ?? const []))
          (row as Map)['id'],
      };
      final productImages = data['product_images'] is List
          ? data['product_images'] as List
          : const <dynamic>[];
      for (var row in productImages) {
        final m = Map<String, dynamic>.from(row as Map);
        final productId = m['product_id'];
        if (productId == null || !productIds.contains(productId)) continue;
        final b64 = m['jpeg_bytes'];
        List<int>? bytes;
        if (b64 is String) {
          try {
            bytes = base64Decode(b64);
          } on FormatException {
            bytes = null;
          }
        } else if (b64 is List<int>) {
          bytes = b64;
        }
        // An empty BLOB is a deliberate deletion/version marker. Preserve it
        // so an older cloud photo cannot be resurrected after restoring a
        // backup; only missing or malformed byte data is skipped.
        if (bytes == null) continue;
        await txn.insert('product_images', {
          'product_id': productId,
          'image_id': m['image_id'] ?? productId,
          'jpeg_bytes': bytes,
          'created_at': m['created_at'],
          'updated_at': m['updated_at'] ?? m['created_at'],
        });
      }
      // Operation headers and purchase records land before stock_movements
      // (whose operation_id foreign key points at stock_operations) and
      // after every parent they reference (users, stores, products).
      for (var row in stockOperations) {
        await txn.insert(
          'stock_operations',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in stocktakeLines) {
        await txn.insert(
          'stocktake_lines',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in directPurchases) {
        await txn.insert(
          'direct_purchases',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in directPurchaseLines) {
        await txn.insert(
          'direct_purchase_lines',
          Map<String, dynamic>.from(row as Map),
        );
      }
      // Procurement parents before children (supplier -> order -> order line,
      // then receipt -> receipt line). Pre-v32 backups carry no rows here and
      // restore these tables empty.
      for (var row in suppliers) {
        await txn.insert('suppliers', Map<String, dynamic>.from(row as Map));
      }
      for (var row in purchaseOrders) {
        await txn.insert(
          'purchase_orders',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in purchaseOrderLines) {
        await txn.insert(
          'purchase_order_lines',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in purchaseReceipts) {
        await txn.insert(
          'purchase_receipts',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in purchaseReceiptLines) {
        await txn.insert(
          'purchase_receipt_lines',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in (data['shifts'] as List)) {
        await txn.insert('shifts', Map<String, dynamic>.from(row));
      }
      for (var row in (data['sales'] as List)) {
        await txn.insert('sales', Map<String, dynamic>.from(row));
      }
      for (var row in saleItems) {
        await txn.insert('sale_items', Map<String, dynamic>.from(row));
      }
      for (var row in salePayments) {
        await txn.insert(
          'sale_payments',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in saleRevisions) {
        await txn.insert(
          'sale_revisions',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in salePaymentChanges) {
        await txn.insert(
          'sale_payment_changes',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in salePickups) {
        await txn.insert('sale_pickups', Map<String, dynamic>.from(row as Map));
      }
      for (var row in shopProfile) {
        await txn.insert('shop_profile', Map<String, dynamic>.from(row as Map));
      }
      for (var row in posCustomers) {
        await txn.insert(
          'pos_customers',
          Map<String, dynamic>.from(row as Map),
        );
      }
      // Berari has a fixed name and always exists, whatever the backup holds.
      await LocalDatabase.ensureBerari(txn);
      // A restored till starts with an empty queue, Berari's row included.
      await txn.delete('sync_outbox');
      for (var row in creditRepayments) {
        await txn.insert(
          'credit_repayments',
          Map<String, dynamic>.from(row as Map),
        );
      }
      // Salesman (v54). Optional: older backups carry none of its tables.
      for (final table in LocalDatabase.salesmanTables) {
        for (final row in (data[table] as List? ?? const [])) {
          await txn.insert(table, Map<String, dynamic>.from(row as Map));
        }
      }
      for (var row in fakturCities) {
        await txn.insert(
          'faktur_cities',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in bulkCustomers) {
        await txn.insert(
          'bulk_customers',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in bulkCustomerPrices) {
        await txn.insert(
          'bulk_customer_prices',
          Map<String, dynamic>.from(row as Map),
        );
      }
      // Round 4 (v51): purchase edit revisions and the workers' pay
      // ledger land after their referenced tables are restored.
      for (var row in purchaseRevisions) {
        await txn.insert(
          'purchase_revisions',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in workersPayEntries) {
        await txn.insert(
          'workers_pay_entries',
          Map<String, dynamic>.from(row as Map),
        );
      }
      // Bulk orders land after their customers, stores, products, users and
      // shifts — every foreign key they carry is already restored.
      for (var row in bulkOrders) {
        await txn.insert('bulk_orders', Map<String, dynamic>.from(row as Map));
      }
      for (var row in bulkOrderLines) {
        await txn.insert(
          'bulk_order_lines',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in bulkOrderTakes) {
        await txn.insert(
          'bulk_order_takes',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in bulkOrderPayments) {
        await txn.insert(
          'bulk_order_payments',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in stockMovements) {
        final movement = Map<String, dynamic>.from(row as Map);
        movement['status'] ??= movement['cloud_seq'] == null
            ? 'PENDING'
            : 'APPLIED';
        await txn.insert('stock_movements', movement);
      }
      for (var row in inventorySyncConflicts) {
        await txn.insert(
          'inventory_sync_conflicts',
          Map<String, dynamic>.from(row as Map),
        );
      }
      for (var row in inventoryStockAdjustments) {
        await txn.insert(
          'inventory_stock_adjustments',
          Map<String, dynamic>.from(row as Map),
        );
      }
      if (backupVersion < 29) {
        await txn.execute('''
          UPDATE store_inventory
          SET cloud_on_hand_milliunits = on_hand_milliunits - COALESCE((
            SELECT SUM(CASE
              WHEN movement.kind = 'SALE_DEDUCTION'
                THEN -movement.quantity_milliunits
              ELSE movement.quantity_milliunits
            END)
            FROM stock_movements movement
            WHERE movement.store_id = store_inventory.store_id
              AND movement.product_id = store_inventory.product_id
              AND movement.status = 'PENDING'
              AND movement.cloud_seq IS NULL
          ), 0)
        ''');
      }
      for (var row in voidRequests) {
        await txn.insert('void_requests', Map<String, dynamic>.from(row));
      }
      for (var row in (data['cash_movements'] as List)) {
        final movement = Map<String, dynamic>.from(row as Map);
        movement.remove('source_finance_entry_id');
        await txn.insert('cash_movements', movement);
      }
      if (replacePicklistTables) {
        for (var row in picklistCustomers) {
          await txn.insert(
            'picklist_customers',
            Map<String, dynamic>.from(row),
          );
        }
        for (var row in picklists) {
          await txn.insert('picklists', Map<String, dynamic>.from(row));
        }
        for (var row in picklistItems) {
          await txn.insert('picklist_items', Map<String, dynamic>.from(row));
        }
      }
      for (var row in (data['audit_logs'] as List)) {
        await txn.insert('audit_logs', Map<String, dynamic>.from(row));
      }
      for (var row in (data['counters'] as List)) {
        await txn.insert('counters', Map<String, dynamic>.from(row));
      }
      for (var row in (data['settings'] as List)) {
        await txn.insert('settings', Map<String, dynamic>.from(row));
      }
      // Cost foundation: a pre-v45 backup carries no avg_cost_mm or
      // profit_tracking_started_at, so rebuild the average from the
      // restored purchase history and stamp the marker once.
      if (backupVersion < 45) {
        await LocalDatabase.reseedAverageCosts(txn);
      }
      await txn.insert('settings', {
        'key': 'profit_tracking_started_at',
        'value': DateTime.now().toUtc().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      // Restoring brings back the backup's sync cursors, which would point the
      // next pull at stale positions and risk missing rows. Drop them so the
      // restored till re-syncs from scratch on the next drain.
      await txn.delete(
        'settings',
        where: 'key LIKE ?',
        whereArgs: ['sync_cursor.%'],
      );
      final fkErrors = await txn.rawQuery('PRAGMA foreign_key_check');
      if (fkErrors.isNotEmpty) {
        throw Exception('Backup contains broken foreign-key relationships.');
      }
      await txn.insert('audit_logs', {
        'id': const Uuid().v4(),
        'user_id': requestingUserId,
        'action': 'BACKUP_RESTORED',
        'details':
            'Restored validated schema $backupVersion backup; '
            'recovery copy saved at $recoveryPath'
            '${reseededCount > 0 ? '; $reseededCount account(s) password '
                      'reset required (backup carries no credentials)' : ''}',
        'created_at': DateTime.now().toIso8601String(),
      });
    });
  }

  /// 16 random bytes, base64url — matches UserRepository's salt shape.
  static String _randomSalt() {
    final rnd = Random.secure();
    return base64Url.encode(List<int>.generate(16, (_) => rnd.nextInt(256)));
  }

  /// A well-formed pbkdf2 digest whose tail is random, so no password can ever
  /// reproduce it — the account is effectively locked until a password reset.
  static String _unusableHash() {
    final rnd = Random.secure();
    final derived = base64.encode(
      List<int>.generate(32, (_) => rnd.nextInt(256)),
    );
    return 'pbkdf2-sha256\$v=1\$i=210000\$$derived';
  }

  /// Converts a backed-up sale-item row to the schema 7 shape. Schema 6 rows
  /// stored an integer `quantity`; it becomes both the exact quantity text
  /// and the numeric billing quantity in milliunits. Schema 7 rows already
  /// carry `quantity_text` and pass through unchanged — including a null
  /// billing quantity, which marks a manually entered line amount.
  static Map<String, dynamic> _normalizeSaleItem(Map row) {
    final isLegacy = row['quantity_text'] == null;
    final legacyQuantity = row['quantity'] is int ? row['quantity'] as int : 1;
    return {
      'id': row['id'],
      'sale_id': row['sale_id'],
      'product_id': row['product_id'] ?? 'MANUAL',
      'stock_store_id': row['stock_store_id'],
      'product_name_snapshot': row['product_name_snapshot'],
      'unit_price_snapshot_minor_units': row['unit_price_snapshot_minor_units'],
      'quantity_text': isLegacy ? '$legacyQuantity' : row['quantity_text'],
      'billing_quantity_milliunits': isLegacy
          ? legacyQuantity * 1000
          : row['billing_quantity_milliunits'],
      'unit_factor_milliunits': row['unit_factor_milliunits'],
      'line_discount_minor_units': row['line_discount_minor_units'] ?? 0,
      'line_total_minor_units': row['line_total_minor_units'],
      'notes': row['notes'],
      'unit_cost_mm': row['unit_cost_mm'],
    };
  }
}
