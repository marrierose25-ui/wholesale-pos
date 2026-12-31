import 'package:flutter/foundation.dart' show listEquals;
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import 'core/auth/features.dart';
import 'core/backend/app_backend.dart';
import 'features/settings/settings_screen.dart';
import 'core/shell/phone_frame.dart';
import 'core/shell/typing_room.dart';
import 'core/shell/missing_data_notice.dart';
import 'core/shell/refreshable_tab.dart';
import 'phone_shortcuts.dart';
import 'core/theme/app_design.dart';
import 'core/theme/app_theme.dart';
import 'features/dashboard/dashboard_screen.dart';
import 'features/dashboard/sales_by_day_screen.dart';
import 'core/theme/data_kit/period.dart';
import 'core/theme/ui_kit/ui_kit.dart';
import 'features/inventory/inventory_screen.dart' as inventory_ui;
import 'features/inventory/purchased_screen.dart' as purchased_ui;
import 'features/salesman/salesman_screen.dart';
import 'features/auth/login_screen.dart';
import 'features/customers/customers_screen.dart' as customers_screen;
import 'features/register/register_screen.dart';
import 'features/reports/reports_screen.dart';
import 'features/sales/sales_screen.dart';
import 'features/warehouse/warehouse_screen.dart';
import 'features/bulk_orders/bulk_orders_screen.dart' as bulk_ui;
import 'features/pickups/pickups_screen.dart' as pickups_ui;

import 'package:wholesale_pos_app/core/feedback/feedback.dart';

import 'core/printing/print_actions.dart';
import 'core/printing/print_document.dart';
import 'core/printing/templates/day_report_print.dart';
import 'core/requests/requests.dart';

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
  final _tapGuard = TapGuard.observer();

  @override
  void initState() {
    super.initState();
    _themeMode = widget.initialDarkMode ? ThemeMode.dark : ThemeMode.light;
  }

  Future<void> _toggleTheme(bool isDark) async {
    setState(() => _themeMode = isDark ? ThemeMode.dark : ThemeMode.light);
    AppDesign.rebuildAll(context);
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
      // Tells the web page that the theme changed (web/index.html).
      color: AppDesign.card,
      debugShowCheckedModeBanner: false,
      navigatorObservers: [_tapGuard],
      builder: (_, child) {
        final missing = widget.backend.dataMissing;
        return TapGuard(
          child: TypingRoom(
            child: missing == null || child == null
                ? child
                : MissingDataNotice(missing: missing, child: child),
          ),
        );
      },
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

  /// The saved sign-in is still good, but the server did not answer.
  bool _noAnswer = false;
  bool _refused = false;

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
    if (_restoring) _refused = true;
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
  /// reopen. No answer (or a hang, via the timeout) offers to try again: bad
  /// internet must not ask for the password. A refusal goes to the login screen.
  Future<void> _restoreSession() async {
    User? restored;
    SessionData? session;
    _refused = false;
    try {
      final remember = await widget.backend.getSetting(
        SessionStore.rememberKey,
      );
      if (remember != '0') {
        session = await widget.backend.session.load();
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
      if (!mounted) return;
      setState(() {
        _noAnswer = session != null && !_refused;
        _restoring = false;
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _currentUser = restored;
      _restoring = false;
    });
  }

  Widget _noAnswerPage() => Scaffold(
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Could not reach the server',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 20,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Check the internet. You are still signed in.',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppDesign.textMuted),
            ),
            const SizedBox(height: 20),
            BusyButton(
              label: 'Try again',
              onPressed: () async {
                setState(() {
                  _noAnswer = false;
                  _restoring = true;
                });
                await _restoreSession();
              },
            ),
            TextButton(
              onPressed: () => setState(() => _noAnswer = false),
              child: const Text('Sign in with a password'),
            ),
          ],
        ),
      ),
    ),
  );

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
    if (_noAnswer) return _noAnswerPage();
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
/// this widget is the same for SQLite and cloud data.
class MainScaffold extends StatefulWidget {
  final AppBackend backend;
  final User currentUser;
  final VoidCallback onLogout;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;

  /// Called after every change made here. A till uses it to wake its sync.
  final VoidCallback? onLocalChange;

