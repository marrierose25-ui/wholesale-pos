import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudApiClient;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/inventory.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../backup/drive_backup.dart';
import '../sync/owner_action_reconciler.dart';
import '../sync/sync_runtime.dart';
import '../sync/native_inventory_conflict_repository.dart';
import 'app_backend.dart';
import 'settings_extras.dart';
import '../../features/settings/device_settings.dart';
import '../../features/settings/local_data_ops_provider.dart';
import '../payments/bank_picker.dart';
import '../printing/print_document.dart';

/// The native [AppBackend]: wraps the existing SQLite repositories and
/// services so the shared shell ([PosRoot]) can drive both platforms through
/// one contract. Constructed once in `main()`; owns no widgets.
class NativeBackend extends AppBackend implements LocalDataOpsProvider {
  final Database _db;
  @override
  final String deviceId;

  late final ProductRepository _products;
  late final ProductImageRepository _productImages;
  late final SaleRepository _sales;
  late final PickupRepository _pickups;
  late final BulkOrderRepository _bulkOrders;
  late final ShopProfileRepository _shopProfile;
  late final ReportingRepository _reporting;
  late final UserRepository _users;
  late final ShiftRepository _shifts;
  late final PicklistRepository _picklists;
  late final InventoryRepository _inventory;
  late final StockOperationsRepository _stockOperations;
  late final SupplierRepository _suppliers;
  late final PurchaseOrderRepository _purchaseOrders;
  late final PurchaseReceiptRepository _purchaseReceipts;
  late final DirectPurchaseRepository _directPurchases;
  late final CreditRepository _credit;
  late final WorkersPayRepository _workersPay;
  late final InventoryConflictRepository _inventoryConflicts =
      NativeInventoryConflictRepository(
        db: _db,
        apiUrl: const String.fromEnvironment('WHOLESALE_POS_API_URL'),
        deviceId: deviceId,
      );
  late final SessionStore _session;
  late final SqliteLocalDataOps _localDataOps;

  /// The underlying SQLite handle, exposed for owner-only recovery surfaces
  /// (e.g. the pending owner-actions Settings tile) that must read the
  /// pending-action store directly. Not part of [AppBackend].
  Database get db => _db;

  /// One-round-trip settings bootstrap for the Settings screen: the
  /// remember-login flag AND the pending owner-action status in a SINGLE
  /// query. Two separate sqflite calls in initState serialize on the ffi
  /// isolate and the second routinely outlives a widget test's teardown,
  /// leaking its timeout timer.
  Future<
    ({
      String? remember,
      int pendingOwnerActions,
      bool pendingOwnerActionsCorrupt,
    })
  >
  settingsBootstrap() async {
    final rows = await _db.query(
      'settings',
      columns: const ['key', 'value'],
      where: 'key IN (?, ?)',
      whereArgs: const [
        SessionStore.rememberKey,
        PendingOwnerActions.settingKey,
      ],
    );
    String? remember;
    var pendingRaw = '';
    for (final row in rows) {
      if (row['key'] == SessionStore.rememberKey) {
        remember = row['value'] as String?;
      } else if (row['key'] == PendingOwnerActions.settingKey) {
        pendingRaw = row['value'] as String? ?? '';
      }
    }
    if (pendingRaw.isEmpty) {
      return (
        remember: remember,
        pendingOwnerActions: 0,
        pendingOwnerActionsCorrupt: false,
      );
    }
    try {
      final decoded = jsonDecode(pendingRaw);
      if (decoded is! List) throw const FormatException('not a list');
      var count = 0;
      for (final item in decoded) {
        if (item is! Map<String, dynamic> ||
            PendingOwnerAction.fromJson(item) == null) {
          throw const FormatException('invalid entry');
        }
        count++;
      }
      return (
        remember: remember,
        pendingOwnerActions: count,
        pendingOwnerActionsCorrupt: false,
      );
    } catch (_) {
      return (
        remember: remember,
        pendingOwnerActions: -1,
        pendingOwnerActionsCorrupt: true,
      );
    }
  }

  /// Unresolved offline owner transitions awaiting cloud authorization.
  /// Returns `(count, corrupt)` in ONE store read — two sequential queries
  /// lengthen the async window during widget tests/teardown for no benefit.
  /// `count` is -1 when the pending store is corrupt (raw preserved).
  Future<({int count, bool corrupt})> pendingOwnerActionStatus() async {
    try {
      return (
        count: (await PendingOwnerActions.load(_db)).length,
        corrupt: false,
      );
    } on PendingOwnerActionsCorrupt {
      return (count: -1, corrupt: true);
    }
  }

  /// Builds the pos-api reconciler for pending owner actions, or null when
  /// this build lacks the API URL or the device has no activation code.
  /// The owner still re-authenticates with cloud credentials per call.
  Future<OwnerActionReconciler?> ownerActionReconciler() async {
    final apiUrl = const String.fromEnvironment('WHOLESALE_POS_API_URL');
    final activationCode =
        await LocalDatabase.getSetting(
          _db,
          DeviceActivation.activationCodeKey,
        ) ??
        '';
    if (apiUrl.isEmpty || activationCode.isEmpty) return null;
    return OwnerActionReconciler(
      db: _db,
      api: CloudApiClient(url: apiUrl, activationCode: activationCode),
      activationCode: activationCode,
    );
  }

  /// Shown in Settings; null in a build or test without sync or Drive backup.
  final SyncRuntime? syncRuntime;
  final DriveBackup? driveBackup;

