import 'dart:async';
import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:sqflite/sqflite.dart';

import 'package:pos_local_engine/pos_local_engine.dart';

import 'core/auth/features.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart'
    show CloudApiClient, SyncGatewayBackend;

import 'core/backend/native_backend.dart';

import 'core/sync/actor_grant_service.dart';
import 'core/sync/actor_grant_store.dart';
import 'core/sync/owner_action_reconciler.dart';
import 'core/sync/owner_bootstrap_service.dart';
import 'core/sync/sync_runtime.dart';
import 'core/sync/sync_service.dart';
import 'core/sync/sync_status.dart';
import 'core/theme/app_design.dart';
import 'core/theme/app_theme.dart';
import 'core/utils/app_logger_io.dart';
import 'features/audit/audit_log_screen.dart';
import 'features/auth/login_screen.dart';
import 'features/dashboard/dashboard_screen.dart';
import 'features/dashboard/sales_by_day_screen.dart';
import 'core/theme/data_kit/period.dart';
import 'features/finance/finance_overview_screen.dart';
import 'features/inventory/inventory_screen_new.dart' as inventory;
import 'features/inventory/purchased_screen.dart';
import 'features/licensing/activation_screen.dart';
import 'features/register/register_screen.dart';
import 'features/credit/credit_screen.dart' as credit_screen;
import 'features/customers/customers_screen.dart' as customers_screen;
import 'features/reports/reports_screen.dart';
import 'features/startup/unsupported_database_view.dart';
import 'features/sales/new_sale_screen.dart';
import 'features/sales/sales_screen.dart';
import 'features/settings/settings_screen.dart';
import 'features/users/user_management_screen.dart';
import 'features/warehouse/warehouse_screen.dart';
import 'features/bulk_orders/bulk_orders_screen.dart' as bulk_ui;
import 'features/bulk_orders/to_take_screen.dart';
import 'features/pickups/pickups_screen.dart' as pickups_ui;
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'core/printing/print_actions.dart';
import 'core/printing/print_document.dart';
import 'core/printing/templates/day_report_print.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // The log file is installed before anything else can fail, so the crash that
  // lands on the error screen is the crash whose trace is in the file. It is
  // awaited because a failure in the first few hundred milliseconds would
  // otherwise be buffered and only written once the sink arrives — which is
  // still true, but installing first keeps the file in chronological order.
  final sink = await FileLogSink.tryCreate();
  if (sink != null) {
    await AppLogger.install(sink);
  }
  // UI-03: errors outside a try/catch (a widget build, a stray future) used
  // to vanish. Both are logged to the same file; Flutter's own reporting
  // still runs for framework errors.
  final previousOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    AppLogger.failure(details.exception, details.stack);
    previousOnError?.call(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLogger.failure(error, stack);
    return true;
  };
  try {
    await _startup();
  } catch (error, stackTrace) {
    AppLogger.failure(error, stackTrace);
    await AppLogger.flush();
    runApp(_StartupErrorApp(error, stackTrace));
  }
}

Future<void> _startup() async {
  final db = await openApplicationDatabase();
  final productRepository = SqfliteProductRepository(db);
  final saleRepository = SqfliteSaleRepository(db);
  final userRepository = SqfliteUserRepository(db);
  final shiftRepository = SqfliteShiftRepository(db);
  final financeRepository = SqfliteFinanceRepository(db);

  final deviceId = await LocalDatabase.registerCurrentDevice(db);
  final themeSetting = await LocalDatabase.getSetting(
    db,
    LocalDatabase.themeSettingKey,
  );

  // Guarantee the permanent training account exists on every launch once an
  // owner is present. Guarded by hasUsers so a brand-new install still runs
  // first-owner setup cleanly; idempotent, so it is a no-op after the seed.
  if (await userRepository.hasUsers()) {
    await userRepository.ensureDemoUser();
  }

  // Cloud sync (Phase 18). Priority: legacy baked secret on the owner's own
  // desktop (locked back-office PC, direct PostgREST) → license-gated sync
  // gateway (every buyer build and every phone; carries only the signed
  // license, never a key) → Noop. The gateway URL is either baked via
  // --dart-define=WHOLESALE_POS_SYNC_FN_URL or derived from the licensing
  // function URL, so the release script's defines enable it automatically.
  // Rows queued before activation stay put and flow on the first drain after.
  // Actor grants (Request 3): the licence authenticates the DEVICE, never the
  // person. After a password sign-in the client asks pos-api for an opaque,
  // device-bound grant and the sync gateway attaches it to each staged row so
  // pos_sync_apply can resolve the real actor. The store also answers "which
  // grant does this queued row need" at push time.
  final actorGrantStore = ActorGrantStore(db);
  final actorGrantService = ActorGrantService(
    store: actorGrantStore,
    apiUrl: const String.fromEnvironment('WHOLESALE_POS_API_URL'),
    licenseProvider: () =>
        LocalDatabase.getSetting(db, SyncGatewayBackend.licenseSettingKey),
  );
  final syncBackend = SyncGatewayBackend.selectBackend(
    gatewayUrl: SyncGatewayBackend.gatewayUrlFromEnvironment(),
    secretUrl: const String.fromEnvironment('SUPABASE_URL'),
    secretKey: const String.fromEnvironment('SUPABASE_KEY'),
    unsafeAllowEmbed: const bool.fromEnvironment(
      'WHOLESALE_POS_UNSAFE_EMBED_SYNC_SECRET',
    ),
    isMobile: !kIsWeb && Platform.isAndroid,
    licenseProvider: () =>
        LocalDatabase.getSetting(db, SyncGatewayBackend.licenseSettingKey),
    grantProvider: actorGrantStore.grantsForEntry,
  );
  final outbox = SqfliteSyncOutboxRepository(db);
  final puller = CloudSyncPuller(backend: syncBackend, db: db);
  final syncService = SyncService(
    outbox,
    syncBackend,
    puller: puller,
    pullInterval: SyncIntervals.cycle,
  );
  final runtime = SyncRuntime(service: syncService, puller: puller);
  if (syncBackend.isConfigured) {
    _startSyncLoop(syncService, outbox);
  }
  AppLogger.info(
    'Started: device $deviceId, sync '
    '${syncBackend.isConfigured ? "on" : "off on this build"}, '
    'log ${AppLogger.logFilePath ?? "console only"}',
  );

  runApp(
    WholesalePosApp(
      db: db,
      productRepository: productRepository,
      saleRepository: saleRepository,
      userRepository: userRepository,
      shiftRepository: shiftRepository,
      financeRepository: financeRepository,
      deviceId: deviceId,
      // Dark is the flagship look; honour an explicit 'light' choice, but
      // default to dark on fresh installs / when unset.
      initialDarkMode: themeSetting != 'light',
      syncRuntime: runtime,
      actorGrantService: actorGrantService,
    ),
  );
}