  const MainScaffold({
    super.key,
    required this.backend,
    required this.currentUser,
    required this.onLogout,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.onLocalChange,
  });

  @override
  State<MainScaffold> createState() => MainScaffoldState();
}

class MainScaffoldState extends State<MainScaffold> {
  int _selectedIndex = 0;

  /// The signed-in person's row as last pulled; null until a pull changed it.
  User? _pulled;

  /// Pages and buttons follow a change of rights without signing out.
  Future<void> reloadUser() async {
    final now = await widget.backend.users.getById(widget.currentUser.id);
    final old = _pulled ?? widget.currentUser;
    if (!mounted || now == null) return;
    if (now.role == old.role && listEquals(now.permissions, old.permissions)) {
      return;
    }
    setState(() {
      _pulled = now;
      _selectedIndex = 0;
    });
  }

  /// Feature key at each nav position, rebuilt every frame from the account's
  /// ticks. Lets tab-change / sale-complete handlers resolve the current screen
  /// without hard-coded indexes (the visible set differs per account).
  List<String> _navFeatureKeys = const [];

  final GlobalKey<PhoneFrameState> _phoneKey = GlobalKey<PhoneFrameState>();
  final GlobalKey<RegisterScreenState> _registerKey =
      GlobalKey<RegisterScreenState>();
  final GlobalKey<DashboardScreenState> _dashboardKey =
      GlobalKey<DashboardScreenState>();
  final GlobalKey<ReportsScreenState> _reportsKey =
      GlobalKey<ReportsScreenState>();
  final GlobalKey<SalesScreenState> _salesKey = GlobalKey<SalesScreenState>();

  /// Warehouse tab handle. Only mounted when the seam supplies a repository
  /// (native); the browser build leaves it null, so this GlobalKey's
  /// currentState is always null there and every hook below is a no-op.
  final GlobalKey<WarehouseScreenState> _warehouseKey =
      GlobalKey<WarehouseScreenState>();

  /// To give count reported by the Warehouse screen; shown as
  /// the Warehouse nav entry's badge.
  int _warehouseBadge = 0;

  void _onWarehouseToGiveCount(int count) {
    if (count == _warehouseBadge) return;
    setState(() => _warehouseBadge = count);
  }

  /// Inventory tab handle — same seam pattern as the warehouse key: mounted
  /// only when the backend exposes an [InventoryRepository].
  final GlobalKey<inventory_ui.InventoryScreenState> _inventoryKey =
      GlobalKey<inventory_ui.InventoryScreenState>();
  final GlobalKey<purchased_ui.PurchasedScreenState> _purchasedKey =
      GlobalKey<purchased_ui.PurchasedScreenState>();
  final GlobalKey<SalesmanScreenState> _salesmanKey =
      GlobalKey<SalesmanScreenState>();
  // Untyped keys for the screens with private state classes.
  final GlobalKey _customersKey = GlobalKey();
  final GlobalKey _bulkOrdersKey = GlobalKey();

  /// Reloads the screen in view, and the Warehouse count in the menu. The
  /// others load when they are opened ([_selectTab]); in the browser every
  /// load is a counted server call.
  void refreshCurrent() {
    _loadScreen(_selectedIndex);
    if (_navFeatureKeys[_selectedIndex] != FeatureDef.warehouse) {
      _warehouseKey.currentState?.refresh(silent: true);
    }
  }

  void _onDataChanged() {
    widget.onLocalChange?.call();
    refreshCurrent();
  }

  /// Asks the screen at a nav position to reload its own data. A position the
  /// account can not see is ignored.
  void _loadScreen(int index) {
    if (index < 0 || index >= _navFeatureKeys.length) return;
    widget.backend.startPage();
    final key = _navFeatureKeys[index];
    if (key == 'pos') {
      _salesKey.currentState?.refresh();
      return;
    }
    if (key == 'reports') {
      _reportsKey.currentState?.loadReports(silent: true);
      return;
    }
    final State? state = switch (key) {
      'dashboard' => _dashboardKey.currentState,
      'register' => _registerKey.currentState,
      'warehouse' => _warehouseKey.currentState,
      'inventory' => _inventoryKey.currentState,
      'purchased' => _purchasedKey.currentState,
      'salesman' => _salesmanKey.currentState,
      'customers' => _customersKey.currentState,
      'bulk_orders' => _bulkOrdersKey.currentState,
      _ => null,
    };
    if (state is RefreshableTab) state.refreshTab();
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
          builder: (_) => SalesScreen(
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
      if (result != null) _onDataChanged();
    };
  }

