import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/reporting.dart';
import 'package:wholesale_pos_app/app_shell.dart';
import 'package:wholesale_pos_app/core/backend/app_backend.dart';

/// A storage-agnostic fake over the [AppBackend] seam so the shared shell can be
/// exercised in a pure widget test — no Supabase, no dart:io, no localStorage.
/// The auth-gate transitions only touch [users] + [session] + settings, so the
/// data repositories are reachable-but-unused stubs.
class _FakeBackend extends AppBackend {
  final _FakeUsers _users = _FakeUsers();
  final _MemorySession _session = _MemorySession();
  final Map<String, String> settings = {};
  bool provisioned = true;
  final ValueNotifier<int> invalidated = ValueNotifier<int>(0);

  @override
  Listenable? get sessionInvalidated => invalidated;

  final ValueNotifier<bool> missing = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool>? get dataMissing => missing;

  @override
  ProductRepository get products => _StubProducts();

  @override
  SaleRepository get sales => _StubSales();

  @override
  ReportingRepository? get reporting => _StubReporting();

  @override
  UserRepository get users => _users;

  @override
  ShiftRepository get shifts => _StubShifts();

  @override

  @override
  SessionStore get session => _session;

  @override
  String get deviceId => 'test-device';

  @override
  bool get supportsLocalDataOps => false;

  @override
  bool get isProvisioned => provisioned;

  @override
  Future<String?> getSetting(String key) async => settings[key];

  @override
  Future<void> setSetting(String key, String value) async {
    settings[key] = value;
  }

  /// For tests that simulate an unprovisioned native backend.
  @override
  Widget buildActivationGate({required VoidCallback onReady}) {
    return const Scaffold(body: Center(child: Text('ACTIVATION_GATE')));
  }

  @override
  Widget settingsScreen({
    required User currentUser,
    required VoidCallback onLogout,
    required bool isDarkMode,
    required VoidCallback onToggleTheme,
  }) {
    return const SizedBox.shrink();
  }
}

class _FakeUsers implements UserRepository {
  final Map<String, User> byId = {};
  bool offline = false;

  @override
  Future<bool> hasUsers() async => true;

  @override
  Future<User?> getById(String id) async =>
      offline ? throw Exception('Could not reach the server.') : byId[id];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('unused in auth-gate test');
}

class _MemorySession implements SessionStore {
  SessionData? _data;
  @override
  Future<void> clear() async => _data = null;
  @override
  Future<SessionData?> load() async => _data;
  @override
  Future<void> save(SessionData session) async => _data = session;
}

// Reachable-but-unused repository stubs: they throw if the shell ever asks a
// data screen for rows, which is exactly what these auth-gate tests avoid by
// stopping at the gate / login.
class _StubProducts implements ProductRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('data screen reached in auth-gate test');
}

class _StubSales implements SaleRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('data screen reached in auth-gate test');
}

class _StubShifts implements ShiftRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('data screen reached in auth-gate test');
}

class _StubReporting implements ReportingRepository {
  @override
  Future<List<Map<String, dynamic>>> getRevenueTrend(
    DateRange period, {
    String? userId,
  }) async => [];

  @override
  Future<Map<String, int>> getDashboardStats({
    String? userId,
    DateRange? period,
  }) async => {};

  @override
  Future<List<Map<String, dynamic>>> getAuditLogs({
    String? userId,
    int limit = 500,
  }) async => [];

  @override
  Future<int> getTodayRevenue({String? userId}) async => 0;

  @override
  Future<List<Map<String, dynamic>>> getProductSalesSummary({
    String? userId,
    DateRange? period,
  }) async => [];

  @override
  Future<List<Map<String, dynamic>>> getCashierPerformance({
    String? userId,
    DateRange? period,
  }) async => [];