/// Everything the UI needs from the sync engine (see [SyncRuntime]).
/// Drains the outbox to the cloud on the engine's adaptive cadence (see
/// [SyncService.nextDelay]). The loop starts at [SyncIntervals.cycle] and
/// climbs to [SyncIntervals.max] while nothing moves, which is what stops a
/// quiet till from pulling nine cloud tables 28,800 times a day; it drops back
/// to the floor the moment a cycle actually ships or lands a row.
///
/// The tick only *requests* a drain. [SyncService.syncNow] holds a single-flight
/// guard, so a cycle still running when the next one arrives returns idle
/// instead of starting a second drain: two overlapping drains would interleave
/// SQLite writes on the same transaction and re-order the outbox the queue
/// exists to sequence. Errors are logged and swallowed: rows stay queued and the
/// next cycle retries, so syncing can never crash the register.
///
/// This is a self-rescheduling [Timer] rather than a `periodic` one precisely
/// because the wait changes: a periodic timer is pinned to whatever interval it
/// was created with. `service.onWake` lets a local write (a sale, a shift open,
/// a cash movement) re-arm it to [SyncIntervals.wake] instead of waiting out a
/// backoff the till earned while the shop was empty.
void _startSyncLoop(SyncService service, SyncOutboxRepository outbox) {
  Timer? timer;

  Future<void> drain() async {
    try {
      await service.syncNow();
      await outbox.pruneSynced();
    } catch (e) {
      // Leave everything queued; retried on the next cycle.
      AppLogger.warn('Sync drain threw: $e');
    }
    // Re-arm only now, because this cycle just changed which interval applies,
    // and cancelling first means a cycle that outlives its own delay can never
    // leave two timers running.
    timer?.cancel();
    timer = Timer(service.nextDelay, drain);
  }

  // A local write must not wait out a backoff the till earned while the shop
  // was empty. Short rather than immediate, because a sale writes a handful of
  // rows and one drain should carry the lot.
  service.onWake = () {
    timer?.cancel();
    timer = Timer(SyncIntervals.wake, drain);
  };

  drain();
  // The event loop holds this timer for the life of the process.
}

class WholesalePosApp extends StatefulWidget {
  final Database db;
  final ProductRepository productRepository;
  final SaleRepository saleRepository;
  final UserRepository userRepository;
  final ShiftRepository shiftRepository;
  final FinanceRepository financeRepository;
  final String deviceId;
  final bool initialDarkMode;
  final SyncRuntime? syncRuntime;
  final ActorGrantService actorGrantService;

  const WholesalePosApp({
    super.key,
    required this.db,
    required this.productRepository,
    required this.saleRepository,
    required this.userRepository,
    required this.shiftRepository,
    required this.financeRepository,
    required this.deviceId,
    required this.initialDarkMode,
    this.syncRuntime,
    required this.actorGrantService,
  });

  @override
  State<WholesalePosApp> createState() => _WholesalePosAppState();
}

class _WholesalePosAppState extends State<WholesalePosApp> {
  late ThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _themeMode = widget.initialDarkMode ? ThemeMode.dark : ThemeMode.light;
  }

  Future<void> _toggleTheme(bool isDark) async {
    setState(() => _themeMode = isDark ? ThemeMode.dark : ThemeMode.light);
    // Await the write so the choice is persisted even if the app is closed
    // immediately after toggling.
    await LocalDatabase.setSetting(
      widget.db,
      LocalDatabase.themeSettingKey,
      isDark ? 'dark' : 'light',
    );
  }

  @override
  Widget build(BuildContext context) {
    // Point the shared design tokens at the palette matching the active
    // brightness BEFORE building the tree, so every `AppDesign.xxx` colour
    // getter the screens read resolves to the right theme this frame.
    AppDesign.setMode(
      _themeMode == ThemeMode.light ? Brightness.light : Brightness.dark,
    );
    return MaterialApp(
      title: 'Wholesale POS',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: _themeMode,
      home: LicenseWrapper(
        db: widget.db,
        productRepository: widget.productRepository,
        saleRepository: widget.saleRepository,
        userRepository: widget.userRepository,
        shiftRepository: widget.shiftRepository,
        financeRepository: widget.financeRepository,
        deviceId: widget.deviceId,
        isDarkMode: _themeMode == ThemeMode.dark,
        onToggleTheme: () => _toggleTheme(_themeMode == ThemeMode.light),
        syncRuntime: widget.syncRuntime,
        actorGrantService: widget.actorGrantService,
      ),
    );
  }
}

class LicenseWrapper extends StatefulWidget {
  final Database db;
  final ProductRepository productRepository;
  final SaleRepository saleRepository;
  final UserRepository userRepository;
  final ShiftRepository shiftRepository;
  final FinanceRepository financeRepository;
  final String deviceId;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final SyncRuntime? syncRuntime;
  final ActorGrantService? actorGrantService;

  const LicenseWrapper({
    super.key,
    required this.db,
    required this.productRepository,
    required this.saleRepository,
    required this.userRepository,
    required this.shiftRepository,
    required this.financeRepository,
    required this.deviceId,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.syncRuntime,
    this.actorGrantService,
  });

  @override
  State<LicenseWrapper> createState() => _LicenseWrapperState();
}

class _LicenseWrapperState extends State<LicenseWrapper> {
  /// Settings key holding the signed license payload on ANY platform. Desktop
  /// additionally honours the legacy `license.key` file next to the exe if
  /// this is empty, so Umer's existing shop PCs keep working unchanged. The
  /// short activation code is written beside it by [DeviceActivation] so
  /// Settings can call the seat endpoints.
  static const String _licenseCodeKey = DeviceActivation.licenseCodeKey;