  /// Single funnel for every tab change: switch, then silently re-pull that
  /// screen's data so it is never stale when landed on.
  void _selectTab(int index) {
    setState(() => _selectedIndex = index);
    _loadScreen(index);
  }

  /// Android's system back used to close the app from any tab. Treat it as
  /// "return to the first tab" instead, and only let the system exit from
  /// there. Wrapped around the tab content so a pushed route or an open sheet
  /// keeps its own, normal back behaviour.
  Widget _backGuard(Widget child) {
    return PopScope(
      canPop: _selectedIndex == 0 && !(_navFeatureKeys[_selectedIndex] == 'warehouse' && (_warehouseKey.currentState?.hasOpenCity ?? false)),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_phoneKey.currentState?.handleBack() ?? false) return;
        if (_navFeatureKeys[_selectedIndex] == 'warehouse' && (_warehouseKey.currentState?.closeCity() ?? false)) return;
        _selectTab(0);
      },
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final backend = widget.backend;
    final user = _pulled ?? widget.currentUser;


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
      onSaleCompleted: _onDataChanged,
      onOpenSalesHistory: user.can('history')
          ? () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SalesByDayScreen(
                  saleRepository: backend.sales,
                  currentUser: user,
                  pickupRepository: backend.pickups,
                  creditRepository: backend.credit,
                  inventoryRepository: backend.posInventory,
                  bulkOrders: backend.bulkOrders,
                  onSaleVoided: _onDataChanged,
                  initialPeriod: DataPeriodPreset.today,
                ),
              ),
            )
          : null,
      onOpenPickups: () { _warehouseKey.currentState?.openPickups(); openTab('warehouse')?.call(); },
    );
    actionRequests = backend.actionRequests;
    final registerScreen = RegisterScreen(
      key: _registerKey,
      onShiftUpdated: _onDataChanged,
      currentUser: user,
      getSetting: backend.getSetting,
      setSetting: backend.setSetting,
      shiftRepository: backend.shifts,
      saleRepository: backend.sales,
      pickupRepository: backend.pickups,
      creditRepository: backend.credit,
      inventoryRepository: backend.posInventory,
      workersPayRepository: backend.workersPay,
      directPurchaseRepository: backend.directPurchases,
      salesman: backend.salesman,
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
    final settingsScreen = SettingsScreen(
      currentUser: user,
      backend: backend,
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
        posInventoryRepository: backend.posInventory,
        bulkOrders: backend.bulkOrders,
        currentUser: user,
        onOpenInventory: () {
          final idx = _navFeatureKeys.indexOf('inventory');
          if (idx >= 0) _selectTab(idx);
        },
        onOpenPickups: () {
          _warehouseKey.currentState?.openPickups();
          final idx = _navFeatureKeys.indexOf('warehouse');
          if (idx >= 0) _selectTab(idx);
        },
      ),
    );
    add('pos', salesScreen);
    add('register', registerScreen);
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
            key: _bulkOrdersKey,
            repository: bulkOrders,
            currentUser: user,
            creditRepository: backend.credit,
            posInventory: backend.posInventory,
            saleRepository: backend.sales,
            productRepository: backend.products,
            onDataChanged: _onDataChanged,
          ),
        ),
      );
    }
    // Warehouse Picklists. Only rendered when the backend seam exposes a
    // repository. The tab is shown for the warehouse tick, the warehouse-fill
    // tick OR bulk_orders_take, so workers who only load bulk
    // orders still see the To give list; picklists arrive automatically from
    // POS sales.
    final picklists = backend.picklists;
    if (picklists != null &&
        (user.can(FeatureDef.warehouse) ||
            user.can(FeatureDef.warehouseFill) ||
        user.can('bulk_orders_take') ||
        user.can('pickups'))) {
      final def = kFeatures.firstWhere((f) => f.key == FeatureDef.warehouse);
      entries.add(
        _ShellDestination(
          FeatureDef.warehouse,
          def.label,
          def.icon,
          WarehouseScreen(
            embedded: true,
            onCityChanged: () { if (mounted) setState(() {}); },
            key: _warehouseKey,
            repository: picklists,
            currentUser: user,
            bulkOrders: backend.bulkOrders,
            salesman: backend.salesman,
            credit: backend.credit,
            posInventory: backend.posInventory,
            pickupRepository: backend.pickups,
            sales: backend.sales,
            swapLauncher: _pickupSwapLauncher(backend, user),
            onToGiveCountChanged: _onWarehouseToGiveCount,
            onDataChanged: _onDataChanged,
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
            pickupRepository: backend.pickups,
            bulkOrderRepository: backend.bulkOrders,
            // The page reloads itself after its own change.
            onDataChanged: widget.onLocalChange,
            onOpenPurchased: openTab('purchased'),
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
            onDataChanged: _onDataChanged,
            embedded: true,
            currentUser: user,
          ),
        ),
      );
    }
    final salesman = backend.salesman;
    if (salesman != null) {
      add(
        'salesman',
        SalesmanScreen(
          key: _salesmanKey,
          repository: salesman,
          currentUser: user,
          onDataChanged: _onDataChanged,
          products: backend.products,
        ),
      );
    }
    // Credit / receivables rides the same till permission as the loan sales
    // that create the debt (pos-api gates the credit actions on 'pos' too).
    final credit = backend.credit;
    if (credit != null && user.mayDo('customers')) {
      // The customer directory feeds the checkout picker and the Credit
      // desk — same till permission, same repository.
      entries.add(
        _ShellDestination(
          'customers',
          'Customers',
          CupertinoIcons.person_2,
          customers_screen.CustomersScreen(
            key: _customersKey,
            creditRepository: credit,
            currentUser: user,
            onDataChanged: _onDataChanged,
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
          badge: entries[i].key == FeatureDef.warehouse ? _warehouseBadge : 0,
        ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 600;
        if (isCompact) {
          return PhoneFrame(
            key: _phoneKey,
            destinations: [
              for (final e in entries)
                PhoneDestination(
                  e.key,
                  e.icon,
                  e.label,
                  badge: e.key == FeatureDef.warehouse ? _warehouseBadge : 0,
                ),
            ],
            shortcuts: phoneShortcuts(
              context,
              backend: backend,
              user: user,
              onDataChanged: _onDataChanged,
            ),
            selectedIndex: _selectedIndex,
            onSelect: _selectTab,
            username: user.username,
            child: _backGuard(IndexedStack(index: _selectedIndex, children: screens)),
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
                  border: Border(
                    right: BorderSide(color: AppDesign.cardBorder),
                  ),
                ),
                child: SafeArea(
                  right: false,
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
              ),
              Expanded(child: _backGuard(IndexedStack(index: _selectedIndex, children: screens))),
            ],
          ),
        );
      },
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
}

/// A navigation destination of the desktop sidebar.
class _NavItem {
  final int index;
  final IconData icon;
  final String label;
  final int badge;

  // ignore: unused_element_parameter
  const _NavItem(this.index, this.icon, this.label, {this.badge = 0});
}

/// shell sidebar item: selected item is a green pill with white text,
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
      decoration: BoxDecoration(
        color: onPill ? Colors.white : AppDesign.amountRed,
        borderRadius: BorderRadius.circular(9),
      ),
      child: Center(widthFactor: 1, child: Text(
        count > 99 ? '99+' : '$count',
        style: TextStyle(
          color: onPill ? AppDesign.amountRed : Colors.white,
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          fontFamily: AppDesign.fontBody,
          height: 1.1,
        ),
      )),
    );
  }
}

/// A feature-tab destination built per-account in [MainScaffold.build]: the
/// feature key (finds the screen to reload), its nav label /
/// icon, and the already-constructed screen widget for the IndexedStack.
class _ShellDestination {
  final String key;
  final String label;
  final IconData icon;
  final Widget screen;

  const _ShellDestination(this.key, this.label, this.icon, this.screen);
}
