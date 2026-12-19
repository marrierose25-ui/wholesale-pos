import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';
import 'package:uuid/uuid.dart';

import 'core/auth/features.dart';
import 'core/backend/app_backend.dart';
import 'core/theme/app_design.dart';
import 'core/theme/app_theme.dart';
import 'features/dashboard/dashboard_screen.dart';
import 'features/dashboard/sales_by_day_screen.dart';
import 'core/theme/data_kit/period.dart';
import 'features/finance/finance_overview_screen.dart';
import 'features/inventory/inventory_screen_new.dart' as inventory_ui;
import 'features/inventory/purchased_screen.dart' as purchased_ui;
import 'features/auth/login_screen.dart';
import 'features/credit/credit_screen.dart' as credit_screen;
import 'features/customers/customers_screen.dart' as customers_screen;
import 'features/register/register_screen.dart';
import 'features/reports/reports_screen.dart';
import 'features/sales/new_sale_screen.dart';
import 'features/sales/sales_screen.dart';
import 'features/users/user_management_screen.dart';
import 'features/audit/audit_log_screen.dart';
import 'features/warehouse/warehouse_screen.dart';
import 'features/bulk_orders/bulk_orders_screen.dart' as bulk_ui;
import 'features/bulk_orders/to_take_screen.dart';
import 'features/pickups/pickups_screen.dart' as pickups_ui;
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'core/printing/print_actions.dart';
import 'core/printing/print_document.dart';
import 'core/printing/templates/day_report_print.dart';

/// The adaptive, storage-agnostic application shell shared by the native and
/// web builds. It owns only theming + the auth gate + the navigation layout;
/// every data read/write goes through the [AppBackend] seam, and the
/// platform-specific Settings / activation screens are supplied by that seam so
/// nothing here imports a `dart:io`-coupled widget.
///
/// The native entry (`main.dart`) wraps this in its device-license gate before
/// handing it a [NativeBackend]; the web entry (`main_web.dart`) hands it a
/// [CloudBackend] directly (its activation code is captured by the seam's
/// [AppBackend.buildActivationGate]).
/// Dev-only sample-data seeder. When the app is launched with
/// `--dart-define=SEED_SALES=<n>`, the signed-in shell creates `n` one-item
/// sales through the normal [AppBackend.sales] save path (cloud `insert_sale`
/// on web, SQLite on native) so the dashboard / register / history can be
/// eyeballed with real rows. Default 0 => completely inert in normal builds.
const int _devSeedSales = int.fromEnvironment('SEED_SALES', defaultValue: 0);
bool _devSeedStarted = false;

class PosRoot extends StatefulWidget {
  final AppBackend backend;
  final bool initialDarkMode;

  const PosRoot({
    super.key,
    required this.backend,
    required this.initialDarkMode,
  });

  @override
  State<PosRoot> createState() => _PosRootState();
}

class _PosRootState extends State<PosRoot> {
  late ThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _themeMode = widget.initialDarkMode ? ThemeMode.dark : ThemeMode.light;
  }

  Future<void> _toggleTheme(bool isDark) async {
    setState(() => _themeMode = isDark ? ThemeMode.dark : ThemeMode.light);
    // Await the write so the choice persists even if the app closes instantly.
    await widget.backend.setSetting(
      AppBackend.themeSettingKey,
      isDark ? 'dark' : 'light',
    );
  }

  @override
  Widget build(BuildContext context) {
    // Point the shared design tokens at the palette matching the active
    // brightness BEFORE building the tree, so every `AppDesign.xxx` colour the
    // screens read resolves to the right theme this frame.
    AppDesign.setMode(
      _themeMode == ThemeMode.light ? Brightness.light : Brightness.dark,
    );
    return MaterialApp(
      title: 'Wholesale POS',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: _themeMode,
      home: AuthGate(
        backend: widget.backend,
        isDarkMode: _themeMode == ThemeMode.dark,
        onToggleTheme: () => _toggleTheme(_themeMode == ThemeMode.light),
      ),
    );
  }
}

/// Decides between the activation step (web only), the login screen, and the
/// signed-in shell, and owns the "stay signed in" resume.
class AuthGate extends StatefulWidget {
  final AppBackend backend;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;

  const AuthGate({
    super.key,
    required this.backend,
    required this.isDarkMode,
    required this.onToggleTheme,
  });

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  User? _currentUser;
  bool _restoring = true;

  @override
  void initState() {
    super.initState();
    widget.backend.sessionInvalidated?.addListener(_onSessionInvalidated);
    _restoreSession();
  }

