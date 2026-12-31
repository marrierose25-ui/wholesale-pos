import '../repositories/action_request_repository.dart';
import 'package:pos_core/inventory.dart';

import '../auth/session_store.dart';
import '../repositories/inventory_repository.dart';
import '../repositories/picklist_repository.dart';
import '../repositories/product_repository.dart';
import '../repositories/product_image_repository.dart';
import '../repositories/credit_repository.dart';
import '../repositories/direct_purchase_repository.dart';
import '../repositories/purchase_order_repository.dart';
import '../repositories/purchase_receipt_repository.dart';
import '../repositories/supplier_repository.dart';
import '../repositories/reporting_repository.dart';
import '../repositories/sale_repository.dart';
import '../repositories/shop_profile_repository.dart';
import '../repositories/pickup_repository.dart';
import '../repositories/bulk_order_repository.dart';
import '../repositories/stock_operations_repository.dart';
import '../repositories/shift_repository.dart';
import '../repositories/user_repository.dart';
import '../repositories/salesman_repository.dart';
import '../repositories/workers_pay_repository.dart';

/// The storage + platform seam every shell widget talks to instead of a raw
/// `Database`.
///
/// Milestone 1 put the data-access behind repository interfaces; this is the
/// companion seam that removes the last `Database` references from the shared
/// shell (theme persistence, the "stay signed in" session, the shop's device
/// id). [NativeBackend] wraps the local-first SQLite stack; [CloudBackend]
/// wraps the `pos-api` Edge Function.
///
/// This contract describes application capabilities and backend-facing
/// services only — it never constructs widgets or screens. Screen selection
/// is the frontend shell's job; the web shell builds `WebActivationGate` /
/// the Settings page itself from [isProvisioned] / [provisionShop].
abstract class AppBackend {
  ProductRepository get products;
  ProductImageRepository? get productImages => null;
  SaleRepository get sales;

  /// collect-later ledger. Null on backends that do not expose pickups;
  /// the Pickups navigation entry is gated on both the backend and the tick.
  PickupRepository? get pickups => null;

  /// Bulk orders: large sales paid later. Null on backends that do
  /// not expose them; the navigation entry is gated on the backend and the
  /// `bulk_orders`/`bulk_orders_take` ticks.
  BulkOrderRepository? get bulkOrders => null;

  /// Owner-set shop print header. Null when the backend has none.
  ShopProfileRepository? get shopProfile => null;

  /// Read-only reporting capability (dashboard stats, revenue trend, audit
  /// log, product summary, cashier performance). Separated from
  /// [SaleRepository]; [SaleRepository] still exposes the same
  /// methods as compatibility delegates for existing consumers. Null by default:
  /// native backends supply a real repository; web backends return null since
  /// the browser reads reporting through `pos-api` which has no dedicated
  /// reporting endpoints (stats come from the sales stream).
  ReportingRepository? get reporting => null;
  UserRepository get users;

  /// Requests that wait for a yes. Null: the backend has none.
  ActionRequestRepository? get actionRequests => null;
  ShiftRepository get shifts;

  /// Warehouse Picklists (Digital Fulfillment). Null by default: the browser
  /// build reads everything through `pos-api`, which has no picklist endpoints,
  /// so the web shell simply does not render the Warehouse tab. A native /
  /// SQLite-backed seam would supply a real repository here. Keeping it null is
  /// the deliberate isolation that guarantees picklists can never reach Sales.
  PicklistRepository? get picklists => null;

  /// Inventory foundation: stores and per-store product stock. Null by
  /// default, same isolation rule as [picklists] — a backend without the
  /// feature simply does not render the Inventory tab.
  InventoryRepository? get inventory => null;

  /// Narrow, read-only POS inventory lookup. The concrete repository may also
  /// implement [InventoryRepository], but this seam does not expose catalogue or
  /// stock-management operations to the cashier-facing POS flow.
  PosInventoryRepository? get posInventory => null;

  /// Non-sale stock operations: adjustments, transfers, stocktakes and the
  /// movement ledger. Null by default, same isolation rule as [inventory] —
  /// a backend without the feature does not render stock-operations UI.
  StockOperationsRepository? get stockOperations => null;

  /// Procurement: suppliers, purchase orders and posted goods receipts.
  /// Null by default — a backend without the feature exposes no UI.
  SupplierRepository? get suppliers => null;
  PurchaseOrderRepository? get purchaseOrders => null;
  PurchaseReceiptRepository? get purchaseReceipts => null;

  /// Direct Purchase: immediate buy-and-stock transactions with no
  /// purchase-order step. Deliberately independent of the supplier / order /
  /// receipt repositories above — a backend may support it without the
  /// rest of procurement. Null by default: no repository, no UI.
  DirectPurchaseRepository? get directPurchases => null;

  /// Customer credit / receivables: the POS-side directory of parties who
  /// owe money on loan sales plus the repayment ledger. Null by default —
  /// a backend without the feature exposes no credit UI and loan sales
  /// keep their free-text customer name.
  CreditRepository? get credit => null;

  /// The workers' pay ledger. Null by default — a backend
  /// without the feature exposes no workers'-pay pill in Register.
  WorkersPayRepository? get workersPay => null;

  /// Salesman. Null by default: a backend without it shows no page.
  SalesmanRepository? get salesman => null;

  /// Persists the opaque "stay signed in" session.
  SessionStore get session;

  /// Stable identifier stamped on every sale this device/browser records.
  String get deviceId;

  /// The settings key holding the chosen theme ('dark' | 'light').
  static const String themeSettingKey = 'theme_mode';

  Future<String?> getSetting(String key);

  Future<void> setSetting(String key, String value);

  /// Whether this backend offers the native-only local data tools (backup /
  /// restore / device seat management). The browser build returns false, so the
  /// shared settings UI hides them without importing any `dart:io` code.
  bool get supportsLocalDataOps => false;

  /// Native tills license-activate before the shell ever runs, so from the
  /// shell's point of view they are always provisioned. The web build must
  /// capture the shop's activation code (its tenant identity) first.
  bool get isProvisioned => true;

  /// Verifies and persists a shop activation code (the web build's tenant
  /// identity) before sign-in. Returns a display-safe error string, or null on
  /// success. Only reachable when [isProvisioned] is false; native tills are
  /// always provisioned and never call this.
  Future<String?> provisionShop(String code) =>
      throw UnsupportedError('This backend is always provisioned.');
}
