import 'dart:async';
import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData, SystemChrome, SystemUiMode;
import 'package:sqflite/sqflite.dart';

import 'package:pos_local_engine/pos_local_engine.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_cloud_engine/pos_cloud_engine.dart'
    show CloudApiClient, SyncGatewayBackend;

import 'app_shell.dart';
import 'core/backend/native_backend.dart';
import 'core/backup/drive_backup.dart';

import 'core/sync/actor_grant_service.dart';
import 'core/sync/actor_grant_store.dart';
import 'core/sync/clock_watch.dart';
import 'core/sync/owner_action_reconciler.dart';
import 'core/sync/owner_bootstrap_service.dart';
import 'core/sync/sync_runtime.dart';
import 'core/sync/sync_service.dart';
import 'core/shell/typing_room.dart';
import 'core/shell/refresh.dart';
import 'core/sync/sync_status.dart';
import 'core/theme/app_design.dart';
import 'core/theme/app_theme.dart';
import 'core/utils/app_logger_io.dart';
import 'core/utils/date_formatter.dart';
import 'features/auth/login_screen.dart';
import 'features/licensing/activation_screen.dart';
import 'features/startup/unsupported_database_view.dart';

import 'package:wholesale_pos_app/core/feedback/feedback.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Full screen on tablets and phones; a swipe from the edge shows the bars.
  if (Platform.isAndroid) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }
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
  // Actor grants: the licence authenticates the DEVICE, never the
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
  final userRepository = SqfliteUserRepository(
    db,
    cloudPassword: actorGrantService.changePassword,
  );
  final shiftRepository = SqfliteShiftRepository(db);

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

  // Cloud sync. Priority: legacy baked secret on the owner's own
  // desktop (locked back-office PC, direct PostgREST) → license-gated sync
  // gateway (every buyer build and every phone; carries only the signed
  // license, never a key) → Noop. The gateway URL is either baked via
  // --dart-define=WHOLESALE_POS_SYNC_FN_URL or derived from the licensing
  // function URL, so the release script's defines enable it automatically.
  // Rows queued before activation stay put and flow on the first drain after.
  final clock = ClockWatch(db);
  await clock.start();
  final syncBackend = SyncGatewayBackend.selectBackend(
    client: clock,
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
    userGrantProvider: () async {
      final id = actorGrantStore.currentUserId;
      return id == null ? null : actorGrantStore.grantFor(id);
    },
    onGrantRefused: actorGrantStore.forget,
  );
  final outbox = SqfliteSyncOutboxRepository(db);
  final puller = CloudSyncPuller(
    backend: syncBackend,
    db: db,
    currentUserId: () => actorGrantStore.currentUserId,
  );
  final ownerVoids = OwnerActionReconciler(
    db: db,
    api: CloudApiClient(url: actorGrantService.apiUrl),
    activationCode: '',
  );
  final syncService = SyncService(
    outbox,
    syncBackend,
    puller: puller,
    pullInterval: SyncIntervals.cycle,
    releaseVoids: () => ownerVoids.releaseWithGrants(
      license: actorGrantService.licenseProvider,
      grantFor: actorGrantStore.grantFor,
    ),
  );
  final runtime = SyncRuntime(
    service: syncService,
    puller: puller,
    answer: (body, userId) async {
      await ownerVoids.answerRequest(
        body,
        userId: userId,
        license: actorGrantService.licenseProvider,
        grantFor: actorGrantStore.grantFor,
      );
      await syncService.syncNow(forcePull: true);
    },
  );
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
  final _tapGuard = TapGuard.observer();

  @override
  void initState() {
    super.initState();
    _themeMode = widget.initialDarkMode ? ThemeMode.dark : ThemeMode.light;
  }

  Future<void> _toggleTheme(bool isDark) async {
    setState(() => _themeMode = isDark ? ThemeMode.dark : ThemeMode.light);
    AppDesign.rebuildAll(context);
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
      navigatorObservers: [_tapGuard],
      builder: (_, child) =>
          ClockWarning(child: TapGuard(child: TypingRoom(child: child))),
      theme: AppTheme.light(),
      darkTheme: AppTheme.dark(),
      themeMode: _themeMode,
      home: LicenseWrapper(
        db: widget.db,
        productRepository: widget.productRepository,
        saleRepository: widget.saleRepository,
        userRepository: widget.userRepository,
        shiftRepository: widget.shiftRepository,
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
    Map<String, dynamic>? license;
    try {
      storedCode = await LocalDatabase.getSetting(widget.db, _licenseCodeKey);
      license = await LicenseValidator.validateLicense(
        licenseText: storedCode,
        deviceFingerprint: _fingerprint,
      );
      if (license?['error'] == LicenseValidator.expired) {
        await DeviceActivation.renewIfDue(widget.db);
        license = await LicenseValidator.validateLicense(
          licenseText: await LocalDatabase.getSetting(
            widget.db,
            _licenseCodeKey,
          ),
          deviceFingerprint: _fingerprint,
        );
      }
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
        _error = fresh
            ? null
            : license['error'] == LicenseValidator.expired
            ? 'This device was without internet for too long. Check its date, '
                  'connect it to the internet and open the app again. Nothing '
                  'is lost.'
            : license['error'] as String?;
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
  Timer? _ownerActionTimer;
  late final SessionStore _sessions = SettingsSessionStore(widget.db);

  /// First-owner cloud reconciliation: a native install can
  /// create its OWNER fully offline, but the cloud only learns that owner
  /// through the secure `setup_owner` bootstrap — never through device sync.
  late final OwnerBootstrapService _ownerBootstrap = OwnerBootstrapService(
    db: widget.db,
    apiUrl: const String.fromEnvironment('WHOLESALE_POS_API_URL'),
    activationCodeProvider: () =>
        LocalDatabase.getSetting(widget.db, DeviceActivation.activationCodeKey),
  );

  /// The owner's daily backup in Google Drive.
  late final DriveBackup? _driveBackup = DriveBackup.available
      ? DriveBackup(SqliteLocalDataOps(widget.db))
      : null;
  bool _driveWarningShown = false;
  DateTime? _licenseTry;
  bool _licenseWarningShown = false;
  String? _numbersDay;

  /// Once an hour; see [DeviceActivation.renewIfDue].
  Future<void> _renewLicense() async {
    final now = DateTime.now();
    if (_licenseTry != null &&
        now.difference(_licenseTry!) < const Duration(hours: 1)) {
      return;
    }
    _licenseTry = now;
    try {
      final end = await DeviceActivation.renewIfDue(widget.db);
      if (end == null ||
          end.difference(now) > const Duration(days: 30) ||
          _licenseWarningShown ||
          !mounted) {
        return;
      }
      _licenseWarningShown = true;
      await showResult(
        context,
        ok: false,
        title: 'Connect this device to the internet',
        detail:
            'It was not online for a long time. From '
            '${formatDayShortCore(end.toLocal())} the app will not open until '
            'it is online once.',
      );
    } catch (error, stack) {
      AppLogger.failure(error, stack);
    }
  }

  /// Once a day, while the owner is signed in. The same mistake is told once.
  Future<void> _checkNumbers() async {
    final user = _currentUser;
    final today = formatDayShortCore(DateTime.now());
    if (user == null || user.role != 'OWNER' || _numbersDay == today) return;
    _numbersDay = today;
    try {
      final wrong = await findWrongNumbers(widget.db);
      const key = 'wrong_numbers_told';
      final told = (await LocalDatabase.getSetting(widget.db, key) ?? '')
          .split('\n');
      if (!mounted) return;
      await LocalDatabase.setSetting(widget.db, key, wrong.join('\n'));
      if (wrong.every(told.contains) || !mounted) return;
      await showResult(
        context,
        ok: false,
        title: 'Some numbers are wrong',
        detail: 'Open Settings and press "Check the numbers".',
      );
    } catch (error, stack) {
      _numbersDay = null;
      AppLogger.failure(error, stack);
    }
  }

  Future<void> _backUpToDrive() async {
    final drive = _driveBackup;
    final user = _currentUser;
    if (drive == null || user == null || user.role != 'OWNER') return;
    await drive.backUpIfDue(user.id);
    if (!drive.isStale || _driveWarningShown || !mounted) return;
    _driveWarningShown = true;
    await showResult(
      context,
      ok: false,
      title: 'Google Drive backup stopped',
      detail: '${drive.state.value.error} See Settings.',
    );
  }

  bool _grantPromptShown = false;
  DateTime _lastGrantPromptAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _restoreSession();
    unawaited(_renewLicense());
    // A grant may only become renewable once the network is back.
    _ownerActionTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      _maybePromptGrantRenewal();
      unawaited(_ownerBootstrap.reconcile());
      unawaited(_backUpToDrive());
      unawaited(_renewLicense());
      unawaited(_checkNumbers());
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
    _maybePromptGrantRenewal();
    unawaited(_ownerBootstrap.reconcile());
  }

  /// Grant recovery after offline login / session restore:
  /// a user who signed in while offline holds no server-issued actor grant,
  /// so their queued rows would defer forever. When connectivity is back the
  /// only missing piece is proof of identity — ask for the password ONCE per
  /// cooldown and mint a fresh grant. The register stays usable meanwhile and
  /// no password is ever stored.
  Future<void> _maybePromptGrantRenewal() async {
    final service = widget.actorGrantService;
    final user = _currentUser;
    if (service == null || user == null || _grantPromptShown) return;
    // The password is checked by the cloud: ask only when the last sync got
    // through, so never without internet and never on a build without cloud.
    final sync = widget.syncRuntime?.service.status.value;
    if (!service.isConfigured || sync?.lastSuccess == null) return;
    if (sync?.error != null) return;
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
    await _showGrantRenewalDialog(service, user);
    _lastGrantPromptAt = DateTime.now();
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
        scrollable: true,
        title: const Text('Reconnect cloud sync'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(width: 360),
            const Text(
              'You signed in without internet, or your password was changed. '
              'Enter your password once so this device can send its work to '
              'the cloud. You can keep selling either way.',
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
    // No dispose: the window still draws its fields while it closes.
    final password = passwordController.text;
    final sent = await service.acquire(
      user: user,
      username: user.username,
      password: password,
    );
    if (sent || !mounted) return;
    await showResult(
      context,
      ok: false,
      title: 'Not connected',
      detail:
          'The password is wrong or there is no internet. If it was changed, '
          'use the new one. You will be asked again in 10 minutes.',
    );
  }

  Future<void> _onLoginSuccess(User user) async {
    setState(() => _currentUser = user);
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
  /// gateway attribute queued sales and cash rows to a real user.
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
    widget.actorGrantService?.store.currentUserId = null;
    await _sessions.clear();
    if (!mounted) return;
    setState(() => _currentUser = null);
  }

  /// A till with sync configured must reach the cloud once before it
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
      deviceId: widget.deviceId,
      currentUser: _currentUser!,
      onLogout: _onLogout,
      driveBackup: _driveBackup,
      isDarkMode: widget.isDarkMode,
      onToggleTheme: widget.onToggleTheme,
      syncRuntime: widget.syncRuntime,
    );
  }
}

/// The signed-in shell of a till: [MainScaffold] on the device's own database,
/// woken by and waking the sync.
class MainLayout extends StatefulWidget {
  final Database db;
  final ProductRepository productRepository;
  final SaleRepository saleRepository;
  final UserRepository userRepository;
  final ShiftRepository shiftRepository;
  final String deviceId;
  final User currentUser;
  final VoidCallback onLogout;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;

  /// Drives the "Cloud Sync" row in Settings and refreshes the data screens
  /// when a pull lands another till's transactions.
  final SyncRuntime? syncRuntime;
  final DriveBackup? driveBackup;

  const MainLayout({
    super.key,
    required this.db,
    required this.productRepository,
    required this.saleRepository,
    required this.userRepository,
    required this.shiftRepository,
    required this.deviceId,
    required this.currentUser,
    required this.onLogout,
    required this.isDarkMode,
    required this.onToggleTheme,
    this.syncRuntime,
    this.driveBackup,
  });

  @override
  State<MainLayout> createState() => _MainLayoutState();
}

class _MainLayoutState extends State<MainLayout> {
  final _shell = GlobalKey<MainScaffoldState>();

  late final _backend = NativeBackend(
    db: widget.db,
    deviceId: widget.deviceId,
    products: widget.productRepository,
    sales: widget.saleRepository,
    users: widget.userRepository,
    shifts: widget.shiftRepository,
    syncRuntime: widget.syncRuntime,
    driveBackup: widget.driveBackup,
  );

  ValueNotifier<SyncStatus>? _syncStatus;

  @override
  void initState() {
    super.initState();
    _syncStatus = widget.syncRuntime?.service.status;
    _syncStatus?.addListener(_onSyncStatusChanged);
    fetchFromOtherDevices = _syncStatus == null ? null : _fetchFromOtherDevices;
  }

  @override
  void dispose() {
    _syncStatus?.removeListener(_onSyncStatusChanged);
    if (fetchFromOtherDevices == _fetchFromOtherDevices) {
      fetchFromOtherDevices = null;
    }
    super.dispose();
  }

  /// One sync round for the ↻ button. A round that is already running is waited
  /// for instead. Without internet the page keeps what is on this device.
  Future<bool> _fetchFromOtherDevices() async {
    final service = widget.syncRuntime!.service;
    if (service.isHalted || !service.status.value.configured) return false;
    final ended = Completer<void>();
    void end() => ended.isCompleted ? null : ended.complete();
    service.status.addListener(end);
    try {
      service.syncNow(forcePull: true).ignore();
      await ended.future.timeout(const Duration(seconds: 8), onTimeout: () {});
      return service.status.value.applied > 0;
    } finally {
      service.status.removeListener(end);
    }
  }

  /// A pull that wrote rows means another till made sales no screen here has
  /// shown. Show them now instead of when the page is next opened.
  void _onSyncStatusChanged() {
    if ((_syncStatus?.value.applied ?? 0) <= 0) return;
    _shell.currentState?.reloadUser().ignore();
    _shell.currentState?.refreshCurrent();
  }

  @override
  Widget build(BuildContext context) => MainScaffold(
    key: _shell,
    backend: _backend,
    currentUser: widget.currentUser,
    onLogout: widget.onLogout,
    isDarkMode: widget.isDarkMode,
    onToggleTheme: widget.onToggleTheme,
    // The sync loop may idle for a minute between rounds; a sale must not
    // wait for that.
    onLocalChange: widget.syncRuntime?.service.notifyLocalActivity,
  );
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