  bool _isChecking = true;
  bool _isLicensed = false;
  bool _licenseCheckFailed = false;
  String? _error;
  String? _fingerprint;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    // Compute fingerprint (needs DB access on mobile) before the first
    // validateLicense call so a stored v2 license matches on startup.
    try {
      _fingerprint = await DeviceFingerprint.get(widget.db);
    } catch (_) {
      _fingerprint = null;
    }
    await _checkLicense();
  }

  Future<void> _checkLicense() async {
    if (mounted) setState(() => _isChecking = true);
    final String? storedCode;
    final Map<String, dynamic>? license;
    try {
      storedCode = await LocalDatabase.getSetting(widget.db, _licenseCodeKey);
      license = await LicenseValidator.validateLicense(
        licenseText: storedCode,
        deviceFingerprint: _fingerprint,
      );
    } catch (error, stack) {
      // UI-03: a failed check used to leave a permanent spinner. Show the
      // reason with a Retry instead.
      AppLogger.failure(error, stack);
      if (!mounted) return;
      setState(() {
        _licenseCheckFailed = true;
        _isChecking = false;
      });
      return;
    }
    _licenseCheckFailed = false;

    // A device joining an existing shop has a valid license and an EMPTY
    // ledger. Pull the shop's accounts/history BEFORE the login gate decides
    // between "create the first owner" and "sign in", otherwise the second
    // till offers first-time setup and quietly creates a duplicate owner.
    if (license != null && license['error'] == null) {
      await _firstPullIfNewDevice();
    }
    if (!mounted) return;

    setState(() {
      if (license != null && license['error'] != null) {
        _isLicensed = false;
        // Fresh-install state (mobile, or desktop with no license.key file):
        // validator returns "license.key not found." — hide that behind the
        // code-entry UI so the buyer sees an obvious "paste your code here"
        // path instead of a scary file-missing error.
        final fresh =
            (storedCode == null || storedCode.isEmpty) &&
            license['error'] == 'license.key not found.';
        _error = fresh ? null : license['error'] as String?;
      } else {
        _isLicensed = license != null;
        _error = null;
      }
      _isChecking = false;
    });
  }

  /// Validates whatever the user typed on the activation screen and stores the
  /// resulting device-bound licence. The rules (short code redeemed against the
  /// licensing function, or a full signed payload verified locally) live in
  /// [DeviceActivation], shared with the "re-activate" action in Settings.
  Future<String?> _activateWithCode(String input) async {
    final result = await DeviceActivation.redeem(
      widget.db,
      input,
      deviceName: kIsWeb ? 'Web Browser' : Platform.localHostname,
    );
    if (!result.ok) return result.error;

    await _firstPullIfNewDevice();
    if (!mounted) return null;
    setState(() {
      _isLicensed = true;
      _error = null;
      _isChecking = false;
    });
    return null;
  }

  /// One best-effort pull on a device that has no accounts yet. Swallows every
  /// failure: offline is the normal state of a shop till, and the regular loop
  /// retries — the setup screen stays the fallback for a genuinely new shop.
  Future<void> _firstPullIfNewDevice() async {
    final runtime = widget.syncRuntime;
    if (runtime == null) return;
    try {
      if (await widget.userRepository.hasUsers()) return;
      await runtime.puller.pullNow();
    } catch (_) {
      // Ignored on purpose: nothing is lost, the next tick retries.
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isChecking) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_licenseCheckFailed) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Could not check this device\'s licence.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _checkLicense,
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (!_isLicensed) {
      return ActivationScreen(
        onActivated: _checkLicense,
        errorMessage: _error,
        onActivateWithCode: _activateWithCode,
        // Unified code-entry across Windows / Android. Legacy
        // license.key on desktop is still honoured silently at startup by
        // validateLicense's file fallback, so a shop PC with the file just
        // never reaches this screen.
        showCodeEntry: true,
      );
    }

    return AuthWrapper(
      db: widget.db,
      productRepository: widget.productRepository,
      saleRepository: widget.saleRepository,
      userRepository: widget.userRepository,
      shiftRepository: widget.shiftRepository,
      financeRepository: widget.financeRepository,
      deviceId: widget.deviceId,
      isDarkMode: widget.isDarkMode,
      onToggleTheme: widget.onToggleTheme,
      syncRuntime: widget.syncRuntime,
      actorGrantService: widget.actorGrantService,
    );
  }
}

class AuthWrapper extends StatefulWidget {
  final Database db;
  final ProductRepository productRepository;
  final SaleRepository saleRepository;
  final UserRepository userRepository;
  final ShiftRepository shiftRepository;
  final FinanceRepository financeRepository;
  final String deviceId;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;
  final SyncRuntime? syncRuntime;
  final ActorGrantService? actorGrantService;

  const AuthWrapper({
    super.key,
    required this.db,
    required this.productRepository,
    required this.saleRepository,
    required this.userRepository,
    required this.shiftRepository,
    required this.financeRepository,
    required this.deviceId,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.syncRuntime,
    this.actorGrantService,
  });

