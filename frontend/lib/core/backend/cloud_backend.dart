import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:uuid/uuid.dart';

import '../payments/bank_picker.dart';
import '../printing/print_document.dart';
import 'app_backend.dart';
import 'web_local_storage.dart';
import 'web_activation_gate.dart';
import 'web_settings_screen.dart';

/// The web/PWA [AppBackend]: every read/write goes to the `pos-api` Edge
/// Function over [CloudApiClient], and the browser's own preferences (theme,
/// "stay signed in", the shop activation code, this browser's device id) plus
/// the signed session live in `localStorage`.
///
/// Web-only — it (and the `web_settings_screen` / `web_activation_gate` it
/// builds) import `package:web`, so they are referenced exclusively by
/// `main_web.dart` and never enter the native compile graph. The single
/// credential held anywhere on the client is the `pos-api` JWT; no Supabase key
/// is ever present here or in the bundle.
class CloudBackend extends AppBackend {
  static const String _activationKey = 'pos.activation_code';
  static const String _deviceKey = 'pos.device_id';
  static const String _settingPrefix = 'pos.setting.';

  final CloudApiClient _api;
  late final CloudUserRepository _users = CloudUserRepository(_api);
  late final CloudProductRepository _products = CloudProductRepository(_api);
  late final CloudProductImageRepository _productImages =
      CloudProductImageRepository(_api);
  late final CloudSaleRepository _sales = CloudSaleRepository(_api);
  late final CloudPickupRepository _pickups = CloudPickupRepository(_api);
  late final CloudBulkOrderRepository _bulkOrders =
      CloudBulkOrderRepository(_api);
  late final CloudShopProfileRepository _shopProfile =
      CloudShopProfileRepository(_api);
  late final CloudShiftRepository _shifts = CloudShiftRepository(_api);
  late final CloudWorkersPayRepository _workersPay =
      CloudWorkersPayRepository(_api);
  late final CloudSalesmanRepository _salesman = CloudSalesmanRepository(_api);
  late final CloudPicklistRepository _picklists = CloudPicklistRepository(_api);
  late final CloudCreditRepository _credit = CloudCreditRepository(_api);
  late final CloudInventoryRepository _inventory = CloudInventoryRepository(
    _api,
  );
  late final CloudStockOperationsRepository _stockOperations =
      CloudStockOperationsRepository(_api);
  late final CloudSupplierRepository _suppliers = CloudSupplierRepository(
    _api,
  );
  late final CloudPurchaseOrderRepository _purchaseOrders =
      CloudPurchaseOrderRepository(_api);
  late final CloudPurchaseReceiptRepository _purchaseReceipts =
      CloudPurchaseReceiptRepository(_api);
  late final CloudDirectPurchaseRepository _directPurchases =
      CloudDirectPurchaseRepository(_api);
  late final CloudReportingRepository _reporting = CloudReportingRepository(
    _api,
  );
  late final WebSessionStore _session = WebSessionStore(_api);
  late final String _deviceId = _resolveDeviceId();

  CloudBackend()
    : _api = CloudApiClient(activationCode: webRead(_activationKey) ?? '') {
    // Every authenticated pos-api call now carries this device id (auto-stamped
    // in CloudApiClient) so the server scopes the open drawer + receipt stream
    // per device under a shared, live-synced tenant.
    _api.deviceId = _deviceId;
    _api.onSessionInvalid = () => _sessionInvalidated.value++;
    _api.onMissing = (missing) => _dataMissing.value = missing;
    printHeaderLoader = () async =>
        PrintHeader.fromProfile(await _shopProfile.get());
    bankListLoader = () async =>
        (await _shopProfile.get())?.banks ?? const [];
  }

  final ValueNotifier<int> _sessionInvalidated = ValueNotifier<int>(0);

  @override
  Listenable get sessionInvalidated => _sessionInvalidated;

  final ValueNotifier<bool> _dataMissing = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool> get dataMissing => _dataMissing;

  @override
  void startPage() => _api.startPage();

