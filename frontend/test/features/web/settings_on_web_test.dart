import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:wholesale_pos_app/core/backend/app_backend.dart';
import 'package:wholesale_pos_app/features/settings/settings_screen.dart';

// Settings as an owner sees it in a browser: what a phone has, or a line that
// says where to do it.
void main() {
  late List<String> asked;
  late _WebBackend backend;

  setUp(() {
    asked = [];
    backend = _WebBackend(
      CloudApiClient(
        url: 'http://127.0.0.1/pos-api',
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map;
          asked.add(body['action'] as String);
          return http.Response(
            jsonEncode({
              'ok': true,
              ...switch (body['action']) {
                'backup_pull' => {'pages': <Object?>[], 'next': null},
                'backup_audit_logs' => {'rows': <Object?>[]},
                'list_devices' => {
                  'active_devices': 1,
                  'devices': [
                    {'id': 'r1', 'device_name': 'Shop phone', 'is_self': true},
                  ],
                },
                _ => const <String, Object?>{},
              },
            }),
            200,
          );
        }),
      )..token = 'session',
    );
  });

  Future<void> open(WidgetTester tester, {User? user}) async {
    tester.view.physicalSize = const Size(1400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsScreen(
          backend: backend,
          currentUser:
              user ??
              User(
                id: 'o',
                username: 'owner',
                passwordHash: '',
                salt: '',
                role: 'OWNER',
              ),
          onLogout: () {},
          isDarkMode: false,
          onToggleTheme: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('the page and its two lines', (tester) async {
    await open(tester);
    for (final key in ['shop', 'banks', 'account', 'people', 'data']) {
      expect(find.byKey(ValueKey('settings_$key')), findsOneWidget);
    }
    expect(find.text('Stay signed in in this browser'), findsOneWidget);
    expect(
      find.text('To bring back a backup, use a phone or PC.'),
      findsOneWidget,
    );
    expect(
      find.text('The daily Google Drive backup runs on a phone or PC.'),
      findsOneWidget,
    );
    expect(find.text('Pending Owner Approvals'), findsNothing);
    expect(find.text('Wholesale POS • Cloud (browser)'), findsOneWidget);
  });

  testWidgets('a backup is read first, then saved with a press', (tester) async {
    await open(tester);
    await tester.tap(find.text('Export Data (Backup)'));
    // The circle behind the question turns on, so this never settles.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(asked, containsAllInOrder([
      'backup_pull',
      'backup_audit_logs',
      'backup_done',
    ]));
    expect(find.text('The backup is ready'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('My devices asks for no code and marks none as this one', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('My devices'));
    await tester.pumpAndSettle();
    expect(find.text('Shop phone'), findsOneWidget);
    expect(find.text('This device'), findsNothing);
  });
  testWidgets('a worker sees no owner sections', (tester) async {
    await open(
      tester,
      user: User(
        id: 'w1',
        username: '0700000002',
        passwordHash: '',
        salt: '',
        role: 'CASHIER',
      ),
    );
    for (final key in ['shop', 'banks', 'data', 'users', 'audit']) {
      expect(find.byKey(ValueKey('settings_$key')), findsNothing);
    }
    expect(find.text('My devices'), findsNothing);
    expect(find.text('Users'), findsNothing);
    expect(find.text('Audit log'), findsNothing);
  });

  testWidgets('a worker ticked for users and audit sees only those two more', (
    tester,
  ) async {
    await open(
      tester,
      user: User(
        id: 'w2',
        username: '0700000003',
        passwordHash: '',
        salt: '',
        role: 'CASHIER',
        permissions: const ['users', 'audit'],
      ),
    );
    expect(find.byKey(const ValueKey('settings_users')), findsOneWidget);
    expect(find.byKey(const ValueKey('settings_audit')), findsOneWidget);
    for (final key in ['shop', 'banks', 'data']) {
      expect(find.byKey(ValueKey('settings_$key')), findsNothing);
    }
    expect(find.text('My devices'), findsNothing);
  });
}

class _WebBackend extends AppBackend {
  _WebBackend(this.cloudApi);

  @override
  final CloudApiClient cloudApi;
  @override
  late final ShopProfileRepository shopProfile = CloudShopProfileRepository(
    cloudApi,
  );
  @override
  late final UserRepository users = CloudUserRepository(cloudApi);
  @override
  Future<String?> getSetting(String key) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
