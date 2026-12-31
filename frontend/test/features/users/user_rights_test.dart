import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/app_shell.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/core/shell/phone_frame.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/users/user_management_screen.dart';
import 'package:wholesale_pos_app/features/users/user_rights_view.dart';

import '../../support/rights_people.dart';
import '../../support/rights_people.dart' as people;

User person(String name, List<String> permissions) => User(
  id: name,
  username: name,
  passwordHash: '',
  salt: '',
  role: 'CASHIER',
  permissions: permissions,
);

void main() {
  late List<String> saved;

  Future<void> open(
    WidgetTester tester,
    User user, {
    bool canEdit = true,
    Size size = const Size(1400, 900),
    Brightness brightness = Brightness.light,
    double textScale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(
            body: UserRightsView(
              user: user,
              canEdit: canEdit,
              onSave: (p) async => saved = p,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Finder choice(String key, String label) => find.descendant(
    of: find.byKey(ValueKey('line_$key')),
    matching: find.text(label),
  );

  final dawitPerson = person('dawit', ['pos', 'customers:yes', 'rights:2']);
  final dawit_ = people.dawit;
  final dawit = person('Dawit', ['pos', 'history', 'sale_return:ask', 'rights:2']);

  testWidgets('a line: one change, a dot, save; back again is no change', (
    tester,
  ) async {
    saved = [];
    await open(tester, dawit);
    await press(tester, find.byKey(const ValueKey('open_history')));
    await press(tester, choice('sale_return', 'Yes'));
    expect(find.text('1 change'), findsOneWidget);
    expect(find.byKey(const ValueKey('dot_sale_return')), findsOneWidget);
    await press(tester, choice('sale_return', 'Ask'));
    expect(find.text('Save'), findsNothing);
    await press(tester, choice('sale_return', 'Yes'));
    await press(tester, find.text('Undo'));
    expect(find.byKey(const ValueKey('dot_sale_return')), findsNothing);
    await press(tester, choice('sale_return', 'Yes'));
    await press(tester, find.text('Save'));
    expect(saved.toSet(), {'pos', 'history', 'sale_return:yes', 'rights:2'});
    expect(
      rightsChanges(dawit, person('Dawit', saved)),
      ['Return items Ask to Yes'],
    );
  });

  testWidgets('the Customers switch writes customers:no and keeps the till', (
    tester,
  ) async {
    await open(tester, dawit);
    await press(tester, find.byKey(const ValueKey('switch_customers')));
    expect(
      find.text(
        'Hidden from Dawit. Can still choose and add a customer while selling.',
      ),
      findsOneWidget,
    );
    await press(tester, find.text('Save'));
    expect(saved, containsAll(['pos', 'customers:no']));
    final after = person('Dawit', saved);
    expect(may(after, 'customers'), Right.no);
    expect(rightsChanges(dawit, after), ['Customers page on to off']);
  });

  testWidgets('one line changes only that line', (tester) async {
    const ticks = ['warehouse', 'warehouse_fill', 'bulk_orders_take'];
    final abel = person('Abel', ticks);
    await open(tester, abel);
    await press(tester, find.byKey(const ValueKey('open_warehouse')));
    await press(tester, choice('give_undo', 'Yes'));
    await press(tester, find.text('Save'));
    expect(saved.toSet(), {...ticks, 'give_undo:yes', 'rights:2'});
    expect(rightsChanges(abel, person('Abel', saved)), [
      'Undo a Give No to Yes',
    ]);
  });

  testWidgets('a hidden page says what can still be done', (tester) async {
    await open(tester, person('Dawit', ['pos']));
    expect(
      find.textContaining('Hidden, but can still: Edit a finished sale'),
      findsOneWidget,
    );
  });

  testWidgets('someone who may only look can press nothing', (tester) async {
    saved = [];
    await open(tester, dawit, canEdit: false);
    await press(tester, find.byKey(const ValueKey('open_history')));
    await tester.tap(choice('sale_return', 'Yes'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('Save'), findsNothing);
    for (final s in tester.widgetList<Switch>(find.byType(Switch))) {
      expect(s.onChanged, isNull);
    }
  });

  int picked(WidgetTester tester, String key) => tester
      .widget<AppSegmented>(
        find.descendant(
          of: find.byKey(ValueKey('line_$key')),
          matching: find.byType(AppSegmented),
        ),
      )
      .selectedIndex;

  testWidgets('opened again after saving: Yes, and no dot', (tester) async {
    saved = [];
    await open(tester, dawit);
    await press(tester, find.byKey(const ValueKey('open_history')));
    final ask = picked(tester, 'sale_return');
    await press(tester, choice('sale_return', 'Yes'));
    await press(tester, find.text('Save'));

    await tester.pumpWidget(const SizedBox());
    await open(tester, person('Dawit', saved));
    await press(tester, find.byKey(const ValueKey('open_history')));
    expect(picked(tester, 'sale_return'), isNot(ask));
    expect(may(person('Dawit', saved), 'sale_return'), Right.yes);
    expect(find.byKey(const ValueKey('dot_sale_return')), findsNothing);
    expect(find.text('Save'), findsNothing);
  });

  Future<Database> shop(WidgetTester tester, List<User> people) async {
    final db = (await tester.runAsync(() async {
      final db = await LocalDatabase.openInMemory();
      final now = DateTime.now().toIso8601String();
      for (final u in [
        User(
          id: 'owner',
          username: 'owner',
          passwordHash: '',
          salt: '',
          role: 'OWNER',
          permissions: const [],
        ),
        ...people,
      ]) {
        await db.insert('users', {
          'id': u.id,
          'username': u.username,
          'password_hash': 'x',
          'salt': 'y',
          'role': u.role,
          'permissions': jsonEncode(u.permissions),
          'is_active': 1,
          'created_at': now,
        });
      }
      return db;
    }))!;
    addTearDown(db.close);
    return db;
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  for (final width in [400.0, 1400.0]) {
    testWidgets('Customers off takes Customers out of the menu, at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = await shop(tester, [dawitPerson]);
      final backend = NativeBackend(
        db: db,
        deviceId: 'device-1',
        users: SqfliteUserRepository(db),
      );

      for (final (rights, shown) in [
        ('customers:yes', true),
        ('customers:no', false),
      ]) {
        SyncOutbox.signedInUserId = 'dawit';
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          MaterialApp(
            home: MainScaffold(
              backend: backend,
              currentUser: person('dawit', ['pos', rights, 'rights:2']),
              onLogout: () {},
              isDarkMode: false,
              onToggleTheme: () {},
            ),
          ),
        );
        await settle(tester);
        if (width < 900) {
          final more = find.text('More');
          if (more.evaluate().isNotEmpty) {
            await tester.tap(more.first);
            await settle(tester);
          }
        }
        expect(
          find.text('Customers'),
          shown ? findsWidgets : findsNothing,
          reason: rights,
        );
      }
      SyncOutbox.signedInUserId = null;
    });
  }

  testWidgets('Sami sees the Users page and can press nothing', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final db = await shop(tester, [sami, abel]);
    await tester.pumpWidget(
      MaterialApp(
        home: UserManagementScreen(
          userRepository: SqfliteUserRepository(db),
          currentUser: sami,
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.byKey(const ValueKey('user_card_abel')));
    await settle(tester);
    expect(find.text('What Abel can do'), findsOneWidget);
    for (final s in tester.widgetList<Switch>(find.byType(Switch))) {
      expect(s.onChanged, isNull);
    }
    for (final menu in tester.widgetList<MoreMenu>(find.byType(MoreMenu))) {
      expect(menu.items, isEmpty);
    }
    expect(find.text('Add user'), findsNothing);
    expect(find.text('Save'), findsNothing);
    // No word for a kind of person, in the list or on the page.
    for (final kind in [
      'Cashier',
      'CASHIER',
      'Manager',
      'Co-owner',
      'Store keeper',
    ]) {
      expect(find.textContaining(kind), findsNothing, reason: kind);
    }
  });

  for (final width in [400.0, 1400.0]) {
    testWidgets('each of the five sees their own pages only, at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = await shop(tester, [abel, dawit_, musa, hana, sami]);
      final backend = NativeBackend(
        db: db,
        deviceId: 'device-1',
        users: SqfliteUserRepository(db),
      );
      const settings = 'Settings';
      final expected = {
        abel: {'POS', 'Register', 'Customers', settings},
        dawit_: {'POS', 'Register', 'Customers', 'Reports', settings},
        // Faktur: the take tick opens it, as before this change.
        musa: {'Faktur', 'Warehouse', 'Inventory', 'Purchased', settings},
        hana: {'Customers', settings},
        sami: {
          'Dashboard', 'POS', 'Register', 'Faktur', 'Warehouse', 'Inventory', //
          'Purchased', 'Salesman', 'Customers', 'Reports', settings,
        },
      };
      for (final entry in expected.entries) {
        final user = entry.key;
        SyncOutbox.signedInUserId = user.id;
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(
          MaterialApp(
            home: MainScaffold(
              backend: backend,
              currentUser: user,
              onLogout: () {},
              isDarkMode: false,
              onToggleTheme: () {},
            ),
          ),
        );
        await settle(tester);
        final shown = width < 600
            ? {
                for (final d
                    in tester.widget<PhoneFrame>(find.byType(PhoneFrame))
                        .destinations)
                  d.label,
              }
            : {
                for (final w in tester.widgetList(
                  find.byWidgetPredicate(
                    (w) => '${w.runtimeType}' == '_SidebarNavButton',
                  ),
                ))
                  (w as dynamic).label as String,
              };
        expect(shown, entry.value, reason: user.username);
      }
      SyncOutbox.signedInUserId = null;
    });
  }

  testWidgets('pages follow a change of rights without signing out', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final db = await shop(tester, [hana]);
    SyncOutbox.signedInUserId = hana.id;
    await tester.pumpWidget(
      MaterialApp(
        home: MainScaffold(
          backend: NativeBackend(
            db: db,
            deviceId: 'device-1',
            users: SqfliteUserRepository(db),
          ),
          currentUser: hana,
          onLogout: () {},
          isDarkMode: false,
          onToggleTheme: () {},
        ),
      ),
    );
    await settle(tester);
    Set<String> shown() => {
      for (final w in tester.widgetList(
        find.byWidgetPredicate(
          (w) => '${w.runtimeType}' == '_SidebarNavButton',
        ),
      ))
        (w as dynamic).label as String,
    };
    expect(shown(), {'Customers', 'Settings'});
    // What a pull from another device writes.
    await tester.runAsync(
      () => db.update(
        'users',
        {'permissions': jsonEncode(abel.permissions)},
        where: 'id = ?',
        whereArgs: [hana.id],
      ),
    );
    await tester.runAsync(
      () => tester.state<MainScaffoldState>(find.byType(MainScaffold))
          .reloadUser(),
    );
    await settle(tester);
    expect(shown(), {'POS', 'Register', 'Customers', 'Settings'});
    SyncOutbox.signedInUserId = null;
  });

  testWidgets('Add user asks for no list of ticks', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final db = await shop(tester, []);
    await tester.pumpWidget(
      MaterialApp(
        home: UserManagementScreen(
          userRepository: SqfliteUserRepository(db),
          currentUser: User(id: 'owner', username: 'owner', passwordHash: '', salt: '', role: 'OWNER'),
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.text('Add user'));
    await settle(tester);
    expect(find.text('Phone Number'), findsOneWidget);
    // Only the owner box, no list of page ticks.
    expect(find.byType(Checkbox), findsOneWidget);
    expect(find.text('Owner access (sees everything)'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
  });

  for (final width in [400.0, 1400.0]) {
    for (final brightness in Brightness.values) {
      testWidgets('no overflow at $width, ${brightness.name}, large text', (
        tester,
      ) async {
        await open(
          tester,
          dawit,
          size: Size(width, 900),
          brightness: brightness,
          textScale: 1.6,
        );
        await press(tester, find.byKey(const ValueKey('open_history')));
        await press(tester, choice('sale_return', 'Yes'));
        expect(tester.takeException(), isNull);
        for (final kind in ['Cashier', 'Manager', 'Co-owner', 'Store keeper']) {
          expect(find.textContaining(kind), findsNothing);
        }
      });
    }
  }
}