  @override
  void didUpdateWidget(covariant AuthGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) {
      oldWidget.backend.sessionInvalidated?.removeListener(
        _onSessionInvalidated,
      );
      widget.backend.sessionInvalidated?.addListener(_onSessionInvalidated);
    }
  }

  @override
  void dispose() {
    widget.backend.sessionInvalidated?.removeListener(_onSessionInvalidated);
    super.dispose();
  }

  /// The server refused the session (account disabled, deleted or revoked):
  /// treat it as signed out so the user lands on the login screen instead of
  /// a shell where every action fails (WEB-03).
  void _onSessionInvalidated() {
    if (_currentUser == null) return;
    _onLogout();
  }

  /// On launch, resume the previous sign-in unless the user explicitly opted
  /// OUT (a stored '0'). Persistent sign-in is ON by default so a till that is
  /// simply closed and reopened does not demand the password again. A successful
  /// resume slides the session window forward.
  ///
  /// The whole resume is guarded: the `getById` check is a live `pos-api` call,
  /// so an expired/invalid session, a revoked account, or a flaky/offline
  /// network would otherwise throw out of this async body BEFORE `_restoring`
  /// is cleared — leaving the app stuck on an infinite loading spinner after a
  /// reopen. Any failure (or a hang, via the timeout) falls through to the
  /// login screen instead. The persisted session is left intact so a later
  /// launch can retry; a successful login overwrites it with a fresh token.
  Future<void> _restoreSession() async {
    User? restored;
    try {
      final remember = await widget.backend.getSetting(
        SessionStore.rememberKey,
      );
      if (remember != '0') {
        final session = await widget.backend.session.load();
        if (session != null) {
          restored = await widget.backend.users
              .getById(session.userId)
              .timeout(const Duration(seconds: 12));
          if (restored != null) {
            await widget.backend.session.save(
              SessionData.create(
                restored.id,
                lifetime: SessionStore.defaultLifetime,
              ),
            );
          }
        }
      }
    } catch (_) {
      restored = null;
    }
    if (!mounted) return;
    setState(() {
      _currentUser = restored;
      _restoring = false;
    });
  }

  Future<void> _onLoginSuccess(User user) async {
    setState(() => _currentUser = user);
    final remember = await widget.backend.getSetting(SessionStore.rememberKey);
    if (remember != '0') {
      await widget.backend.session.save(
        SessionData.create(user.id, lifetime: SessionStore.defaultLifetime),
      );
    } else {
      // Remember-off: never leave a stale session that could auto-resume.
      await widget.backend.session.clear();
    }
  }

  Future<void> _onLogout() async {
    await widget.backend.session.clear();
    if (!mounted) return;
    setState(() => _currentUser = null);
  }

  @override
  Widget build(BuildContext context) {
    if (_restoring) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    // Web must capture the shop's activation code (its tenant identity) before
    // any login attempt; native tills are already licensed when we get here.
    if (!widget.backend.isProvisioned) {
      return widget.backend.buildActivationGate(onReady: () => setState(() {}));
    }
    if (_currentUser == null) {
      return LoginScreen(
        userRepository: widget.backend.users,
        onLoginSuccess: _onLoginSuccess,
        shopNameLoader: () async {
          try {
            return (await widget.backend.shopProfile?.get())?.name;
          } catch (_) {
            return null;
          }
        },
        onForgetShop: widget.backend.canForgetShop
            ? () async {
                await widget.backend.forgetShop();
                if (mounted) setState(() {});
              }
            : null,
      );
    }

    return MainScaffold(
      backend: widget.backend,
      currentUser: _currentUser!,
      onLogout: _onLogout,
      isDarkMode: widget.isDarkMode,
      onToggleTheme: widget.onToggleTheme,
    );
  }
}

/// The signed-in navigation shell: an adaptive sidebar (wide) / drawer + pill
/// (phone) hosting every screen. Screens take repositories from the seam, so
/// this widget is identical for SQLite and cloud data.
class MainScaffold extends StatefulWidget {
  final AppBackend backend;
  final User currentUser;
  final VoidCallback onLogout;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;

  const MainScaffold({
    super.key,
    required this.backend,
    required this.currentUser,
    required this.onLogout,
    required this.isDarkMode,
    required this.onToggleTheme,
  });

  @override
  State<MainScaffold> createState() => _MainScaffoldState();
}

