import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/feedback/tap_guard.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/main.dart';

import '../test/core/sync/round6_offline_week_test.dart' show playOfflineWeek;

/// The whole app on a real Android system: its own SQLite, keyboard, fonts and
/// screen. A shop with a week of work is opened, every page is visited, a sale
/// is made by hand, the shop is backed up and brought back, and then a robot
/// presses at random. Any error on the screen fails the test.
///
/// Run: flutter test integration_test/whole_app_test.dart -d DEVICE
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a shop day on Android', (tester) async {
    final support = await getApplicationSupportDirectory();
    final dir = await support.createTemp('whole_app');
    final path = '${dir.path}/shop.db';
    var db = await LocalDatabase.openAt(path);
    await playOfflineWeek(db, closeDay: false);
    await db.update('store_inventory', {'on_hand_milliunits': 1000000000});

    Future<void> settle([int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    Future<void> until(Finder what) async {
      for (var i = 0; i < 100 && what.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(what, findsWidgets);
    }

    void calm(String after) {
      final error = tester.takeException();
      if (error != null) fail('after $after: $error');
    }

    Future<void> open() async {
      final users = SqfliteUserRepository(db);
      final owner = (await users.getAllUsers()).firstWhere(
        (u) => u.id == 'owner-1',
      );
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: AppTheme.light(),
          navigatorObservers: [TapGuard.observer()],
          builder: (_, child) => TapGuard(child: child),
          home: MainLayout(
            db: db,
            productRepository: SqfliteProductRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            userRepository: users,
            shiftRepository: SqfliteShiftRepository(db),
            deviceId: 'device-1',
            currentUser: owner,
            onLogout: () {},
            isDarkMode: false,
            onToggleTheme: () {},
          ),
        ),
      );
      await settle(30);
      calm('opening');
    }

    final more = find.byKey(const ValueKey('phone_more')).hitTestable();
    Future<void> home() async {
      FocusManager.instance.primaryFocus?.unfocus();
      for (var i = 0; i < 8 && more.evaluate().isEmpty; i++) {
        await tester.binding.handlePopRoute();
        await settle();
        // A half-made form asks first.
        final leave = find.textContaining(RegExp('^(Leave|Discard)'));
        if (leave.hitTestable().evaluate().isNotEmpty) {
          await tester.tap(leave.hitTestable().last);
          await settle();
        }
      }
      expect(more, findsOneWidget, reason: 'the way back to the main pages');
    }

    Future<void> go(String page) async {
      await home();
      var tab = find.text(page).hitTestable();
      if (tab.evaluate().isEmpty) {
        await tester.tap(more);
        await settle();
        tab = find.text(page).hitTestable();
        if (tab.evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            find.text(page),
            200,
            scrollable: find.byType(Scrollable).hitTestable().last,
          );
          await settle();
        }
      }
      await tester.tap(tab.last);
      await settle(20);
      calm(page);
    }

    const pages = [
      'Dashboard',
      'POS',
      'Register',
      'Warehouse',
      'Inventory',
      'Purchased',
      'Faktur',
      'Customers',
      'Salesman',
      'Reports',
      'Settings',
    ];
    await open();
    for (final page in pages) {
      await go(page);
      final refresh = find.byTooltip('Refresh').hitTestable();
      if (refresh.evaluate().isNotEmpty) {
        await tester.tap(refresh.first);
        await settle();
        calm('$page, refresh');
      }
    }

    // A sale by hand.
    Future<int> count(String table) async => Sqflite.firstIntValue(
      await db.rawQuery('SELECT COUNT(*) FROM $table'),
    )!;
    final before = await count('sales');
    final store =
        (await db.rawQuery(
              'SELECT s.id, s.name FROM stores s '
              'JOIN store_inventory i ON i.store_id = s.id '
              "WHERE i.product_id = 'rice' AND s.deleted_at IS NULL",
            )).first;
    await go('POS');
    await tester.tap(find.byKey(const Key('pos_store_select')));
    await settle();
    await tester.tap(find.text('${store['name']}').hitTestable().last);
    await settle();
    await tester.enterText(
      find.descendant(
        of: find.byKey(ValueKey('pos_search_${store['id']}')),
        matching: find.byType(TextField),
      ),
      'rice',
    );
    final found = find.byKey(const ValueKey('item_search_result_0'));
    await until(found);
    await tester.tap(found);
    await settle();
    await tester.enterText(
      find.descendant(
        of: find.byType(QtyStepper),
        matching: find.byType(TextField),
      ),
      '1',
    );
    await settle();
    await tester.tap(find.text('Done').hitTestable().last);
    await settle();
    await tester.enterText(
      find.byKey(const Key('customer_search_field')),
      'Berari',
    );
    await settle();
    await tester.tap(find.text('Berari').hitTestable().last);
    await settle();
    await tester.tap(find.text('Next: payment').hitTestable().last);
    await settle();
    await tester.enterText(find.byKey(const Key('pos_cash')), '500');
    await settle();
    FocusManager.instance.primaryFocus?.unfocus();
    await settle();
    await tester.tap(find.text('Complete sale').hitTestable().last);
    await settle(30);
    calm('the sale');
    expect(await count('sales'), before + 1);
    final sale = (await db.query(
      'sales',
      orderBy: 'rowid DESC',
      limit: 1,
    )).single;
    expect(sale['total_minor_units'], 50000);
    expect(sale['amount_paid_minor_units'], 50000);

    // The backup of this phone brings the shop back on another one.
    final file = await DataExporter.exportToJson(
      db,
      requestingUserId: 'owner-1',
    );
    final other = await LocalDatabase.openAt('${dir.path}/other.db');
    await other.insert('users', {
      'id': 'new-owner',
      'username': 'newowner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
    await DataImporter.importFromJson(
      other,
      file,
      requestingUserId: 'new-owner',
    );
    for (final table in const [
      'sales',
      'sale_items',
      'products',
      'store_inventory',
      'bulk_orders',
      'bulk_order_payments',
      'direct_purchases',
      'cash_movements',
      'pos_customers',
    ]) {
      final sql = 'SELECT COUNT(*) FROM $table';
      expect(
        await other.rawQuery(sql),
        await db.rawQuery(sql),
        reason: '$table after bringing the backup back',
      );
    }
    expect(
      '${await SqfliteReportingRepository(other).getDashboardStats()}',
      '${await SqfliteReportingRepository(db).getDashboardStats()}',
    );
    await other.close();

    // Closed and opened again: everything is still there.
    await tester.pumpWidget(const SizedBox());
    await settle();
    await db.close();
    db = await LocalDatabase.openAt(path);
    expect(await count('sales'), before + 1);
    await open();

    // A robot presses at random. Pages of Android itself (print, camera,
    // files) would cover the app, so it leaves those alone.
    final random = Random(7);
    final outside = RegExp(
      'print|pdf|photo|camera|gallery|scan|upload|share|drive|file|backup|'
      'import|export|restore|logout|log out|web',
      caseSensitive: false,
    );
    final trail = <String>[];
    for (var i = 0; i < 500; i++) {
      if (i % 40 == 0) {
        final page = pages[(i ~/ 40) % pages.length];
        trail.add('go $page');
        await go(page);
      }
      final fields = find.byType(EditableText).hitTestable();
      if (random.nextInt(4) == 0 && fields.evaluate().isNotEmpty) {
        final text = ['1', '10', '0', '-5', 'rice', 'ሀለ', '99999999999'][random
            .nextInt(7)];
        trail.add('type $text');
        await tester.enterText(
          fields.at(random.nextInt(fields.evaluate().length)),
          text,
        );
      } else {
        final taps = <(String, Offset)>[];
        for (final e
            in find
                .byWidgetPredicate(
                  (w) =>
                      (w is InkWell && w.onTap != null) ||
                      (w is GestureDetector && w.onTap != null),
                )
                .hitTestable()
                .evaluate()) {
          final box = e.renderObject;
          if (box is! RenderBox || !box.hasSize || box.size.isEmpty) continue;
          final words = StringBuffer();
          void read(Element c) {
            final w = c.widget;
            if (w is Text) words.write('${w.data} ');
            if (w is Tooltip) words.write('${w.message} ');
            c.visitChildren(read);
          }

          read(e);
          e.visitAncestorElements((a) {
            final w = a.widget;
            if (w is Tooltip) words.write('${w.message} ');
            return w is! Tooltip && w is! Scaffold;
          });
          if (outside.hasMatch('$words')) continue;
          taps.add(('$words', box.localToGlobal(box.size.center(Offset.zero))));
        }
        if (taps.isEmpty) {
          trail.add('back');
          await tester.binding.handlePopRoute();
        } else {
          final (words, at) = taps[random.nextInt(taps.length)];
          trail.add(
            'tap ${words.length > 30 ? words.substring(0, 30) : words}',
          );
          await tester.tapAt(at);
        }
      }
      await settle(4);
      calm(trail.skip(max(0, trail.length - 8)).join(' > '));
    }

    expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    expect(
      (await db.rawQuery('PRAGMA integrity_check')).single.values.single,
      'ok',
    );
    expect(
      await db.query('store_inventory', where: 'on_hand_milliunits < 0'),
      isEmpty,
    );
    await tester.pumpWidget(const SizedBox());
    await settle();
    await db.close();
    await dir.delete(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