  @override
  State<AuthWrapper> createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> {
  User? _currentUser;
  bool _restoring = true;
  bool _ownerAuthPromptShown = false;
  DateTime _lastOwnerPromptAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _ownerActionTimer;
  late final SessionStore _sessions = SettingsSessionStore(widget.db);

  /// First-owner cloud reconciliation (Request 3 P0): a native install can
  /// create its OWNER fully offline, but the cloud only learns that owner
  /// through the secure `setup_owner` bootstrap — never through device sync.
  late final OwnerBootstrapService _ownerBootstrap = OwnerBootstrapService(
    db: widget.db,
    apiUrl: const String.fromEnvironment('WHOLESALE_POS_API_URL'),
    activationCodeProvider: () =>
        LocalDatabase.getSetting(widget.db, DeviceActivation.activationCodeKey),
  );

  bool _grantPromptShown = false;
  DateTime _lastGrantPromptAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _restoreSession();
    // Stage 4.1.3: pending owner transitions are recoverable — re-check on a
    // slow cadence so a void recorded offline is offered for authorization
    // again once the sync loop has delivered its prerequisite to the cloud,
    // not only once per session. Owner-role gated: a cashier login never
    // sees the prompt (authorization itself is still enforced server-side).
    _ownerActionTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      _maybePromptOwnerAuthorization();
      _maybePromptGrantRenewal();
      unawaited(_ownerBootstrap.reconcile());
    });
  }

  @override
  void dispose() {
    _ownerActionTimer?.cancel();
    super.dispose();
  }

  /// On launch, resume the previous sign-in unless the user explicitly opted
  /// OUT (a stored '0'). Persistent sign-in is ON by default so a shop till
  /// that is simply closed and reopened does not demand the password again.
  /// On a successful resume the session window is slid forward, so a till used
  /// at least once per validity period never expires in normal daily use.
  Future<void> _restoreSession() async {
    User? restored;
    try {
      final remember = await LocalDatabase.getSetting(
        widget.db,
        SessionStore.rememberKey,
      );
      if (remember != '0') {
        final session = await _sessions.load();
        if (session != null) {
          restored = await widget.userRepository.getById(session.userId);
          if (restored != null) {
            // Renew the token so continuous daily use keeps the sign-in alive.
            await _sessions.save(
              SessionData.create(
                restored.id,
                lifetime: SessionStore.defaultLifetime,
              ),
            );
            // Rows queued before the restart still attribute to this person;
            // the grant itself is re-verified server-side on every push.
            widget.actorGrantService?.store.currentUserId = restored.id;
          }
        }
      }
    } catch (_) {
      // A failed resume must never trap the app on the loading spinner; fall
      // back to the login screen and leave the stored session for a retry.
      restored = null;
    }
    if (!mounted) return;
    setState(() {
      _currentUser = restored;
      _restoring = false;
    });
    _maybePromptOwnerAuthorization();
    _maybePromptGrantRenewal();
    unawaited(_ownerBootstrap.reconcile());
  }

  /// Grant recovery after offline login / session restore (Request 3 P1):
  /// a user who signed in while offline holds no server-issued actor grant,
  /// so their queued rows would defer forever. When connectivity is back the
  /// only missing piece is proof of identity — ask for the password ONCE per
  /// cooldown and mint a fresh grant. The register stays usable meanwhile and
  /// no password is ever stored.
  Future<void> _maybePromptGrantRenewal() async {
    final service = widget.actorGrantService;
    final user = _currentUser;
    if (service == null || user == null || _grantPromptShown) return;
    if (DateTime.now().difference(_lastGrantPromptAt) <
        const Duration(minutes: 10)) {
      return;
    }
    String? existing;
    try {
      existing = await service.store.grantFor(user.id);
    } catch (_) {
      existing = null;
    }
    if (existing != null) return;
    if (!mounted) return;
    _grantPromptShown = true;
    _lastGrantPromptAt = DateTime.now();
    await _showGrantRenewalDialog(service, user);
    if (mounted) _grantPromptShown = false;
  }

  Future<void> _showGrantRenewalDialog(
    ActorGrantService service,
    User user,
  ) async {
    final passwordController = TextEditingController();
    final renewed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Reconnect cloud sync'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'This account has no active cloud-sync grant (it may have '
              'expired or been issued while offline). Enter the account '
              'password once to renew it — selling is not affected.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: passwordController,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Renew'),
          ),
        ],
      ),
    );
    if (renewed != true || !mounted) return;
    final password = passwordController.text;
    passwordController.dispose();
    await service.acquire(
      user: user,
      username: user.username,
      password: password,
    );
  }

  /// Stage 4.1: voids/decisions recorded while offline await authoritative
  /// owner authorization through pos-api. When the till can reach it, ask the
  /// owner to re-authenticate once per session; every pending record survives
  /// restarts until the server confirms it.
  Future<void> _maybePromptOwnerAuthorization() async {
    // Only an owner can release these; a cashier session must never see the
    // prompt (the server would refuse anyway, but don't even offer it).
    if (_currentUser?.role != 'OWNER') return;
    if (_ownerAuthPromptShown) return;
    // Re-prompt at most every 10 minutes while work stays pending, so the
    // dialog is persistent without nagging every sync cycle.
    if (DateTime.now().difference(_lastOwnerPromptAt) <
        const Duration(minutes: 10)) {
      return;
    }
    final apiUrl = const String.fromEnvironment('WHOLESALE_POS_API_URL');
    if (apiUrl.isEmpty) return;
    final activationCode =
        await LocalDatabase.getSetting(
          widget.db,
          DeviceActivation.activationCodeKey,
        ) ??
        '';
    if (activationCode.isEmpty) return;
    final reconciler = OwnerActionReconciler(
      db: widget.db,
      api: CloudApiClient(url: apiUrl, activationCode: activationCode),
      activationCode: activationCode,
    );
    if (!await reconciler.hasPending()) return;
    if (!mounted) return;
    _ownerAuthPromptShown = true;
    _lastOwnerPromptAt = DateTime.now();
    await _showOwnerAuthorizationDialog(reconciler);
    // If work remains (deferral, failure, or still-waiting targets), allow a
    // later retry once the cooldown elapses — nothing is ever discarded.
    if (mounted && await reconciler.pendingCount() != 0) {
      _ownerAuthPromptShown = false;
    }
  }

  Future<void> _showOwnerAuthorizationDialog(
    OwnerActionReconciler reconciler,
  ) async {
    final usernameController = TextEditingController();
    final passwordController = TextEditingController();
    final authorized = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Authorize pending voids'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Voids recorded while offline need owner authorization '
              'before the cloud accepts them. Sign in with your cloud '
              'account to release them.',
            ),
            const SizedBox(height: 12),
            TextField(
              controller: usernameController,
              decoration: const InputDecoration(labelText: 'Username'),
            ),
            TextField(
              controller: passwordController,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'Password'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Authorize'),
          ),
        ],
      ),
    );
    if (authorized != true || !mounted) return;
    final result = await reconciler.reconcile(
      username: usernameController.text.trim(),
      password: passwordController.text,
    );
    passwordController.dispose();
    usernameController.dispose();
    if (!mounted) return;
    if (result.error != null) {
      await showResult(
        context,
        ok: false,
        title: 'Authorization failed',
        detail: result.error!,
      );
    } else if (result.confirmed > 0) {
      await showResult(
        context,
        ok: true,
        title: 'Owner actions authorized',
        detail:
            '${result.confirmed} pending void'
            '${result.confirmed == 1 ? '' : 's'} authorized.',
      );
    }
  }

  Future<void> _onLoginSuccess(User user) async {
    setState(() => _currentUser = user);
    _maybePromptOwnerAuthorization();
    _maybePromptGrantRenewal();
    unawaited(_ownerBootstrap.reconcile());
    // "Sign in and see the whole shop": refresh immediately instead of waiting
    // for the next cycle. Fire-and-forget so a dead network can never hold
    // up a cashier who is standing at the till ready to sell.
    final runtime = widget.syncRuntime;
    if (runtime != null) {
      unawaited(
        runtime.service
            .syncNow(forcePull: true)
            .then<void>(
              (_) {},
              onError: (Object e) {
                // [syncNow] reports a failed cycle through its status instead
                // of rethrowing, so reaching here means the reporting itself
                // blew up — the one sync path that would otherwise be silent.
                AppLogger.error('Post-login sync threw: $e');
              },
            ),
      );
    }
    final remember = await LocalDatabase.getSetting(
      widget.db,
      SessionStore.rememberKey,
    );
    if (remember != '0') {
      await _sessions.save(
        SessionData.create(user.id, lifetime: SessionStore.defaultLifetime),
      );
    } else {
      // Remember-off: never leave a stale session that could auto-resume.
      await _sessions.clear();
    }
  }

  /// Mints the sync actor grant for the person who just signed in. The licence
  /// proves the device; this delegated credential is what lets the sync
  /// gateway attribute queued sales/cash/finance rows to a real user.
  /// Fire-and-forget: offline or a refused grant must never delay the till —
  /// affected outbox rows simply stay queued server-side until a later push
  /// carries a valid grant.
  void _onGrantRequest(User user, String username, String password) {
    final service = widget.actorGrantService;
    if (service == null) return;
    service.store.currentUserId = user.id;
    unawaited(
      service.acquire(user: user, username: username, password: password),
    );
  }

  Future<void> _onLogout() async {
    // Re-arm the owner-authorization prompt: pending void transitions must be
    // recoverable after sign-out, not only once per app launch.
    _ownerAuthPromptShown = false;
    widget.actorGrantService?.store.currentUserId = null;
    await _sessions.clear();
    if (!mounted) return;
    setState(() => _currentUser = null);
  }

  /// WEB-02: a till with sync configured must reach the cloud once before it
  /// may offer first-owner setup, so a second till of an existing shop never
  /// creates a duplicate owner while offline. Builds without sync (or with no
  /// cloud target) set up locally as before.
  Future<bool> _confirmCloudChecked() async {
    final runtime = widget.syncRuntime;
    if (runtime == null || !runtime.service.status.value.configured) {
      return true;
    }
    try {
      await runtime.puller.pullNow();
      return true;
    } catch (error) {
      AppLogger.warn('First download before owner setup failed: $error');
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_restoring) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_currentUser == null) {
      return LoginScreen(
        userRepository: widget.userRepository,
        onLoginSuccess: _onLoginSuccess,
        onGrantRequest: _onGrantRequest,
        confirmCloudChecked: _confirmCloudChecked,
        shopNameLoader: () async {
          try {
            return (await SqfliteShopProfileRepository(widget.db).get())?.name;
          } catch (_) {
            return null;
          }
        },
      );
    }

    return MainLayout(
      db: widget.db,
      productRepository: widget.productRepository,
      saleRepository: widget.saleRepository,
      userRepository: widget.userRepository,
      shiftRepository: widget.shiftRepository,
      financeRepository: widget.financeRepository,
      deviceId: widget.deviceId,
      currentUser: _currentUser!,
      onLogout: _onLogout,
      isDarkMode: widget.isDarkMode,
      onToggleTheme: widget.onToggleTheme,
      syncRuntime: widget.syncRuntime,
    );
  }
}

