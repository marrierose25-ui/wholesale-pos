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
  late List<Map<String, dynamic>> sent;
  late Map<String, dynamic> profile;
  late _WebBackend backend;
  const logo =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

  setUp(() {
    asked = [];
    sent = [];
    profile = {'name': 'Aymeni', 'phone': '0911000001', 'logo_base64': logo};
    backend = _WebBackend(
      CloudApiClient(
        url: 'http://127.0.0.1/pos-api',
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map;
          asked.add(body['action'] as String);
          sent.add(Map<String, dynamic>.from(body));
          if (body['action'] == 'save_shop_profile') {
            profile = {
              ...profile,
              ...Map<String, dynamic>.from(body['shop_profile'] as Map),
            };
          }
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
                'get_shop_profile' => {'shop_profile': profile},
                'list_users' => {
                  'users': [
                    {
                      'id': 'o',
                      'username': 'owner',
                      'role': 'OWNER',
                      'active': true,
                      'permissions': <String>[],
                      'is_demo': false,
                    },
                  ],
                },
                'check_numbers' => {'wrong': ['Sale 7: 1.00 was paid.']},
                'list_audit' => {'audit_logs': <Object?>[]},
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

  testWidgets('Check the numbers shows what the server found', (tester) async {
    await open(tester);
    await tester.tap(find.text('Check the numbers'));
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('Some numbers are wrong'), findsOneWidget);
    expect(find.textContaining('Sale 7: 1.00 was paid.'), findsOneWidget);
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

  Future<void> waitThroughResult(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.pumpAndSettle();
  }

  testWidgets('banks on the web keep the shop name, phone and logo', (
    tester,
  ) async {
    await open(tester);
    await tester.enterText(find.byKey(const Key('bank_name')), 'Dashen');
    await tester.pump();
    await tester.tap(find.byKey(const Key('bank_add')));
    await waitThroughResult(tester);

    await tester.tap(find.byTooltip('Rename Dashen'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'Dashen 2',
    );
    await tester.tap(find.text('Save'));
    await waitThroughResult(tester);

    await tester.tap(find.byTooltip('Remove Dashen 2'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove').last);
    await waitThroughResult(tester);

    final saves = [
      for (final body in sent)
        if (body['action'] == 'save_shop_profile') body,
    ];
    expect(saves.length, 3);
    for (final save in saves) {
      final p = save['shop_profile'] as Map;
      expect(p['name'], 'Aymeni');
      expect(p['phone'], '0911000001');
      expect(p['logo_base64'], logo);
    }
    expect((saves[0]['shop_profile'] as Map)['banks'], 'Dashen');
    expect((saves[1]['shop_profile'] as Map)['banks'], 'Dashen 2');
    expect((saves[2]['shop_profile'] as Map)['banks'], '');
  });

  testWidgets('Users and Audit log open from Settings on the web', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Users'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsNothing);
    expect(find.text('Users'), findsWidgets);
    expect(asked, contains('list_users'));

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Audit log'));
    await tester.pumpAndSettle();
    expect(find.text('Audit logs'), findsOneWidget);
    expect(asked, contains('list_audit'));
  });

  testWidgets('deactivating a device on the web sends no license', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('My devices'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Deactivate'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Deactivate').last);
    await waitThroughResult(tester);

    final calls = [
      for (final body in sent)
        if (body['action'] == 'deactivate_device') body,
    ];
    expect(calls.length, 1);
    expect(calls.single['registration_id'], 'r1');
    expect(calls.single.containsKey('license'), isFalse);
    expect(calls.single.containsKey('device_fingerprint'), isFalse);
  });
}

class _WebBackend extends AppBackend {
  _WebBackend(this.cloudApi);

  @override
  late final reporting = CloudReportingRepository(cloudApi);
  @override
  final CloudApiClient cloudApi;
  @override
  late final ShopProfileRepository shopProfile = CloudShopProfileRepository(
    cloudApi,
  );
  @override
  late final UserRepository users = CloudUserRepository(cloudApi);
  @override
  late final SaleRepository sales = CloudSaleRepository(cloudApi);
  @override
  Future<String?> getSetting(String key) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}
