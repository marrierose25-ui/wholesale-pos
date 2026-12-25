import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/main.dart';

// The Android (native) shell is [MainLayout]; it picks its chrome purely by
// window width: < 600dp is the compact phone layout (hamburger + bottom pill
// nav), >= 600dp is the wide sidebar layout that tablets and desktops share.
// This guards the tablet contract of the single APK: a tablet-width window must
// auto-render the wide sidebar (no phone hamburger) without overflowing, while
// a phone-width window still gets the compact layout.
//
// A zero-tick CASHIER is used so the shell mounts only the always-visible
// Settings destination — no data-loading screens fire, keeping the render
// deterministic while still exercising the real responsive scaffold.
void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-staff',
      'username': 'staff',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'created_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  final staff = User(
    id: 'u-staff',
    username: 'staff',
    passwordHash: 'x',
    salt: 'y',
    role: 'CASHIER',
    permissions: const [],
  );

  Widget shell({User? user}) => MainLayout(
    db: db,
    productRepository: SqfliteProductRepository(db),
    saleRepository: SqfliteSaleRepository(db),
    userRepository: SqfliteUserRepository(db),
    shiftRepository: SqfliteShiftRepository(db),
    deviceId: 'test-device',
    currentUser: user ?? staff,
    onLogout: () {},
    isDarkMode: true,
    onToggleTheme: () {},
  );

  Future<void> pumpAt(WidgetTester tester, Size size, {User? user}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: shell(user: user)));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await tester.pump();
    });

    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'tablet portrait width shows the wide sidebar, not the phone chrome',
    (tester) async {
      // 800x1180 ~ an 8-9" tablet in portrait: >= 600dp wide -> sidebar layout.
      await pumpAt(tester, const Size(800, 1180));

      // The compact-only hamburger must be gone...
      expect(find.byIcon(CupertinoIcons.line_horizontal_3), findsNothing);
      // ...and the sidebar's brand + nav labels render instead.
      expect(find.text('Settings'), findsWidgets);
      expect(find.text('Wholesale POS'), findsWidgets);
    },
  );

  testWidgets('landscape tablet width also renders the wide sidebar', (
    tester,
  ) async {
    // 1280x800 ~ a 10" tablet in landscape (>= 900dp -> full-width sidebar).
    await pumpAt(tester, const Size(1280, 800));
    expect(find.byIcon(CupertinoIcons.line_horizontal_3), findsNothing);
    expect(find.text('Wholesale POS'), findsWidgets);
  });

  // Phone redesign (Dec 2026): the hamburger and side drawer became a bottom
  // bar with a "More" page.
  testWidgets('phone width gets the bottom bar, More and a way back', (
    tester,
  ) async {
    // Companion guard: proves the breakpoint is width-driven, not always-wide.
    // Somebody with every page: with five or fewer there is no More.
    await pumpAt(
      tester,
      const Size(390, 844),
      user: User(
        id: staff.id,
        username: 'staff',
        passwordHash: 'x',
        salt: 'y',
        role: 'OWNER',
      ),
    );
    expect(find.byIcon(CupertinoIcons.line_horizontal_3), findsOneWidget);
    expect(find.byType(Drawer), findsNothing);
    await tester.tap(find.byKey(const ValueKey('phone_more')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Goods'), findsOneWidget);
    await tester.tap(find.text('Customers').last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Goods'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('app-top-bar-back')).last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Goods'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone bottom bar supports a warehouse badge', (tester) async {
    final now = DateTime.now().toIso8601String();
    await tester.runAsync(() async {
      for (var i = 0; i < 3; i++) {
        await db.insert('picklists', {
          'id': 'pick-$i',
          'customer_name': 'Customer',
          'status': 'PENDING',
          'created_by': staff.id,
          'created_at': now,
          'updated_at': now,
        });
      }
    });
    final warehouseUser = User(
      id: staff.id,
      username: 'staff',
      passwordHash: 'x',
      salt: 'y',
      role: 'CASHIER',
      permissions: const ['warehouse'],
    );
    tester.view.physicalSize = const Size(400, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: shell(user: warehouseUser)));
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }
    });
    expect(find.text('Warehouse'), findsWidgets);
    expect(find.text('3'), findsWidgets);
    final badge = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_CountDot').last;
    final number = find.descendant(of: badge, matching: find.text('3'));
    final center = tester.getCenter(badge);
    final textCenter = tester.getCenter(number);
    expect((center.dx - textCenter.dx).abs(), lessThanOrEqualTo(1.5));
    expect((center.dy - textCenter.dy).abs(), lessThanOrEqualTo(1.5));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