class MainLayout extends StatefulWidget {
  final Database db;
  final ProductRepository productRepository;
  final SaleRepository saleRepository;
  final UserRepository userRepository;
  final ShiftRepository shiftRepository;
  final FinanceRepository financeRepository;
  final String deviceId;
  final User currentUser;
  final VoidCallback onLogout;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;

  /// Drives the "Cloud Sync" row in Settings and refreshes the data screens
  /// when a pull lands another till's transactions.
  final SyncRuntime? syncRuntime;

  const MainLayout({
    super.key,
    required this.db,
    required this.productRepository,
    required this.saleRepository,
    required this.userRepository,
    required this.shiftRepository,
    required this.financeRepository,
    required this.deviceId,
    required this.currentUser,
    required this.onLogout,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.syncRuntime,
  });

  @override
  State<MainLayout> createState() => _MainLayoutState();
}

class _MainLayoutState extends State<MainLayout> {
  int _selectedIndex = 0;

  ValueNotifier<SyncStatus>? _syncStatus;

  @override
  void initState() {
    super.initState();
    _syncStatus = widget.syncRuntime?.service.status;
    _syncStatus?.addListener(_onSyncStatusChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshToTakeBadge());
  }

  /// R3-G5: number of released bulk orders that still have untaken quantity,
  /// shown as the badge on the "To take" nav entry.
  int _toTakeCount = 0;
  late final BulkOrderRepository _toTakeRepo = SqfliteBulkOrderRepository(
    widget.db,
  );