  String _resolveDeviceId() {
    final existing = webRead(_deviceKey);
    if (existing != null && existing.isNotEmpty) return existing;
    final id = const Uuid().v4();
    webWrite(_deviceKey, id);
    return id;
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
  InventoryConflictRepository? get inventoryConflicts => _inventory;
  @override
  PosInventoryRepository? get posInventory => _inventory;
  /// Adjustments, transfers and stocktakes through pos-api (web/app parity,
  /// owner decision 2026-12-13).
  @override
  StockOperationsRepository? get stockOperations => _stockOperations;
  /// Suppliers, purchase orders, receipts and direct purchases through
  /// pos-api (web/app parity, owner decision 2026-12-13).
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
  SalesmanRepository get salesman => _salesman;
  @override
  SessionStore get session => _session;
  @override
  String get deviceId => _deviceId;

  @override
  Future<String?> getSetting(String key) async {
    final value = webRead('$_settingPrefix$key');
    return (value == null || value.isEmpty) ? null : value;
  }

  @override
  Future<void> setSetting(String key, String value) async {
    webWrite('$_settingPrefix$key', value);
  }

  @override
  bool get isProvisioned => _api.activationCode.isNotEmpty;

  @override
  bool get canForgetShop => true;

  /// Removes the shop code from this browser (owner decision 2026-12-13:
  /// the code is remembered for convenience, with this button for shared
  /// computers). The saved session goes too, so the next visitor starts at
  /// the shop-code gate.
  @override
  Future<void> forgetShop() async {
    try {
      await _session.clear();
    } catch (_) {
      // Nothing saved; forgetting the code is what matters.
    }
    _api.activationCode = '';
    webErase(_activationKey);
  }

  @override
  Widget settingsScreen({
    required User currentUser,
    required VoidCallback onLogout,
    required bool isDarkMode,
    required VoidCallback onToggleTheme,
  }) {
    return WebSettingsScreen(
      backend: this,
      currentUser: currentUser,
      onLogout: onLogout,
      isDarkMode: isDarkMode,
      onToggleTheme: onToggleTheme,
    );
  }

  @override
  Widget buildActivationGate({required VoidCallback onReady}) {
    return WebActivationGate(onSubmit: _provisionShop, onReady: onReady);
  }

  /// Verifies the pasted shop code against `pos-api` (its `has_users` probe
  /// resolves the activation code to a tenant), then persists it so every
  /// later login is scoped to that tenant. Returns a display-safe error string,
  /// or null on success.
  Future<String?> _provisionShop(String code) async {
    try {
      await _api.call('has_users', {'activation_code': code});
    } on CloudApiException catch (e) {
      return e.message;
    }
    _api.activationCode = code;
    webWrite(_activationKey, code);
    return null;
  }
}

/// [SessionStore] that persists the sign-in envelope in browser
/// [localStorage]. The envelope's `token` is the real `pos-api` JWT (the
/// browser's only credential), captured from [CloudApiClient] on save and
/// re-attached to it on [load] so authenticated calls keep working after a
/// reload.
class WebSessionStore implements SessionStore {
  static const String _key = 'pos.session';

  final CloudApiClient _api;
  WebSessionStore(this._api);

  @override
  Future<void> save(SessionData session) async {
    // Store the live bearer token (set by login) rather than the throwaway
    // nonce, so a browser reload resumes the same server session.
    final token = _api.token ?? session.token;
    webWrite(
      _key,
      jsonEncode({
        'userId': session.userId,
        'token': token,
        'issuedAt': session.issuedAt.toIso8601String(),
        'expiresAt': session.expiresAt.toIso8601String(),
      }),
    );
  }

  @override
  Future<SessionData?> load() async {
    final raw = webRead(_key);
    if (raw == null) return null;
    try {
      final session = SessionData.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
      if (session.isExpired()) {
        await clear();
        return null;
      }
      // Rehydrate the bearer token so the repositories are authenticated.
      _api.token = session.token;
      return session;
    } catch (_) {
      await clear();
      return null;
    }
  }

  @override
  Future<void> clear() async {
    webErase(_key);
    _api.token = null;
  }
}