  NativeBackend({
    required Database db,
    required this.deviceId,
    this.syncRuntime,
    this.driveBackup,
    ProductRepository? products,
    SaleRepository? sales,
    PickupRepository? pickups,
    BulkOrderRepository? bulkOrders,
    ShopProfileRepository? shopProfile,
    ReportingRepository? reporting,
    UserRepository? users,
    ShiftRepository? shifts,
    PicklistRepository? picklists,
    InventoryRepository? inventory,
    StockOperationsRepository? stockOperations,
    SupplierRepository? suppliers,
    PurchaseOrderRepository? purchaseOrders,
    PurchaseReceiptRepository? purchaseReceipts,
    DirectPurchaseRepository? directPurchases,
    CreditRepository? credit,
    WorkersPayRepository? workersPay,
    SessionStore? session,
  }) : _db = db,
       _products = products ?? SqfliteProductRepository(db),
       _productImages = SqfliteProductImageRepository(db),
       _sales = sales ?? SqfliteSaleRepository(db),
       _pickups = pickups ?? SqflitePickupRepository(db),
       _bulkOrders = bulkOrders ?? SqfliteBulkOrderRepository(db),
       _shopProfile = shopProfile ?? SqfliteShopProfileRepository(db),
       _reporting = reporting ?? SqfliteReportingRepository(db),
       _users = users ?? SqfliteUserRepository(db),
       _shifts = shifts ?? SqfliteShiftRepository(db),
       _picklists = picklists ?? SqflitePicklistRepository(db),
       _inventory = inventory ?? SqfliteInventoryRepository(db),
       _stockOperations =
           stockOperations ?? SqfliteStockOperationsRepository(db),
       _suppliers = suppliers ?? SqfliteSupplierRepository(db),
       _purchaseOrders = purchaseOrders ?? SqflitePurchaseOrderRepository(db),
       _purchaseReceipts =
           purchaseReceipts ?? SqflitePurchaseReceiptRepository(db),
       _directPurchases =
           directPurchases ?? SqfliteDirectPurchaseRepository(db),
       _credit = credit ?? SqfliteCreditRepository(db),
       _workersPay =
           workersPay ?? SqfliteWorkersPayRepository(db),
       _session = session ?? SettingsSessionStore(db),
       _localDataOps = SqliteLocalDataOps(db) {
    _registerPrintHeaderLoader();
  }

  @override
  ProductRepository get products => _products;
  @override
  ProductImageRepository get productImages => _productImages;
  @override
  SaleRepository get sales => _sales;
  @override
  PickupRepository get pickups => _pickups;
  @override
  BulkOrderRepository get bulkOrders => _bulkOrders;
  @override
  ShopProfileRepository get shopProfile => _shopProfile;

  void _registerPrintHeaderLoader() {
    printHeaderLoader = () async =>
        PrintHeader.fromProfile(await _shopProfile.get());
    bankListLoader = () async =>
        (await _shopProfile.get())?.banks ?? const [];
  }
  @override
  ReportingRepository get reporting => _reporting;
  @override
  UserRepository get users => _users;
  @override
  ShiftRepository get shifts => _shifts;
  @override
  @override
  PicklistRepository? get picklists => _picklists;
  @override
  InventoryRepository? get inventory => _inventory;
  @override
  InventoryConflictRepository? get inventoryConflicts => _inventoryConflicts;
  @override
  PosInventoryRepository? get posInventory =>
      _inventory is PosInventoryRepository
      ? _inventory as PosInventoryRepository
      : null;
  @override
  StockOperationsRepository? get stockOperations => _stockOperations;
  @override
  SupplierRepository? get suppliers => _suppliers;
  @override
  PurchaseOrderRepository? get purchaseOrders => _purchaseOrders;
  @override
  PurchaseReceiptRepository? get purchaseReceipts => _purchaseReceipts;
  @override
  DirectPurchaseRepository? get directPurchases => _directPurchases;
  @override
  CreditRepository get credit => _credit;
  @override
  WorkersPayRepository get workersPay => _workersPay;
  @override
  late final SalesmanRepository salesman = SqfliteSalesmanRepository(_db);
  @override
  SessionStore get session => _session;
  @override
  late final ActionRequestRepository actionRequests =
      SqfliteActionRequestRepository(_db, answer: syncRuntime?.answer);

  @override
  LocalDataOps get localDataOps => _localDataOps;

  @override
  SettingsExtras? settingsExtras(User user, {required VoidCallback onLogout}) {
    Future<SettingsBoot>? shared;
    Future<SettingsBoot> boot() => shared ??= _settingsBoot();
    return SettingsExtras(
      sync: syncRuntime == null
          ? null
          : DeviceSyncSection(
              backend: this,
              user: user,
              runtime: syncRuntime!,
            ),
      dataTop: DeviceDataTiles(
        backend: this,
        user: user,
        driveBackup: driveBackup,
        runtime: syncRuntime,
        boot: boot,
        top: true,
      ),
      dataBottom: DeviceDataTiles(
        backend: this,
        user: user,
        runtime: syncRuntime,
        boot: boot,
        top: false,
      ),
      boot: boot,
    );
  }

  Future<SettingsBoot> _settingsBoot() async {
    final b = await settingsBootstrap();
    return SettingsBoot(
      remember: b.remember,
      pendingOwnerActions: b.pendingOwnerActions,
      pendingOwnerActionsCorrupt: b.pendingOwnerActionsCorrupt,
    );
  }

  /// Native tills offer backup / restore / device-seat management.
  @override
  bool get supportsLocalDataOps => true;

  @override
  Future<String?> getSetting(String key) => LocalDatabase.getSetting(_db, key);

  @override
  Future<void> setSetting(String key, String value) =>
      LocalDatabase.setSetting(_db, key, value);

}