  Future<void> _refreshToTakeBadge() async {
    final user = widget.currentUser;
    if (!(user.role == 'OWNER' || user.can('bulk_orders_take'))) return;
    try {
      final list = await _toTakeRepo.list(status: 'OPEN');
      var count = 0;
      for (final o in list) {
        if (!o.isOpen || !o.isReleased) continue;
        var full = o;
        if (o.takes.isEmpty) {
          try {
            full = await _toTakeRepo.get(o.id);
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

  @override
  void dispose() {
    _syncStatus?.removeListener(_onSyncStatusChanged);
    super.dispose();
  }

  /// A pull that wrote rows means another till rang up sales that no screen here
  /// has ever shown. Refresh in place instead of waiting for the operator to
  /// switch tabs — "sign in and see the whole shop" has to be visible, not just
  /// true in the database.
  void _onSyncStatusChanged() {
    if ((_syncStatus?.value.applied ?? 0) <= 0) return;
    _loadScreen(_selectedIndex, silent: true);
  }

  /// Feature key at each nav position, rebuilt every frame from the account's
  /// ticks so tab-change / sale-complete handlers resolve the current screen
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

  /// The dashboard "Bulk orders unpaid" tile writes the tab index the
  /// BulkOrdersScreen should switch to.
  final ValueNotifier<int> _bulkOrdersTabRequest = ValueNotifier<int>(0);

  /// Warehouse tab handle + its SQLite repository. Constructed lazily from the
  /// shared [widget.db]; the feature is independent, so it only ever touches the
  /// picklist tables and the sync outbox.
  final GlobalKey<WarehouseScreenState> _warehouseKey =
      GlobalKey<WarehouseScreenState>();
  final GlobalKey<inventory.InventoryScreenState> _inventoryKey =
      GlobalKey<inventory.InventoryScreenState>();
  final GlobalKey<PurchasedScreenState> _purchasedKey =
      GlobalKey<PurchasedScreenState>();
  late final PicklistRepository _picklistRepository = SqflitePicklistRepository(
    widget.db,
  );

  /// Inventory tab handle + its SQLite repository, constructed lazily from
  /// the shared [widget.db] exactly like the picklist repository above.
  late final InventoryRepository _inventoryRepository =
      SqfliteInventoryRepository(widget.db);

  /// POS direct-deduction inventory lookup for the New Sale dialog. The
  /// inventory repository implements [PosInventoryRepository]; the cast keeps
  /// manual-only behaviour if a backend ever supplies one that does not.
  PosInventoryRepository? get _posInventory =>
      _inventoryRepository is PosInventoryRepository
      ? _inventoryRepository as PosInventoryRepository
      : null;

  /// Customer credit directory for loan sales and the Credit tab.
  late final CreditRepository _creditRepository = SqfliteCreditRepository(
    widget.db,
  );

  /// Silent background refreshes so every data screen shows the latest
  /// figures. Each loader is guarded by its GlobalKey, so a screen the account
  /// can't open (null currentState) is simply skipped.
  void _refreshDataScreens() {
    unawaited(_refreshToTakeBadge());
    _registerKey.currentState?.loadData(silent: true);
    _dashboardKey.currentState?.loadDashboard(silent: true);
    _reportsKey.currentState?.loadReports();
    _salesKey.currentState?.refresh();
    _financeKey.currentState?.load(silent: true);
    _warehouseKey.currentState?.refresh(silent: true);
    _inventoryKey.currentState?.refresh(silent: true);
    _purchasedKey.currentState?.refresh(silent: true);
  }

  /// This till just wrote something the rest of the shop has to hear about.
  ///
  /// The adaptive loop is allowed to idle at a minute between cycles, and a
  /// sale must not wait for that. One call drops the cadence back to the floor
  /// and re-arms the timer for right now (see [SyncService.notifyLocalActivity]).
  void _wakeSync() => widget.syncRuntime?.service.notifyLocalActivity();

  /// A purchase or receipt changes the stock projection on the inventory
  /// tab. The Purchased screen refreshes itself when its hub route returns.
  void _onPurchasedDataChanged() {
    _wakeSync();
    _inventoryKey.currentState?.refresh(silent: true);
  }

  /// Inventory writes are followed by a local list refresh in InventoryScreen.
  /// Wake sync and refresh purchase history without starting a second
  /// competing inventory load.
  void _onInventoryDataChanged() {
    _wakeSync();
    _purchasedKey.currentState?.refresh(silent: true);
  }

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

  /// Android's system back used to close the app from any tab. Treat it as
  /// "return to the first tab" instead, and only let the system exit from
  /// there. Wrapped around the tab content so a pushed route or an open sheet
  /// keeps its own, normal back behaviour.
  Widget _backGuard(Widget child) {
    return PopScope(
      canPop: _selectedIndex == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        setState(() => _selectedIndex = 0);
        _loadScreen(0, silent: true);
      },
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final user = widget.currentUser;

    // Completing a sale refreshes every data screen; the POS tab itself
    // resets its cart for the next customer (Round 3: no jump to Register).
    void onSaleCompleted() {
      _wakeSync();
      _refreshDataScreens();
    }

    VoidCallback? openTab(String key) {
      if (!_navFeatureKeys.contains(key)) return null;
      return () {
        final index = _navFeatureKeys.indexOf(key);
        if (index >= 0) setState(() => _selectedIndex = index);
      };
    }

    final salesScreen = SalesScreen(
      key: _salesKey,
      saleRepository: widget.saleRepository,
      shiftRepository: widget.shiftRepository,
      inventoryRepository: _posInventory,
      creditRepository: _creditRepository,
      deviceId: widget.deviceId,
      currentUser: user,
      onSaleCompleted: onSaleCompleted,
      onOpenSalesHistory: user.can('history')
          ? () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SalesByDayScreen(
                  saleRepository: widget.saleRepository,
                  currentUser: user,
                  pickupRepository: NativeBackend(
                    db: widget.db,
                    deviceId: widget.deviceId,
                  ).pickups,
                  creditRepository: _creditRepository,
                  inventoryRepository: _posInventory,
                  onSaleVoided: _refreshDataScreens,
                  initialPeriod: DataPeriodPreset.today,
                ),
              ),
            )
          : null,
      onOpenPickups: openTab('pickups'),
    );
    final nativeBackend = NativeBackend(
      db: widget.db,
      deviceId: widget.deviceId,
    );
    final registerScreen = RegisterScreen(
      key: _registerKey,
      onShiftUpdated: () {
        // Shift opens, closes and cash movements are ledger writes like any
        // other: the drawer balance on another till should not wait out a
        // backoff to learn about them.
        _wakeSync();
        _refreshDataScreens();
      },
      currentUser: user,
      shiftRepository: widget.shiftRepository,
      saleRepository: widget.saleRepository,
      pickupRepository: nativeBackend.pickups,
      creditRepository: _creditRepository,
      inventoryRepository: _posInventory,
      onPrintDayReport: (context, day) => printDocument(
        context,
        () async => loadAndBuildDayReport(
          shifts: widget.shiftRepository,
          sales: widget.saleRepository,
          userId: user.id,
          day: day,
          header: await loadPrintHeader(),
        ),
        printFileName('DayReport', '', date: day),
      ),
    );
    final settingsScreen = SettingsScreen(
      currentUser: user,
      backend: nativeBackend,
      onLogout: widget.onLogout,
      isDarkMode: widget.isDarkMode,
      onToggleTheme: widget.onToggleTheme,
      syncRuntime: widget.syncRuntime,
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
        saleRepository: widget.saleRepository,
        reporting: nativeBackend.reporting,
        creditRepository: _creditRepository,
        stockOperationsRepository: nativeBackend.stockOperations,
        pickupRepository: nativeBackend.pickups,
        bulkOrderRepository: nativeBackend.bulkOrders,
        posInventoryRepository: _posInventory,
        currentUser: user,
        onOpenInventory: () {
          final idx = _navFeatureKeys.indexOf('inventory');
          if (idx >= 0) setState(() => _selectedIndex = idx);
        },
        onOpenPickups: () {
          final idx = _navFeatureKeys.indexOf('pickups');
          if (idx >= 0) setState(() => _selectedIndex = idx);
        },
        onOpenBulkOrders: () {
          final idx = _navFeatureKeys.indexOf('bulk_orders');
          if (idx >= 0) {
            _bulkOrdersTabRequest.value = 2; // Unpaid
            setState(() => _selectedIndex = idx);
          }
        },
      ),
    );
    add('pos', salesScreen);
    // Credit / receivables rides the same till permission as the loan sales
    // that create the debt.
    if (user.can('pos')) {
      entries.add(
        _ShellDestination(
          'credit',
          'Credit',
          CupertinoIcons.money_dollar_circle,
          credit_screen.CreditScreen(
            creditRepository: _creditRepository,
            shiftRepository: widget.shiftRepository,
            currentUser: user,
            onDataChanged: _wakeSync,
            bulkOrders: nativeBackend.bulkOrders,
            saleRepository: widget.saleRepository,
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
            creditRepository: _creditRepository,
            currentUser: user,
            onDataChanged: _wakeSync,
            shiftRepository: widget.shiftRepository,
            bulkOrders: nativeBackend.bulkOrders,
            saleRepository: widget.saleRepository,
          ),
        ),
      );
    }
    add(
      'purchased',
      PurchasedScreen(
        key: _purchasedKey,
        directPurchaseRepository: nativeBackend.directPurchases,
        productRepository: nativeBackend.products,
        inventoryRepository: _inventoryRepository,
        onDataChanged: _onPurchasedDataChanged,
        embedded: true,
        currentUser: user,
      ),
    );
    add('register', registerScreen);
    add(
      'finance',
      FinanceOverviewScreen(
        key: _financeKey,
        financeRepository: widget.financeRepository,
        currentUser: user,
      ),
    );
    // Warehouse Picklists: independent of Sales/Register/Finance. Picklists
    // arrive automatically from POS sales, so the tab is a single fill queue
    // shown when the account holds either warehouse tick.
    if (user.can(FeatureDef.warehouse) || user.can(FeatureDef.warehouseFill)) {
      final def = kFeatures.firstWhere((f) => f.key == FeatureDef.warehouse);
      entries.add(
        _ShellDestination(
          FeatureDef.warehouse,
          def.label,
          def.icon,
          WarehouseScreen(
            key: _warehouseKey,
            repository: _picklistRepository,
            currentUser: user,
            onDataChanged: _wakeSync,
          ),
        ),
      );
    }
    add(
      'inventory',
      inventory.InventoryScreen(
        key: _inventoryKey,
        repository: _inventoryRepository,
        currentUser: user,
        conflictRepository: nativeBackend.inventoryConflicts,
        reporting: nativeBackend.reporting,
        stockOperationsRepository: nativeBackend.stockOperations,
        productRepository: nativeBackend.products,
        productImageRepository: nativeBackend.productImages,
        purchaseOrderRepository: nativeBackend.purchaseOrders,
        directPurchaseRepository: nativeBackend.directPurchases,
        onDataChanged: _onInventoryDataChanged,
        onOpenPurchased: openTab('purchased'),
      ),
    );
    if (user.can('pickups')) {
      final def = kFeatures.firstWhere((f) => f.key == 'pickups');
      entries.add(
        _ShellDestination(
          'pickups',
          def.label,
          def.icon,
          pickups_ui.PickupsScreen(
            repository: nativeBackend.pickups,
            currentUser: user,
            onDataChanged: _wakeSync,
            swapLauncher:
                (
                  ctx, {
                  required order,
                  required cancelMilliunits,
                  required refundMinor,
                }) async {
                  final inventory = _posInventory;
                  if (inventory == null) {
                    await showResult(
                      ctx,
                      ok: false,
                      title: 'Swap checkout unavailable',
                      detail: 'Swap checkout is unavailable on this device.',
                    );
                    return;
                  }
                  final result = await Navigator.of(ctx)
                      .push<(String, String?)>(
                        MaterialPageRoute<(String, String?)>(
                          builder: (_) => NewSaleScreen(
                            saleRepository: widget.saleRepository,
                            shiftRepository: widget.shiftRepository,
                            inventoryRepository: inventory,
                            creditRepository: _creditRepository,
                            deviceId: widget.deviceId,
                            currentUser: user,
                            swap: SaleSwapRequest(
                              saleId: order.saleId,
                              cancelMilliunits: cancelMilliunits,
                              refundMinor: refundMinor,
                              customerId: order.customerId ?? '',
                              customerName: order.customerName,
                              pickups: nativeBackend.pickups,
                            ),
                          ),
                        ),
                      );
                  if (result != null) _wakeSync();
                },
          ),
        ),
      );
    }
    if (user.can('bulk_orders') || user.can('bulk_orders_take')) {
      final def = kFeatures.firstWhere((f) => f.key == 'bulk_orders');
      entries.add(
        _ShellDestination(
          'bulk_orders',
          def.label,
          def.icon,
          bulk_ui.BulkOrdersScreen(
            repository: nativeBackend.bulkOrders,
            currentUser: user,
            creditRepository: _creditRepository,
            posInventory: _posInventory,
            onDataChanged: _wakeSync,
            tabRequest: _bulkOrdersTabRequest,
          ),
        ),
      );
    }
    if (user.role == 'OWNER' || user.can('bulk_orders_take')) {
      entries.add(
        _ShellDestination(
          'to_take',
          'To take',
          CupertinoIcons.checkmark_square,
          ToTakeScreen(
            repository: nativeBackend.bulkOrders,
            currentUser: user,
            posInventory: _posInventory,
            onDataChanged: _wakeSync,
          ),
        ),
      );
    }
    add(
      'reports',
      ReportsScreen(
        key: _reportsKey,
        saleRepository: widget.saleRepository,
        reporting: nativeBackend.reporting,
        directPurchases: nativeBackend.directPurchases,
        purchaseReceipts: nativeBackend.purchaseReceipts,
        inventory: _inventoryRepository,
        stockOperations: nativeBackend.stockOperations,
        credit: _creditRepository,
        products: nativeBackend.products,
        bulkOrders: nativeBackend.bulkOrders,
        pickups: nativeBackend.pickups,
        shiftRepository: widget.shiftRepository,
        currentUser: user,
      ),
    );
    add(
      'users',
      UserManagementScreen(
        userRepository: widget.userRepository,
        currentUser: user,
      ),
    );
    add(
      'audit',
      AuditLogScreen(saleRepository: widget.saleRepository, currentUser: user),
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
            // extendBody:false keeps each child screen's body (and its FAB) above
            // the floating pill; extendBody:true let them drop behind the nav.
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
            body: _backGuard(
              IndexedStack(index: _selectedIndex, children: screens),
            ),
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
                    Divider(color: AppDesign.stroke, height: 1),
                    InkWell(
                      onTap: () {
                        setState(() => _selectedIndex = settingsIndex);
                        _loadScreen(settingsIndex, silent: true);
                      },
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
              Expanded(
                child: _backGuard(
                  IndexedStack(index: _selectedIndex, children: screens),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  /// Floating frosted-glass pill bottom nav for phones. Renders exactly the
  /// role's primary destinations; everything else lives behind the app-bar
  /// menu icon that opens the drawer.
  Widget _mobilePillNav(List<_NavItem> items) {
    // A custom bottomNavigationBar does not get the system bottom inset for
    // free, so wrap in SafeArea(bottom: true) — otherwise the pill collides
    // with the Android back/home/recents bar and becomes partly unclickable.
    return SafeArea(
      top: false,
      child: Padding(
        // Extra bottom clearance lifts the pill above the phone's home-indicator
        // / gesture zone so its buttons stay tappable.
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
      onTap: () {
        setState(() => _selectedIndex = it.index);
        _loadScreen(it.index, silent: true);
      },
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
        onTap: () {
          setState(() => _selectedIndex = index);
          _loadScreen(index, silent: true);
        },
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
                        setState(() => _selectedIndex = item.index);
                        _loadScreen(item.index, silent: true);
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

/// A feature-tab destination built per-account in [MainLayout.build]: the
/// feature key (for sale-complete register-landing resolution), its nav label /
/// icon, and the already-constructed screen widget for the IndexedStack.
class _ShellDestination {
  final String key;
  final String label;
  final IconData icon;
  final Widget screen;

  const _ShellDestination(this.key, this.label, this.icon, this.screen);
}

/// Shown instead of a blank window if startup fails.
///
/// Two ways to get the story out of a machine that will not start, because a
/// shop operator cannot open a terminal: the trace is selectable on screen, and
/// one tap puts the path of the rolling log file (which holds this failure and
/// everything that led up to it) on the clipboard to send to support.
class _StartupErrorApp extends StatefulWidget {
  final Object error;
  final StackTrace stackTrace;
  const _StartupErrorApp(this.error, this.stackTrace);

  @override
  State<_StartupErrorApp> createState() => _StartupErrorAppState();
}

class _StartupErrorAppState extends State<_StartupErrorApp> {
  bool _retrying = false;

  /// Boots the app again in place.
  ///
  /// The failure this screen reports is usually transient — a database lock
  /// still held by the previous process, a licence call that timed out, a file
  /// the antivirus had open — and asking the operator to find and kill the
  /// window was the only recovery we offered. [main] rebuilds the whole start-up
  /// path and calls `runApp` with the real shell on success or with a fresh
  /// error screen on a second failure, so it replaces this tree either way.
  Future<void> _retry() async {
    if (_retrying) return;
    setState(() => _retrying = true);
    AppLogger.info('Startup retry requested from the error screen');
    await AppLogger.flush();
    await main();
    // Reached only if main() returned without replacing the root widget.
    if (mounted) setState(() => _retrying = false);
  }

  Future<void> _copyLogPath(BuildContext context) async {
    final logPath = AppLogger.logFilePath;
    if (logPath == null) return;
    // The line describing this failure is queued, not yet on disk.
    await AppLogger.flush();
    await Clipboard.setData(ClipboardData(text: logPath));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('Copied the log path: $logPath')));
  }

  @override
  Widget build(BuildContext context) {
    // A database written by a newer build gets a dedicated recovery screen:
    // the generic error text cannot tell the operator that the file is
    // intact and that the only fix is installing the newer app.
    if (widget.error is UnsupportedDatabaseVersionException) {
      return UnsupportedDatabaseVersionView(
        error: widget.error as UnsupportedDatabaseVersionException,
      );
    }
    final logPath = AppLogger.logFilePath;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Wholesale POS could not start.',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 18),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'No data has been lost. Send the log file to support — '
                    'the button below copies its location.',
                  ),
                  const SizedBox(height: 16),
                  SelectableText('${widget.error}'),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      ElevatedButton.icon(
                        icon: _retrying
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(
                                CupertinoIcons.arrow_clockwise,
                                size: 18,
                              ),
                        label: Text(_retrying ? 'Retrying…' : 'Retry'),
                        onPressed: _retrying ? null : _retry,
                      ),
                      const SizedBox(width: 12),
                      ElevatedButton.icon(
                        icon: const Icon(CupertinoIcons.doc_on_doc, size: 18),
                        label: const Text('Copy log file location'),
                        onPressed: logPath == null
                            ? null
                            : () => _copyLogPath(context),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          logPath ?? 'No log file on this build',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  // Scrollable and selectable: a Dart stack trace is far longer
                  // than the window, and the frame that matters is usually the
                  // part that used to be cut off.
                  Flexible(
                    child: SingleChildScrollView(
                      child: SelectableText('${widget.stackTrace}'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