class _MainScaffoldState extends State<MainScaffold>
    with SingleTickerProviderStateMixin {
  int _selectedIndex = 0;

  /// Feature key at each nav position, rebuilt every frame from the account's
  /// ticks. Lets tab-change / sale-complete handlers resolve the current screen
  /// without hard-coded indexes (the visible set differs per account).
  List<String> _navFeatureKeys = const [];

  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  final GlobalKey<RegisterScreenState> _registerKey =
      GlobalKey<RegisterScreenState>();
  final GlobalKey<DashboardScreenState> _dashboardKey =
      GlobalKey<DashboardScreenState>();
  final GlobalKey<ReportsScreenState> _reportsKey =
      GlobalKey<ReportsScreenState>();
  final GlobalKey<SalesScreenState> _salesKey = GlobalKey<SalesScreenState>();
  final GlobalKey<FinanceOverviewScreenState> _financeKey =
      GlobalKey<FinanceOverviewScreenState>();

  /// Warehouse tab handle. Only mounted when the seam supplies a repository
  /// (native); the browser build leaves it null, so this GlobalKey's
  /// currentState is always null there and every hook below is a no-op.
  final GlobalKey<WarehouseScreenState> _warehouseKey =
      GlobalKey<WarehouseScreenState>();

  /// Inventory tab handle — same seam pattern as the warehouse key: mounted
  /// only when the backend exposes an [InventoryRepository].
  final GlobalKey<inventory_ui.InventoryScreenState> _inventoryKey =
      GlobalKey<inventory_ui.InventoryScreenState>();
  final GlobalKey<purchased_ui.PurchasedScreenState> _purchasedKey =
      GlobalKey<purchased_ui.PurchasedScreenState>();
  // The Pickups screen owns its own refresh after a detail write; an untyped
  // key is enough to keep the instance stable across tab rebuilds.
  final GlobalKey _pickupsKey = GlobalKey();

  /// The dashboard "Bulk orders unpaid" tile writes the tab index the
  /// BulkOrdersScreen should switch to.
  final ValueNotifier<int> _bulkOrdersTabRequest = ValueNotifier<int>(0);

  /// R3-G5: number of released bulk orders that still have untaken quantity,
  /// shown as the badge on the "To take" nav entry.
  int _toTakeCount = 0;

  /// Drives the quick fade-in that plays whenever a tab becomes visible.
  late final AnimationController _tabFadeController = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
  );
  final Curve _tabFadeCurve = Curves.easeOut;

  @override
  void dispose() {
    _tabFadeController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _maybeRunDevSeed();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshToTakeBadge());
  }

  /// R3-G5: the "To take" badge counts released orders with untaken qty.
  Future<void> _refreshToTakeBadge() async {
    final repo = widget.backend.bulkOrders;
    final user = widget.currentUser;
    if (repo == null ||
        !(user.role == 'OWNER' || user.can('bulk_orders_take'))) {
      return;
    }
    try {
      final list = await repo.list(status: 'OPEN');
      var count = 0;
      for (final o in list) {
        if (!o.isOpen || !o.isReleased) continue;
        var full = o;
        if (o.takes.isEmpty) {
          try {
            full = await repo.get(o.id);
          } catch (_) {
            // Fall back to the list row when the detail read fails.
          }
        }
        final untaken = full.lines.any(
          (l) => !l.isDeleted && BulkOrderMath.untaken(l, full.takes) > 0,
        );
        if (untaken) count += 1;
      }
      if (mounted && count != _toTakeCount) {
        setState(() => _toTakeCount = count);
      }
    } catch (_) {
      // The badge is decoration; a failed read leaves it unchanged.
    }
  }

  void _maybeRunDevSeed() {
    if (_devSeedSales <= 0 || _devSeedStarted) return;
    _devSeedStarted = true;
    unawaited(_runDevSeed(_devSeedSales));
  }

  /// Creates [count] one-item sales via the backend's normal save path so the
  /// redesigned screens can be tested with real data. Sales must come from
  /// inventory now, so the seed sells real stocked products from the first
  /// POS-enabled store. Best-effort: any failure (offline, unauthenticated,
  /// no sellable stock) is logged and swallowed, never crash the shell.
  Future<void> _runDevSeed(int count) async {
    const uid = Uuid();
    try {
      final posInventory = widget.backend.posInventory;
      if (posInventory == null) {
        AppLogger.warn('[dev-seed] skipped: no POS inventory repository');
        return;
      }
      final stores = await posInventory.getSellableStores();
      if (stores.isEmpty) {
        AppLogger.warn('[dev-seed] skipped: no POS-enabled store');
        return;
      }
      final store = stores.first;
      final matches = await posInventory.searchProducts(
        storeId: store.id,
        query: '',
        limit: 50,
      );
      final sellable = matches.where((m) => m.onHandMilliunits > 0).toList();
      if (sellable.isEmpty) {
        AppLogger.warn('[dev-seed] skipped: no stocked products');
        return;
      }
      final shift = await widget.backend.shifts.ensureActiveShift(
        widget.currentUser.id,
        userId: widget.currentUser.id,
      );
      var done = 0;
      // Remaining stock per product across the seed run — matches are a
      // snapshot, so each posted sale decrements the local tally to keep
      // later lines inside what the store actually holds.
      final remaining = {
        for (final m in sellable) m.product.id: m.onHandMilliunits,
      };
      for (var i = 0; i < count; i++) {
        final match = sellable[i % sellable.length];
        final product = match.product;
        // Never seed more than the store holds: cap each line at the
        // remaining on-hand so the conditional deduction cannot fail.
        final available = remaining[product.id] ?? 0;
        if (available < 1000) continue;
        final qtyMilli = ((1 + (i % 4)) * 1000).clamp(1000, available);
        remaining[product.id] = available - qtyMilli;
        // Demo lines bill in the smallest stock unit: the quantity stays
        // 1:1 with stored milliunits and the catalogue price (quoted per
        // the biggest unit) is scaled down to match.
        final factor0 = product.unitFactorMilliunitsAt(0);
        final unitPrice =
            (product.sellingPriceMinorUnits * 1000 + factor0 ~/ 2) ~/ factor0;
        final lineTotal =
            MoneyUtils.tryLineTotalMinorUnits(unitPrice, qtyMilli) ?? 0;
        if (lineTotal <= 0) continue;
        final saleId = uid.v4();
        final receipt = await widget.backend.sales.nextReceiptNumber(
          userId: widget.currentUser.id,
        );
        final item = SaleItem(
          id: uid.v4(),
          saleId: saleId,
          productId: product.id,
          stockStoreId: store.id,
          productNameSnapshot: product.name,
          unitPriceSnapshotMinorUnits: unitPrice,
          quantityText:
              '${MoneyUtils.milliunitsToString(qtyMilli)} ${product.stockUnit}',
          billingQuantityMilliunits: qtyMilli,
          lineDiscountMinorUnits: 0,
          lineTotalMinorUnits: lineTotal,
        );
        final sale = Sale(
          id: saleId,
          receiptNumber: receipt,
          cashierId: widget.currentUser.id,
          deviceId: widget.backend.deviceId,
          shiftId: shift.id,
          paymentMethod: i % 3 == 0 ? 'BANK' : 'CASH',
          subtotalMinorUnits: lineTotal,
          discountMinorUnits: 0,
          totalMinorUnits: lineTotal,
          amountPaidMinorUnits: lineTotal,
          changeMinorUnits: 0,
          createdAt: DateTime.now(),
          items: [item],
        );
        await widget.backend.sales.saveSale(sale);
        done++;
      }
      AppLogger.info('[dev-seed] created $done/$count sample sales');
      if (mounted) _refreshDataScreens();
    } catch (e) {
      AppLogger.warn('[dev-seed] aborted: $e');
    }
  }

  /// Silent background refreshes so every data screen shows the latest
  /// figures the moment it is looked at — no manual refresh needed. Each loader
  /// is guarded by its GlobalKey, so a screen the account can't open (null
  /// currentState) is simply skipped.
  void _refreshDataScreens() {
    unawaited(_refreshToTakeBadge());
    _dashboardKey.currentState?.loadDashboard(silent: true);
    _salesKey.currentState?.refresh();
    _registerKey.currentState?.loadData(silent: true);
    _financeKey.currentState?.load(silent: true);
    _warehouseKey.currentState?.refresh(silent: true);
    _inventoryKey.currentState?.refresh(silent: true);
    _purchasedKey.currentState?.refresh(silent: true);
    _reportsKey.currentState?.loadReports();
  }

  /// Reloads the screen at a nav position, resolved through the current
  /// feature-key mapping. Unknown / unmounted positions are ignored.
  void _loadScreen(int index, {bool silent = false}) {
    if (index < 0 || index >= _navFeatureKeys.length) return;
    switch (_navFeatureKeys[index]) {
      case 'dashboard':
        _dashboardKey.currentState?.loadDashboard(silent: silent);
      case 'pos':
        _salesKey.currentState?.refresh();
      case 'register':
        _registerKey.currentState?.loadData(silent: silent);
      case 'finance':
        _financeKey.currentState?.load(silent: silent);
      case 'warehouse':
        _warehouseKey.currentState?.refresh(silent: silent);
      case 'inventory':
        _inventoryKey.currentState?.refresh(silent: silent);
      case 'purchased':
        _purchasedKey.currentState?.refresh(silent: silent);
      case 'reports':
        _reportsKey.currentState?.loadReports();
    }
  }

  /// The Pickups screen's owner-only swap entry: opens the sale checkout in
  /// swap mode against the waiting order. Returns null-safe no-op pieces are
  /// checked inside — a backend without the checkout deps just explains.
  pickups_ui.PickupSwapLauncher _pickupSwapLauncher(
    AppBackend backend,
    User user,
  ) {
    return (
      ctx, {
      required order,
      required cancelMilliunits,
      required refundMinor,
    }) async {
      final inventory = backend.posInventory;
      final credit = backend.credit;
      final pickups = backend.pickups;
      if (inventory == null || credit == null || pickups == null) {
        await showResult(
          ctx,
          ok: false,
          title: 'Swap checkout unavailable',
          detail: 'Swap checkout is unavailable on this device.',
        );
        return;
      }
      final result = await Navigator.of(ctx).push<(String, String?)>(
        MaterialPageRoute<(String, String?)>(
          builder: (_) => NewSaleScreen(
            saleRepository: backend.sales,
            shiftRepository: backend.shifts,
            inventoryRepository: inventory,
            creditRepository: credit,
            deviceId: backend.deviceId,
            currentUser: user,
            swap: SaleSwapRequest(
              saleId: order.saleId,
              cancelMilliunits: cancelMilliunits,
              refundMinor: refundMinor,
              customerId: order.customerId ?? '',
              customerName: order.customerName,
              pickups: pickups,
            ),
          ),
        ),
      );
      if (result != null) _refreshDataScreens();
    };
  }

  /// Single funnel for every tab change: switch, then silently re-pull that
  /// screen's data so it is never stale when landed on.
  void _selectTab(int index) {
    setState(() => _selectedIndex = index);
    _loadScreen(index, silent: true);
  }

  /// Android's system back used to close the app from any tab. Treat it as
  /// "return to the first tab" instead, and only let the system exit from
  /// there. Wrapped around the tab content so a pushed route or an open sheet
  /// keeps its own, normal back behaviour.
  Widget _backGuard(Widget child) {
    return PopScope(
      canPop: _selectedIndex == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _selectTab(0);
      },
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final backend = widget.backend;
    final user = widget.currentUser;

    // Completing a sale refreshes every data screen; the POS tab itself
    // resets its cart for the next customer (Round 3: no jump to Register).
    void onSaleCompleted() => _refreshDataScreens();

    VoidCallback? openTab(String key) {
      if (!_navFeatureKeys.contains(key)) return null;
      return () {
        final index = _navFeatureKeys.indexOf(key);
        if (index >= 0) _selectTab(index);
      };
    }

    final salesScreen = SalesScreen(
      key: _salesKey,
      saleRepository: backend.sales,
      shiftRepository: backend.shifts,
      inventoryRepository: backend.posInventory,
      creditRepository: backend.credit,
      deviceId: backend.deviceId,
      currentUser: user,
      onSaleCompleted: onSaleCompleted,
      onOpenSalesHistory: user.can('history')
          ? () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SalesByDayScreen(
                  saleRepository: backend.sales,
                  currentUser: user,
                  pickupRepository: backend.pickups,
                  creditRepository: backend.credit,
                  inventoryRepository: backend.posInventory,
                  onSaleVoided: _refreshDataScreens,
                  initialPeriod: DataPeriodPreset.today,
                ),
              ),
            )
          : null,
      onOpenPickups: openTab('pickups'),
    );
    final registerScreen = RegisterScreen(
      key: _registerKey,
      onShiftUpdated: _refreshDataScreens,
      currentUser: user,
      shiftRepository: backend.shifts,
      saleRepository: backend.sales,
      pickupRepository: backend.pickups,
      creditRepository: backend.credit,
      inventoryRepository: backend.posInventory,
      onPrintDayReport: (context, day) => printDocument(
        context,
        () async => loadAndBuildDayReport(
          shifts: backend.shifts,
          sales: backend.sales,
          userId: user.id,
          day: day,
          header: await loadPrintHeader(),
        ),
        printFileName('DayReport', '', date: day),
      ),
    );
    final settingsScreen = backend.settingsScreen(
      currentUser: user,
      onLogout: widget.onLogout,
      isDarkMode: widget.isDarkMode,
      onToggleTheme: widget.onToggleTheme,
    );

    // One destination per feature the account is ticked for, in registry order.
    // Owner bypasses the ticks (User.can returns true for everything). Settings
    // is always appended last so every account can log out / change theme.
    final entries = <_ShellDestination>[];
    void add(String key, Widget screen) {
      if (!user.can(key)) return;
      final def = kFeatures.firstWhere((f) => f.key == key);
      entries.add(_ShellDestination(key, def.label, def.icon, screen));
    }

    add(
      'dashboard',
      DashboardScreen(
        key: _dashboardKey,
        saleRepository: backend.sales,
        reporting: backend.reporting,
        creditRepository: backend.credit,
        stockOperationsRepository: backend.stockOperations,
        pickupRepository: backend.pickups,
        bulkOrderRepository: backend.bulkOrders,
        posInventoryRepository: backend.posInventory,
        currentUser: user,
        onOpenInventory: () {
          final idx = _navFeatureKeys.indexOf('inventory');
          if (idx >= 0) _selectTab(idx);
        },
        onOpenPickups: () {
          final idx = _navFeatureKeys.indexOf('pickups');
          if (idx >= 0) _selectTab(idx);
        },
        onOpenBulkOrders: () {
          final idx = _navFeatureKeys.indexOf('bulk_orders');
          if (idx >= 0) {
            _bulkOrdersTabRequest.value = 2; // Unpaid
            _selectTab(idx);
          }
        },
      ),
    );
    add('pos', salesScreen);

    // Credit / receivables rides the same till permission as the loan sales
    // that create the debt (pos-api gates the credit actions on 'pos' too).
    final credit = backend.credit;
    if (credit != null && user.can('pos')) {
      entries.add(
        _ShellDestination(
          'credit',
          'Credit',
          CupertinoIcons.money_dollar_circle,
          credit_screen.CreditScreen(
            creditRepository: credit,
            shiftRepository: backend.shifts,
            currentUser: user,
            onDataChanged: _refreshDataScreens,
            bulkOrders: backend.bulkOrders,
            saleRepository: backend.sales,
          ),
        ),
      );
      // The customer directory feeds the checkout picker and the Credit
      // desk — same till permission, same repository.
      entries.add(
        _ShellDestination(
          'customers',
          'Customers',
          CupertinoIcons.person_2,
          customers_screen.CustomersScreen(
            creditRepository: credit,
            currentUser: user,
            onDataChanged: _refreshDataScreens,
            shiftRepository: backend.shifts,
            bulkOrders: backend.bulkOrders,
            saleRepository: backend.sales,
          ),
        ),
      );
    }

    // Purchase history is a separate destination, gated by the existing
    // Purchased permission and by a backend with a persisted purchase source.
    final directPurchases = backend.directPurchases;
    if (user.can('purchased') && directPurchases != null) {
      entries.add(
        _ShellDestination(
          'purchased',
          'Purchased',
          CupertinoIcons.bag,
          purchased_ui.PurchasedScreen(
            key: _purchasedKey,
            directPurchaseRepository: directPurchases,
            productRepository: backend.products,
            inventoryRepository: backend.inventory,
            onDataChanged: _refreshDataScreens,
            embedded: true,
            currentUser: user,
          ),
        ),
      );
    }

    add('register', registerScreen);
    add(
      'finance',
      FinanceOverviewScreen(
        key: _financeKey,
        financeRepository: backend.finance,
        currentUser: user,
      ),
    );
    // Warehouse Picklists. Only rendered when the backend seam exposes a
    // repository. The tab is shown when the account holds either warehouse
    // tick; picklists arrive automatically from POS sales.
    final picklists = backend.picklists;
    if (picklists != null &&
        (user.can(FeatureDef.warehouse) ||
            user.can(FeatureDef.warehouseFill))) {
      final def = kFeatures.firstWhere((f) => f.key == FeatureDef.warehouse);
      entries.add(
        _ShellDestination(
          FeatureDef.warehouse,
          def.label,
          def.icon,
          WarehouseScreen(
            key: _warehouseKey,
            repository: picklists,
            currentUser: user,
          ),
        ),
      );
    }
    // Inventory foundation: stores + per-store product stock. Only rendered
    // when the backend seam exposes a repository; gated by the `inventory`
    // feature tick like every other tab.
    final inventory = backend.inventory;
    if (inventory != null && user.can('inventory')) {
      entries.add(
        _ShellDestination(
          'inventory',
          'Inventory',
          CupertinoIcons.cube,
          inventory_ui.InventoryScreen(
            key: _inventoryKey,
            repository: inventory,
            currentUser: user,
            conflictRepository: backend.inventoryConflicts,
            stockOperationsRepository: backend.stockOperations,
            productRepository: backend.products,
            productImageRepository: backend.productImages,
            purchaseOrderRepository: backend.purchaseOrders,
            directPurchaseRepository: backend.directPurchases,
            reporting: backend.reporting,
          ),
        ),
      );
    }
    final pickups = backend.pickups;
    if (pickups != null && user.can('pickups')) {
      final def = kFeatures.firstWhere((f) => f.key == 'pickups');
      entries.add(
        _ShellDestination(
          'pickups',
          def.label,
          def.icon,
          pickups_ui.PickupsScreen(
            key: _pickupsKey,
            repository: pickups,
            currentUser: user,
            onDataChanged: _refreshDataScreens,
            swapLauncher: _pickupSwapLauncher(backend, user),
          ),
        ),
      );
    }
    final bulkOrders = backend.bulkOrders;
    if (bulkOrders != null &&
        (user.can('bulk_orders') || user.can('bulk_orders_take'))) {
      final def = kFeatures.firstWhere((f) => f.key == 'bulk_orders');
      entries.add(
        _ShellDestination(
          'bulk_orders',
          def.label,
          def.icon,
          bulk_ui.BulkOrdersScreen(
            repository: bulkOrders,
            currentUser: user,
            creditRepository: backend.credit,
            posInventory: backend.posInventory,
            onDataChanged: _refreshDataScreens,
            tabRequest: _bulkOrdersTabRequest,
          ),
        ),
      );
    }
    if (bulkOrders != null &&
        (user.role == 'OWNER' || user.can('bulk_orders_take'))) {
      entries.add(
        _ShellDestination(
          'to_take',
          'To take',
          CupertinoIcons.checkmark_square,
          ToTakeScreen(
            repository: bulkOrders,
            currentUser: user,
            posInventory: backend.posInventory,
            onDataChanged: _refreshDataScreens,
          ),
        ),
      );
    }
    add(
      'reports',
      ReportsScreen(
        key: _reportsKey,
        saleRepository: backend.sales,
        reporting: backend.reporting,
        directPurchases: backend.directPurchases,
        purchaseReceipts: backend.purchaseReceipts,
        inventory: backend.inventory,
        stockOperations: backend.stockOperations,
        credit: backend.credit,
        products: backend.products,
        bulkOrders: backend.bulkOrders,
        pickups: backend.pickups,
        shiftRepository: backend.shifts,
        currentUser: user,
      ),
    );
    add(
      'users',
      UserManagementScreen(userRepository: backend.users, currentUser: user),
    );
    add(
      'audit',
      AuditLogScreen(saleRepository: backend.sales, currentUser: user),
    );
    // Settings is always visible regardless of ticks (logout / theme).
    entries.add(
      _ShellDestination(
        'settings',
        'Settings',
        CupertinoIcons.gear,
        settingsScreen,
      ),
    );

    _navFeatureKeys = [for (final e in entries) e.key];
    final screens = [for (final e in entries) e.screen];
    if (_selectedIndex >= screens.length) _selectedIndex = 0;
    final settingsIndex = screens.length - 1;

    final allNavItems = [
      for (var i = 0; i < entries.length; i++)
        _NavItem(
          i,
          entries[i].icon,
          entries[i].label,
          badge: entries[i].key == 'to_take' ? _toTakeCount : 0,
        ),
    ];
    // The first [pillCount] destinations lead the bottom pill; the rest live in
    // the hamburger drawer. At most 5, but never more than the visible count.
    final pillCount = entries.length < 5 ? entries.length : 5;
    final pillItems = allNavItems.take(pillCount).toList();
    final drawerItems = allNavItems.skip(pillCount).toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 600;
        if (isCompact) {
          return Scaffold(
            key: _scaffoldKey,
            backgroundColor: AppDesign.bg,
            extendBody: false,
            // Slim menu strip only — every tab screen draws its own titled
            // header, so a second title here read as a duplicate header.
            appBar: AppBar(
              toolbarHeight: 44,
              backgroundColor: AppDesign.bg,
              leading: IconButton(
                icon: const Icon(CupertinoIcons.line_horizontal_3),
                onPressed: () => _scaffoldKey.currentState?.openDrawer(),
              ),
            ),
            drawer: _buildDrawer(context, drawerItems),
            body: _backGuard(_tabSwitcher(screens)),
            bottomNavigationBar: _mobilePillNav(pillItems),
          );
        }

        // Linear sidebar: 220–240px, elevated surface, hairline divider.
        final sidebarWidth = constraints.maxWidth < 900 ? 220.0 : 240.0;
        return Scaffold(
          body: Row(
            children: [
              Container(
                width: sidebarWidth,
                decoration: BoxDecoration(
                  color: AppDesign.card,
                  border: Border(right: BorderSide(color: AppDesign.cardBorder)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.all(20.0),
                      child: Row(
                        children: [
                          Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: AppDesign.primary,
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: const Center(
                              child: Text(
                                'W',
                                style: TextStyle(
                                  color: AppDesign.onPrimary,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 15,
                                  fontFamily: AppDesign.fontBody,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Flexible(
                            child: Text(
                              'Wholesale POS',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                                letterSpacing: -0.3,
                                color: AppDesign.textHi,
                                fontFamily: AppDesign.fontBody,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        children: [
                          for (final it in allNavItems)
                            _buildNavItem(
                              it.index,
                              it.icon,
                              it.label,
                              it.badge,
                            ),
                        ],
                      ),
                    ),
                    Divider(color: AppDesign.stroke, thickness: 1),
                    InkWell(
                      onTap: () => _selectTab(settingsIndex),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 20,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 32,
                              height: 32,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppDesign.primary,
                              ),
                              child: Center(
                                child: IdentityAvatar(
                                  identity: widget.currentUser.username,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    widget.currentUser.username,
                                    style: TextStyle(
                                      fontWeight: FontWeight.w600,
                                      fontSize: 12.5,
                                      color: AppDesign.textHi,
                                      fontFamily: AppDesign.fontBody,
                                    ),
                                  ),
                                  Text(
                                    widget.currentUser.role,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      color: AppDesign.textLo,
                                      fontFamily: AppDesign.fontData,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              CupertinoIcons.gear,
                              size: 16,
                              color: AppDesign.textLo,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(child: _backGuard(_tabSwitcher(screens))),
            ],
          ),
        );
      },
    );
  }

  /// Fades each tab in as it becomes visible. Deliberately NOT an
  /// AnimatedSwitcher: that keeps the old and new subtree alive at once, and
  /// both would mount the same GlobalKeys ("Multiple widgets used the same
  /// GlobalKey"). A single IndexedStack + fade keeps every screen mounted
  /// exactly once while still feeling smooth.
  Widget _tabSwitcher(List<Widget> screens) {
    return _TabFadeTransition(
      controller: _tabFadeController,
      curve: _tabFadeCurve,
      child: KeyedSubtree(
        key: ValueKey(_selectedIndex),
        child: IndexedStack(index: _selectedIndex, children: screens),
      ),
    );
  }

  /// Floating pill bottom nav for phones. Renders exactly the role's
  /// primary destinations; everything else lives behind the app-bar menu
  /// icon that opens the drawer.
  Widget _mobilePillNav(List<_NavItem> items) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        child: Container(
          height: 62,
          decoration: BoxDecoration(
            color: AppDesign.bgElevated,
            borderRadius: BorderRadius.circular(AppDesign.radiusPill),
            border: Border.all(color: AppDesign.stroke),
            boxShadow: AppDesign.cardShadow(),
          ),
          child: Material(
            type: MaterialType.transparency,
            borderRadius: BorderRadius.circular(AppDesign.radiusPill),
            child: Row(
              children: [
                for (final it in items) Expanded(child: _pillItem(it)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _pillItem(_NavItem it) {
    final sel = _selectedIndex == it.index;
    return InkWell(
      onTap: () => _selectTab(it.index),
      borderRadius: BorderRadius.circular(AppDesign.radiusPill),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: sel
                      ? AppDesign.accent.withValues(alpha: 0.14)
                      : Colors.transparent,
                ),
                child: Icon(
                  it.icon,
                  size: 22,
                  color: sel ? AppDesign.accent : AppDesign.textLo,
                ),
              ),
              if (it.badge > 0)
                Positioned(
                  right: -4,
                  top: -2,
                  child: _NavBadge(count: it.badge),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            it.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: sel ? FontWeight.w700 : FontWeight.w500,
              color: sel ? AppDesign.accent : AppDesign.textLo,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNavItem(int index, IconData icon, String label, int badge) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: _SidebarNavButton(
        icon: icon,
        label: label,
        badge: badge,
        selected: _selectedIndex == index,
        onTap: () => _selectTab(index),
      ),
    );
  }

  /// Slide-out navigation for compact (phone) widths. Mirrors the sidebar's
  /// destinations; selecting one also closes the drawer.
  Widget _buildDrawer(BuildContext context, List<_NavItem> drawerItems) {
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: AppDesign.primary,
                    ),
                    child: Center(
                      child: IdentityAvatar(
                        identity: widget.currentUser.username,
                        fontSize: 14,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.currentUser.username,
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 12.5,
                            color: AppDesign.textHi,
                            fontFamily: AppDesign.fontBody,
                          ),
                        ),
                        Text(
                          widget.currentUser.role,
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppDesign.textLo,
                            fontFamily: AppDesign.fontData,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Divider(color: AppDesign.stroke, height: 1),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                children: [
                  for (final item in drawerItems)
                    ListTile(
                      selected: _selectedIndex == item.index,
                      selectedTileColor: AppDesign.tertiaryFill,
                      selectedColor: AppDesign.accent,
                      leading: Icon(
                        item.icon,
                        size: 18,
                        color: _selectedIndex == item.index
                            ? AppDesign.accent
                            : AppDesign.textLo,
                      ),
                      title: Text(
                        item.label,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: _selectedIndex == item.index
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: _selectedIndex == item.index
                              ? AppDesign.accent
                              : AppDesign.textLo,
                          fontFamily: AppDesign.fontBody,
                        ),
                      ),
                      trailing: item.badge > 0
                          ? _NavBadge(count: item.badge)
                          : null,
                      onTap: () {
                        _selectTab(item.index);
                        Navigator.of(context).pop();
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A navigation destination shared by the desktop sidebar and the mobile drawer.
class _NavItem {
  final int index;
  final IconData icon;
  final String label;
  final int badge;

  const _NavItem(this.index, this.icon, this.label, {this.badge = 0});
}

/// Round 3 shell sidebar item: selected item is a green pill with white text,
/// hover grey, same icons.
class _SidebarNavButton extends StatefulWidget {
  final IconData icon;
  final String label;
  final int badge;
  final bool selected;
  final VoidCallback onTap;

  const _SidebarNavButton({
    required this.icon,
    required this.label,
    required this.badge,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_SidebarNavButton> createState() => _SidebarNavButtonState();
}

class _SidebarNavButtonState extends State<_SidebarNavButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final fg = selected ? Colors.white : AppDesign.textStrong;
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          decoration: BoxDecoration(
            color: selected
                ? AppDesign.primary
                : _hover
                ? AppDesign.tertiaryFill
                : Colors.transparent,
            borderRadius: BorderRadius.circular(AppDesign.pillRadius),
          ),
          child: Row(
            children: [
              Icon(widget.icon, size: 19, color: fg),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  widget.label,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: fg,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ),
              if (widget.badge > 0) ...[
                const SizedBox(width: 6),
                _NavBadge(count: widget.badge, onPill: selected),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Small round count badge on a nav entry.
class _NavBadge extends StatelessWidget {
  final int count;
  final bool onPill;

  const _NavBadge({required this.count, this.onPill = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minWidth: 18),
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: onPill ? Colors.white : AppDesign.amountRed,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        style: TextStyle(
          color: onPill ? AppDesign.amountRed : Colors.white,
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          fontFamily: AppDesign.fontBody,
          height: 1.1,
        ),
      ),
    );
  }
}

/// A feature-tab destination built per-account in [MainScaffold.build]: the
/// feature key (for tab-refresh + register-landing resolution), its nav label /
/// icon, and the already-constructed screen widget for the IndexedStack.
class _ShellDestination {
  final String key;
  final String label;
  final IconData icon;
  final Widget screen;

  const _ShellDestination(this.key, this.label, this.icon, this.screen);
}

/// Fades [child] in whenever its key changes (i.e. a different tab is shown),
/// driven by a shared controller owned by the shell. Only ever mounts one
/// subtree at a time, so screen GlobalKeys stay unique.
class _TabFadeTransition extends StatefulWidget {
  final AnimationController controller;
  final Curve curve;
  final Widget child;

  const _TabFadeTransition({
    required this.controller,
    required this.curve,
    required this.child,
  });

  @override
  State<_TabFadeTransition> createState() => _TabFadeTransitionState();
}

class _TabFadeTransitionState extends State<_TabFadeTransition> {
  late Object? _lastKey = widget.child.key;
  late final CurvedAnimation _animation = CurvedAnimation(
    parent: widget.controller,
    curve: widget.curve,
  );

  @override
  void initState() {
    super.initState();
    widget.controller
      ..value = 0
      ..forward();
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(_TabFadeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.child.key != _lastKey) {
      _lastKey = widget.child.key;
      widget.controller
        ..value = 0
        ..forward();
    }
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(opacity: _animation, child: widget.child);
  }
}
