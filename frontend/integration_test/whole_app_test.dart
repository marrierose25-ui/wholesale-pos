import 'dart:io';
import 'dart:math';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/feedback/tap_guard.dart';
import 'package:wholesale_pos_app/core/shell/typing_room.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/main.dart';

import '../test/core/sync/offline_week_test.dart' show playOfflineWeek;

/// The whole app on a real Android or Windows system: its own SQLite, keyboard,
/// fonts and screen. A shop with a week of work is opened, every page is visited, a sale
/// is made by hand, the shop is backed up and brought back, and then a robot
/// presses at random. On Android the screen is turned along the way. Any error
/// on the screen fails the test.
///
/// Run: flutter test integration_test/whole_app_test.dart -d DEVICE
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // The system's own file window stops the app until somebody closes it.
  if (Platform.isWindows) FileSelectorPlatform.instance = _NoFileWindow();

  testWidgets('a shop day', (tester) async {
    final support = await getApplicationSupportDirectory();
    final dir = await support.createTemp('whole_app');
    final path = '${dir.path}/shop.db';
    var db = await LocalDatabase.openAt(path);
    await playOfflineWeek(db, closeDay: false);
    await db.update('store_inventory', {'on_hand_milliunits': 1000000000});

    // Printed too: a run that stands still leaves nothing else behind.
    final trail = <String>[];
    void note(String step) {
      trail.add(step);
      debugPrint('STEP ${trail.length} $step');
    }

    Future<void> settle([int n = 10]) async {
      for (var i = 0; i < n; i++) {
        // Away from a real phone: its keyboard takes half of the screen.
        if (!Platform.isAndroid && !Platform.isWindows) {
          tester.view.viewInsets = FakeViewPadding(
            bottom: tester.testTextInput.isVisible
                ? tester.view.physicalSize.height * 0.5
                : 0,
          );
        }
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    String seen() =>
        '${[for (final e in find.byType(Text).hitTestable().evaluate()) (e.widget as Text).data]}';

    Future<void> until(Finder what) async {
      for (var i = 0; i < 100 && what.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(what, findsWidgets, reason: seen());
    }

    void calm(String after) {
      final error = tester.takeException();
      if (error == null) return;
      fail(
        'after $after: '
        '${error is FlutterError ? error.toStringDeep() : error}',
      );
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
          builder: (_, child) => TapGuard(child: TypingRoom(child: child)),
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

    // Portrait to landscape or back, as when somebody turns a phone. A window
    // on Windows has no such thing.
    Future<void> turn(String when) async {
      if (Platform.isWindows) return;
      final was = tester.view.physicalSize;
      if (Platform.isAndroid) {
        await SystemChrome.setPreferredOrientations([
          was.width < was.height
              ? DeviceOrientation.landscapeLeft
              : DeviceOrientation.portraitUp,
        ]);
        for (var i = 0; i < 100 && tester.view.physicalSize == was; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(tester.view.physicalSize, isNot(was), reason: 'the turn');
      } else {
        tester.view.physicalSize = was.flipped;
      }
      await settle();
      calm('turning the screen $when');
    }

    final more = find.byKey(const ValueKey('phone_menu')).hitTestable();
    final sidebar = find.text('Wholesale POS').hitTestable();
    // The ☰ menu has the app's name on it too, and is not a sidebar.
    bool atHome() =>
        find.byType(Drawer).evaluate().isEmpty &&
        (more.evaluate().isNotEmpty || sidebar.evaluate().isNotEmpty);
    Future<void> home() async {
      // A closed window gives the keyboard back to the field behind it.
      Future<void> hideKeyboard() async {
        FocusManager.instance.primaryFocus?.unfocus();
        await settle();
      }

      for (var i = 0; ; i++) {
        await hideKeyboard();
        // For a moment after a card opens or closes nothing can be pressed.
        while (TapGuard.blocked) {
          await tester.pump(const Duration(milliseconds: 60));
        }
        if (atHome() || i == 8) break;
        await tester.binding.handlePopRoute();
        await settle();
        // A half-made form asks first.
        final leave = find.textContaining(RegExp('^(Leave|Discard)'));
        if (leave.hitTestable().evaluate().isNotEmpty) {
          await tester.tap(leave.hitTestable().last);
          await settle();
        }
      }
      expect(
        atHome(),
        isTrue,
        reason:
            'the way back to the main pages from: '
            '${seen()}'
            ' (window ${tester.view.physicalSize}, '
            '${WidgetsBinding.instance.lifecycleState}, '
            'presses blocked: ${TapGuard.blocked})'
            ' after ${trail.skip(max(0, trail.length - 12)).join(' > ')}',
      );
    }

    Future<void> go(String page) async {
      await home();
      var tab = find.text(page).hitTestable();
      if (sidebar.evaluate().isNotEmpty) {
        // The sidebar scrolls on a phone held sideways.
        final item = find.descendant(
          of: find.byType(ListView).first,
          matching: find.text(page),
        );
        final list = find.descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        );
        tester.state<ScrollableState>(list.first).position.jumpTo(0);
        await settle(3);
        await tester.scrollUntilVisible(item, 40, scrollable: list.first);
        await settle(3);
        expect(item.hitTestable(), findsOneWidget, reason: '$page: ${seen()}');
        await tester.tap(item.hitTestable());
        await settle(20);
        calm(page);
        return;
      }
      if (tab.evaluate().isEmpty) {
        await tester.tap(more.last);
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
      note('page $page');
      await turn('on $page');
      await turn('back on $page');
      // With the keyboard open there is much less room.
      final fields = find.byType(EditableText).hitTestable();
      if (fields.evaluate().isEmpty) continue;
      await tester.showKeyboard(fields.first);
      await settle();
      calm('$page, keyboard');
      await turn('on $page with the keyboard');
      await turn('back on $page with the keyboard');
    }

    // A sale by hand.
    Future<int> count(String table) async => Sqflite.firstIntValue(
      await db.rawQuery('SELECT COUNT(*) FROM $table'),
    )!;
    final before = await count('sales');
    final store = (await db.rawQuery(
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
    final quantity = find
        .descendant(
          of: find.byWidgetPredicate(
            (w) => w is QtyStepper || w is KitTextField && w.hint == '0',
          ),
          matching: find.byType(TextField),
        )
        .first;
    await until(quantity);
    await tester.enterText(quantity, '1');
    await settle();
    // A phone asks for the quantity in a sheet, a wide screen in the row.
    final done = find.text('Done').hitTestable();
    if (done.evaluate().isNotEmpty) await tester.tap(done.last);
    await settle();
    await turn('in the middle of a sale');
    await tester.enterText(
      find.byKey(const Key('customer_search_field')),
      'Berari',
    );
    await settle();
    await tester.tap(find.text('Berari').hitTestable().last);
    await settle();
    await turn('back in the middle of a sale');
    await tester.tap(find.text('Next: payment').hitTestable().last);
    await settle();
    await tester.enterText(find.byKey(const Key('pos_cash')), '500');
    await settle();
    FocusManager.instance.primaryFocus?.unfocus();
    await settle();
    await turn('with the money typed');
    await turn('back with the money typed');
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

    note('closed and opened');
    // Closed and opened again: everything is still there.
    await tester.pumpWidget(const SizedBox());
    await settle();
    await db.close();
    db = await LocalDatabase.openAt(path);
    expect(await count('sales'), before + 1);
    await open();

    // A robot presses at random. Pages of Android itself (print, camera,
    // files) would cover the app, so it leaves those alone. So would "API
    // Demos" and "Assist", which Android 7's emulator adds to the copy menu.
    final random = Random(const int.fromEnvironment('SEED', defaultValue: 7));
    final outside = RegExp(
      'print|pdf|photo|camera|gallery|scan|upload|share|drive|file|backup|'
      'import|export|restore|logout|log out|web|api demos|assist',
      caseSensitive: false,
    );
    for (var i = 0; i < 500; i++) {
      if (i % 40 == 0) {
        final page = pages[(i ~/ 40) % pages.length];
        note('go $page');
        await go(page);
      }
      if (i % 25 == 24) {
        note('turn');
        await turn(trail.skip(max(0, trail.length - 8)).join(' > '));
      }
      final fields = find.byType(EditableText).hitTestable();
      if (random.nextInt(4) == 0 && fields.evaluate().isNotEmpty) {
        final text = [
          '1',
          '10',
          '0',
          '-5',
          'rice',
          'ሀለ',
          '99999999999',
        ][random.nextInt(7)];
        note('type $text');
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
          note('back');
          await tester.binding.handlePopRoute();
        } else {
          final (words, at) = taps[random.nextInt(taps.length)];
          note('tap ${words.length > 30 ? words.substring(0, 30) : words}');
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
    if (Platform.isAndroid) await SystemChrome.setPreferredOrientations([]);
    await tester.pumpWidget(const SizedBox());
    await settle();
    await db.close();
    await dir.delete(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 15)));
}

/// Every file window is closed again without a choice.
class _NoFileWindow extends FileSelectorPlatform {
  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async {
    debugPrint('STEP file window');
    return null;
  }

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) async {
    debugPrint('STEP save window');
    return null;
  }
}
