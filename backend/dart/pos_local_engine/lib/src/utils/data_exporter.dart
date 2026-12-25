import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../database/local_database.dart';

class DataExporter {
  static Future<String> exportToJson(
    Database db, {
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
      throw Exception('Only an active owner can export data.');
    }

    // Credentials are NEVER written to the plaintext backup: `users` is
    // exported without password_hash / salt, and the licensing / session /
    // device-identity secrets are stripped from `settings` below. This is an
    // operational snapshot, not a full-fidelity credential restore (audit #7).
    // DataImporter tolerates the omitted hashes by preserving the restoring
    // owner's live password and re-seeding every other account with an unusable
    // hash, so a leaked backup can never be replayed into logins. The
    // non-secret `permissions` list IS carried so a restored staff account
    // keeps its feature ticks.
    final users = await db.query(
      'users',
      columns: [
        'id',
        'username',
        'role',
        'is_active',
        'permissions',
        // Deleted accounts travel with the backup (still flagged), because
        // their sales reference them: dropping the row would break the
        // restore's foreign keys.
        'deleted_at',
        'created_at',
      ],
    );
    final products = await db.query('products');
    final sales = await db.query('sales');
    final saleItems = await db.query('sale_items');
    // v35 mixed-payment allocations. Optional in backups taken before the
    // table existed; guarded so an older on-disk schema still exports.
    final salePaymentsTable = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'sale_payments'",
    );
    final salePayments = salePaymentsTable.isEmpty
        ? const <Map<String, dynamic>>[]
        : await db.query('sale_payments');
    // F1 append-only collect-later ledger. Optional in pre-v46 backups.
    final pickupTable = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'sale_pickups'",
    );
    final salePickups = pickupTable.isEmpty
        ? const <Map<String, dynamic>>[]
        : await db.query('sale_pickups');
    // v48 bulk orders: the order, its lines (with tombstones) and the
    // append-only take/payment ledgers. Optional in pre-v48 backups.
    final bulkTables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('bulk_orders', 'bulk_order_lines', "
      "'bulk_order_takes', 'bulk_order_payments')",
    );
    final bulkTableNames = bulkTables.map((r) => r['name'] as String).toSet();
    final bulkOrders = bulkTableNames.contains('bulk_orders')
        ? await db.query('bulk_orders')
        : const <Map<String, dynamic>>[];
    final bulkOrderLines = bulkTableNames.contains('bulk_order_lines')
        ? await db.query('bulk_order_lines')
        : const <Map<String, dynamic>>[];
    final bulkOrderTakes = bulkTableNames.contains('bulk_order_takes')
        ? await db.query('bulk_order_takes')
        : const <Map<String, dynamic>>[];
    final bulkOrderPayments = bulkTableNames.contains('bulk_order_payments')
        ? await db.query('bulk_order_payments')
        : const <Map<String, dynamic>>[];
    // v49 shop print header. Optional in pre-v49 backups.
    final shopProfileTable = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'shop_profile'",
    );
    final shopProfile = shopProfileTable.isEmpty
        ? const <Map<String, dynamic>>[]
        : await db.query('shop_profile');
    final voidRequests = await db.query('void_requests');
    final shifts = await db.query('shifts');
    final cashMovements = await db.query('cash_movements');
    // Schema 16 keeps proof photos as BLOBs in their own table. Re-attach them
    // as base64 on the exported movement rows so a backup taken now still
    // restores its photos (the importer writes them back into the legacy
    // column, which the ledger read falls back to).
    final photos = await db.query('cash_movement_photos');
    final photosByMovement = {
      for (final row in photos) row['movement_id'] as String: row['jpeg_bytes'],
    };
    final cashMovementsWithPhotos = <Map<String, dynamic>>[];
    for (final movement in cashMovements) {
      final bytes = photosByMovement[movement['id']];
      if (bytes is List<int> && bytes.isNotEmpty) {
        cashMovementsWithPhotos.add(
          Map<String, dynamic>.from(movement)..['photo'] = base64Encode(bytes),
        );
      } else {
        cashMovementsWithPhotos.add(movement);
      }
    }
    final auditLogs = await db.query('audit_logs');
    final devices = await db.query('devices');
    final counters = await db.query('counters');
    // Drop keys that hold licensing / session / device-identity secrets: the
    // signed license, the activation code, the per-install + hardware UUIDs,
    // and the cached auth session. None of these are needed to restore the
    // business data (they are re-derived on next activation / login), and all
    // of them are directly exploitable if a backup leaks. Everything else
    // (theme, shop prefs, etc.) is safe to carry.
    const secretSettingKeys = {
      'auth_session',
      'license_code',
      'activation_code',
      'device_hw_uuid',
      'device_install_uuid',
      'drive_backup',
    };
    final allSettings = await db.query('settings');
    final settings = allSettings
        .where(
          (row) =>
              !secretSettingKeys.contains(row['key']) &&
              // The server-issued sign-in grants, one per person.
              !(row['key'] as String).startsWith('actor_grant:'),
        )
        .toList();
    // Warehouse picklists are business records too. Preserve both the lists
    // and their item rows (including soft-delete tombstones), plus the reusable
    // customer directory, so a restore is a complete operational snapshot.
    final picklists = await db.query('picklists');
    final picklistItems = await db.query('picklist_items');
    final picklistCustomers = await db.query('picklist_customers');
    // Inventory foundation (schema 23): optional in older backups, always
    // present in new ones. Rows carry their own deleted_at tombstones.
    final stores = await db.query('stores');
    final storeInventory = await db.query('store_inventory');
    // Schema 28: the append-only ledger is part of the backup alongside the
    // balances it produced, so restoring never replays a sale into stock.
    final stockMovements = await db.query('stock_movements');
    final inventorySyncConflicts = await db.query('inventory_sync_conflicts');
    final inventoryStockAdjustments = await db.query(
      'inventory_stock_adjustments',
    );
    // v31 stock operations and v33 direct purchases are business records.
    // stock_movements.operation_id references stock_operations, so the
    // operation headers (and their stocktake lines) must travel with the
    // backup or a restored ledger would violate its foreign keys.
    final stockOperations = await db.query('stock_operations');
    final stocktakeLines = await db.query('stocktake_lines');
    final directPurchases = await db.query('direct_purchases');
    final directPurchaseLines = await db.query('direct_purchase_lines');
    // Product photos are BLOBs (schema 25); export them base64-encoded like
    // the proof photos above so a JSON backup round-trips the image bytes.
    final productImages = <Map<String, dynamic>>[
      for (final row in await db.query('product_images'))
        {
          'product_id': row['product_id'],
          'image_id': row['image_id'],
          // v34 added sort_order; a pre-v34 on-disk schema has no column, so
          // the key is only carried when the column exists.
          if (row.containsKey('sort_order')) 'sort_order': row['sort_order'],
          'jpeg_bytes': base64Encode(row['jpeg_bytes'] as List<int>),
          'created_at': row['created_at'],
          'updated_at': row['updated_at'],
        },
    ];
    // v34: category names are business data too.
    final productCategories = await db.query('product_categories');
    // v36 customer credit: the receivables directory and repayment ledger.
    // Optional like sale_payments — a pre-v36 backup carries neither.
    final creditTables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('pos_customers', 'credit_repayments')",
    );
    final creditTableNames = creditTables
        .map((r) => r['name'] as String)
        .toSet();
    final posCustomers = creditTableNames.contains('pos_customers')
        ? await db.query('pos_customers')
        : const <Map<String, dynamic>>[];
    final creditRepayments = creditTableNames.contains('credit_repayments')
        ? await db.query('credit_repayments')
        : const <Map<String, dynamic>>[];

    // v32 procurement: suppliers, orders, order lines, receipts and receipt
    // lines. Optional like the credit tables — a pre-v32 backup carries none —
    // but without them a restore on a device that has a supplier fails on the
    // supplier foreign key, and purchase history is silently dropped while the
    // receipt stock movements are restored.
    final purchasingTables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('suppliers', 'purchase_orders', 'purchase_order_lines', "
      "'purchase_receipts', 'purchase_receipt_lines')",
    );
    final purchasingTableNames = purchasingTables
        .map((r) => r['name'] as String)
        .toSet();
    final suppliers = purchasingTableNames.contains('suppliers')
        ? await db.query('suppliers')
        : const <Map<String, dynamic>>[];
    final purchaseOrders = purchasingTableNames.contains('purchase_orders')
        ? await db.query('purchase_orders')
        : const <Map<String, dynamic>>[];
    final purchaseOrderLines =
        purchasingTableNames.contains('purchase_order_lines')
        ? await db.query('purchase_order_lines')
        : const <Map<String, dynamic>>[];
    final purchaseReceipts = purchasingTableNames.contains('purchase_receipts')
        ? await db.query('purchase_receipts')
        : const <Map<String, dynamic>>[];
    final purchaseReceiptLines =
        purchasingTableNames.contains('purchase_receipt_lines')
        ? await db.query('purchase_receipt_lines')
        : const <Map<String, dynamic>>[];

    // v50 sale-edit ledger: the immutable revisions and the signed payment
    // deltas. Optional like the other late tables — a pre-v50 backup has
    // neither.
    final saleEditTables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('sale_revisions', 'sale_payment_changes')",
    );
    final saleEditTableNames = saleEditTables
        .map((r) => r['name'] as String)
        .toSet();
    final saleRevisions = saleEditTableNames.contains('sale_revisions')
        ? await db.query('sale_revisions')
        : const <Map<String, dynamic>>[];
    final salePaymentChanges =
        saleEditTableNames.contains('sale_payment_changes')
        ? await db.query('sale_payment_changes')
        : const <Map<String, dynamic>>[];

    // v51 Round 4 tables: the workers' pay ledger (H1) and the purchase
    // edit revisions (G1). Optional like the other late tables — a
    // pre-v51 backup carries neither.
    final round4Tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name IN ('workers_pay_entries', 'purchase_revisions', "
      "'bulk_customers', 'bulk_customer_prices', 'faktur_cities')",
    );
    final round4TableNames = round4Tables
        .map((r) => r['name'] as String)
        .toSet();
    final workersPayEntries = round4TableNames.contains('workers_pay_entries')
        ? await db.query('workers_pay_entries')
        : const <Map<String, dynamic>>[];
    final purchaseRevisions = round4TableNames.contains('purchase_revisions')
        ? await db.query('purchase_revisions')
        : const <Map<String, dynamic>>[];
    final bulkCustomers = round4TableNames.contains('bulk_customers')
        ? await db.query('bulk_customers')
        : const <Map<String, dynamic>>[];
    final bulkCustomerPrices = round4TableNames.contains('bulk_customer_prices')
        ? await db.query('bulk_customer_prices')
        : const <Map<String, dynamic>>[];
    final fakturCities = round4TableNames.contains('faktur_cities')
        ? await db.query('faktur_cities')
        : const <Map<String, dynamic>>[];

    final exportData = {
      'exported_at': DateTime.now().toIso8601String(),
      'version': LocalDatabase.schemaVersion,
      'users': users,
      'products': products,
      'sales': sales,
      'sale_items': saleItems,
      'sale_payments': salePayments,
      'sale_revisions': saleRevisions,
      'sale_payment_changes': salePaymentChanges,
      'sale_pickups': salePickups,
      'bulk_orders': bulkOrders,
      'bulk_order_lines': bulkOrderLines,
      'bulk_order_takes': bulkOrderTakes,
      'bulk_order_payments': bulkOrderPayments,
      'shop_profile': shopProfile,
      'void_requests': voidRequests,
      'shifts': shifts,
      'cash_movements': cashMovementsWithPhotos,
      'audit_logs': auditLogs,
      'devices': devices,
      'counters': counters,
      'settings': settings,
      'picklists': picklists,
      'picklist_items': picklistItems,
      'picklist_customers': picklistCustomers,
      'stores': stores,
      'store_inventory': storeInventory,
      'stock_movements': stockMovements,
      'inventory_sync_conflicts': inventorySyncConflicts,
      'inventory_stock_adjustments': inventoryStockAdjustments,
      'stock_operations': stockOperations,
      'stocktake_lines': stocktakeLines,
      'direct_purchases': directPurchases,
      'direct_purchase_lines': directPurchaseLines,
      'purchase_revisions': purchaseRevisions,
      'workers_pay_entries': workersPayEntries,
      'bulk_customers': bulkCustomers,
      'bulk_customer_prices': bulkCustomerPrices,
      'faktur_cities': fakturCities,
      for (final table in LocalDatabase.salesmanTables)
        table: await db.query(table),
      'product_images': productImages,
      'product_categories': productCategories,
      'pos_customers': posCustomers,
      'credit_repayments': creditRepayments,
      'suppliers': suppliers,
      'purchase_orders': purchaseOrders,
      'purchase_order_lines': purchaseOrderLines,
      'purchase_receipts': purchaseReceipts,
      'purchase_receipt_lines': purchaseReceiptLines,
    };

    final directory = await getApplicationDocumentsDirectory();
    final timestamp = DateTime.now()
        .toIso8601String()
        .replaceAll(':', '-')
        .split('.')[0];
    final filePath = p.join(
      directory.path,
      'wholesale_pos_backup_$timestamp.json',
    );

    await _write(filePath, exportData);

    await db.insert('audit_logs', {
      'id': const Uuid().v4(),
      'user_id': requestingUserId,
      'action': 'BACKUP_EXPORTED',
      'details': 'Backup written to $filePath',
      'created_at': DateTime.now().toIso8601String(),
    });

    return filePath;
  }

  /// On another isolate: a few years of sales take seconds to encode, and the
  /// daily Drive backup runs while people are selling.
  static Future<void> _write(String path, Map<String, dynamic> data) =>
      Isolate.run(() => File(path).writeAsStringSync(jsonEncode(data)));
}