  // Reporting: the shell in this test never opens a profit
  // report, so the stubs only satisfy the contract.
  @override
  Future<ProfitSummary> profitSummary({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async => const ProfitSummary(
    revenueMinor: 0,
    costMinor: null,
    grossProfitMinor: null,
    stockLossMinor: 0,
    netProfitMinor: null,
    marginBasisPoints: null,
    salesCount: 0,
    missingCostLines: 0,
    trackingStartedAt: null,
  );

  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async => const [];

  @override
  Future<List<ItemProfit>> itemProfit({
    required DateTime from,
    required DateTime to,
    required int limit,
    required ItemProfitSort sort,
    String? productId,
    String? userId,
  }) async => const [];

  @override
  Future<InventoryValue> inventoryValue({
    String? storeId,
    String? userId,
  }) async => const InventoryValue(
    totalValueMinor: 0,
    itemCount: 0,
    missingCostItems: 0,
  );

  @override
  Future<List<StockLossRow>> stockLosses({
    required DateTime from,
    required DateTime to,
    String? userId,
  }) async => const [];
}

void main() {
  testWidgets('unprovisioned backend shows the activation gate first', (
    tester,
  ) async {
    final backend = _FakeBackend()..provisioned = false;
    backend.settings[SessionStore.rememberKey] = '0';

    await tester.pumpWidget(PosRoot(backend: backend, initialDarkMode: true));
    await tester.pumpAndSettle();

    expect(find.text('ACTIVATION_GATE'), findsOneWidget);
    expect(find.text('Sign in'), findsNothing);
  });

  testWidgets(
    'provisioned backend with remember-off lands on the login screen',
    (tester) async {
      final backend = _FakeBackend();
      backend.settings[SessionStore.rememberKey] = '0';

      await tester.pumpWidget(PosRoot(backend: backend, initialDarkMode: true));
      await tester.pumpAndSettle();

      expect(find.text('ACTIVATION_GATE'), findsNothing);
      expect(find.text('Sign in'), findsWidgets);
    },
  );

  // Feature-driven nav: an account's ticks decide the visible destinations,
  // and Settings is always present. A zero-tick staff session is the one
  // shell render that never mounts a data-loading screen (all feature screens
  // are filtered out), so the throwing repo stubs stay untouched.
  testWidgets(
    'staff with no ticks still enters the shell and sees only Settings',
    (tester) async {
      final backend = _FakeBackend();
      backend._users.byId['staff-1'] = User(
        id: 'staff-1',
        username: 'sam',
        passwordHash: 'h',
        salt: 's',
        role: 'CASHIER',
        permissions: const [],
      );
      await backend.session.save(
        SessionData.create('staff-1', lifetime: SessionStore.defaultLifetime),
      );

      await tester.pumpWidget(PosRoot(backend: backend, initialDarkMode: true));
      await tester.pumpAndSettle();

      // Resumed straight into the shell — no login screen.
      expect(find.text('Sign in'), findsNothing);
      // Settings survives the feature filter (logout / theme always reachable).
      expect(find.text('Settings'), findsWidgets);
      // Every un-ticked destination is absent from the nav.
      for (final label in const ['Dashboard', 'POS', 'Register', 'History']) {
        expect(find.text(label), findsNothing);
      }
    },
  );

  testWidgets('a server-revoked session returns to the login screen (WEB-03)', (
    tester,
  ) async {
    final backend = _FakeBackend();
    backend._users.byId['staff-1'] = User(
      id: 'staff-1',
      username: 'sam',
      passwordHash: 'h',
      salt: 's',
      role: 'CASHIER',
      permissions: const [],
    );
    await backend.session.save(
      SessionData.create('staff-1', lifetime: SessionStore.defaultLifetime),
    );

    await tester.pumpWidget(PosRoot(backend: backend, initialDarkMode: true));
    await tester.pumpAndSettle();
    expect(find.text('Sign in'), findsNothing);

    backend.invalidated.value++;
    await tester.pumpAndSettle();

    expect(find.text('Sign in'), findsWidgets);
    expect(await backend.session.load(), isNull);
  });

  testWidgets('bad internet at reopening asks to try again, not to sign in', (
    tester,
  ) async {
    final backend = _FakeBackend();
    backend._users
      ..offline = true
      ..byId['staff-1'] = User(
        id: 'staff-1',
        username: 'sam',
        passwordHash: 'h',
        salt: 's',
        role: 'CASHIER',
        permissions: const [],
      );
    await backend.session.save(
      SessionData.create('staff-1', lifetime: SessionStore.defaultLifetime),
    );

    await tester.pumpWidget(PosRoot(backend: backend, initialDarkMode: false));
    await tester.pumpAndSettle();
    expect(find.text('Could not reach the server'), findsOneWidget);

    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Could not reach the server'), findsOneWidget);

    backend._users.offline = false;
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsWidgets);
    expect(find.text('Sign in'), findsNothing);
  });

  testWidgets('missing data is said over the page and goes away again', (
    tester,
  ) async {
    final backend = _FakeBackend();
    backend.settings[SessionStore.rememberKey] = '0';
    await tester.pumpWidget(PosRoot(backend: backend, initialDarkMode: false));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '0912');

    const notice = Key('missing_data_notice');
    expect(find.byKey(notice), findsNothing);
    backend.missing.value = true;
    await tester.pumpAndSettle();
    expect(find.byKey(notice), findsOneWidget);
    expect(find.text('0912'), findsOneWidget, reason: 'the page is kept');
    backend.missing.value = false;
    await tester.pumpAndSettle();
    expect(find.byKey(notice), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
