import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';

void main() {
  final now = DateTime(2026, 12, 23, 10);
  final stamp = now.toIso8601String();
  final owner = User(
    id: 'owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'x',
    role: 'OWNER',
  );

  Future<void> frames(WidgetTester tester, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  /// Like pumpAndSettle, but gives the database real time to answer.
  Future<void> settle(WidgetTester tester) async {
    final end = DateTime.now().add(const Duration(seconds: 20));
    // Quiet for 10 frames: nothing moves while a save is still on its way.
    for (var quiet = 0; quiet < 10;) {
      await frames(tester, 1);
      quiet = tester.binding.hasScheduledFrame ? 0 : quiet + 1;
      expect(DateTime.now().isBefore(end), isTrue, reason: 'never settled');
    }
  }

  Future<({Database db, SqfliteBulkOrderRepository bulk, SqflitePicklistRepository lists})>
      seed({bool withNoCity = false}) async {
    final db = await LocalDatabase.openInMemory();
    final bulk = SqfliteBulkOrderRepository(db);
    final lists = SqflitePicklistRepository(db);
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'permissions': '[]',
      'created_at': stamp,
    });
    await db.insert('stores', {
      'id': 'store',
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('products', {
      'id': 'product',
      'name': 'Cement',
      'code': 'CEM',
      'unit': 'bag',
      'selling_price_minor_units': 5000,
      'avg_cost_mm': 1000000,
      'is_active': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('store_inventory', {
      'id': 'stock',
      'store_id': 'store',
      'product_id': 'product',
      'on_hand_milliunits': 9000000,
      'created_at': stamp,
      'updated_at': stamp,
    });
    final adama = await bulk.saveCity(name: 'Adama', userId: 'owner');
    final hawassa = await bulk.saveCity(name: 'Hawassa', userId: 'owner');
    await bulk.saveCity(name: 'Goba', userId: 'owner');
    final customers = <String, String>{
      'ad1': 'Adama One',
      'ad2': 'Adama Two',
      'hw1': 'Hawassa One',
    };
    for (final e in customers.entries) {
      await db.insert('pos_customers', {
        'id': e.key,
        'name': e.value,
        'created_at': stamp,
        'updated_at': stamp,
      });
    }
    await bulk.addBulkCustomer('ad1', cityId: adama.id, userId: 'owner');
    await bulk.addBulkCustomer('ad2', cityId: adama.id, userId: 'owner');
    await bulk.addBulkCustomer('hw1', cityId: hawassa.id, userId: 'owner');
    // Customer without a city.
    await db.insert('pos_customers', {
      'id': 'nc1',
      'name': 'No City Customer',
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('bulk_customers', {
      'id': 'bc:nc1',
      'customer_id': 'nc1',
      'city_id': null,
      'added_by': 'owner',
      'created_at': stamp,
      'updated_at': stamp,
      'deleted_at': null,
    });

    Future<void> order(
      String id,
      String customer, {
      bool release = true,
      bool leave = false,
    }) async {
      await bulk.save(
        order: BulkOrder(
          id: id,
          customerId: customer,
          storeId: 'store',
          createdBy: 'owner',
          createdAt: now,
          updatedAt: now,
          lines: [
            BulkOrderLine(
              id: 'line-$id',
              orderId: id,
              lineNo: 1,
              productId: 'product',
              productNameSnapshot: 'Cement',
              unitLabel: 'bag',
              quantityMilliunits: 10000,
              listPriceMinorUnits: 5000,
              unitPriceMinorUnits: 5000,
              createdAt: now,
              updatedAt: now,
            ),
          ],
        ),
        userId: 'owner',
      );
      if (release) await bulk.release(id, userId: 'owner');
      if (leave) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await bulk.leaveForPickup(orderId: id, userId: 'owner');
      }
    }

    // Orders option (released, something still to give).
    await order('o-ad1', 'ad1');
    await order('o-ad2', 'ad2');
    await order('o-hw1', 'hw1');
    if (withNoCity) await order('o-nc1', 'nc1');
    // ቀሪ እቃ option (released, left for pickup).
    await order('p-ad1', 'ad1', leave: true);
    await order('p-ad2', 'ad2', leave: true);
    await order('p-hw1', 'hw1', leave: true);
    if (withNoCity) await order('p-nc1', 'nc1', leave: true);
    // Unreleased: counts nowhere.
    await order('u-ad1', 'ad1', release: false);
    return (db: db, bulk: bulk, lists: lists);
  }

  String? cityCount(WidgetTester tester, String city) {
    final tile = find.ancestor(
      of: find.text(city),
      matching: find.byType(ListTile),
    );
    if (tile.evaluate().isEmpty) return null;
    final chip = find.descendant(of: tile, matching: find.byType(StatusChip));
    if (chip.evaluate().isEmpty) return null;
    return tester.widget<StatusChip>(chip.first).text;
  }

  Future<void> tapText(WidgetTester tester, String text) async {
    final finder = find.text(text).last;
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> expectCityList(WidgetTester tester) async {
    expect(cityCount(tester, 'Adama'), '2');
    expect(cityCount(tester, 'Hawassa'), '1');
    expect(cityCount(tester, 'Goba'), isNull);
    expect(cityCount(tester, 'No city'), isNull);
    expect(
      find.descendant(of: find.byType(AppSegmented), matching: find.text('3')),
      findsNWidgets(2),
    );
    expect(find.text('Adama One'), findsNothing);
    expect(find.text('Hawassa One'), findsNothing);
  }

  Future<void> pumpScreen(
    WidgetTester tester,
    ({Database db, SqfliteBulkOrderRepository bulk, SqflitePicklistRepository lists}) data,
    Size size, {
    bool salesman = false,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: WarehouseScreen(
          repository: data.lists,
          bulkOrders: data.bulk,
          salesman: salesman ? SqfliteSalesmanRepository(data.db) : null,
          pickupRepository: SqflitePickupRepository(data.db),
          currentUser: owner,
        ),
      ),
    );
    await frames(tester);
  }

  Future<void> runOrders(WidgetTester tester, Size size) async {
    final data = await seed();
    try {
      await pumpScreen(tester, data, size);
      await tapText(tester, 'Faktur');
      await frames(tester);
      await expectCityList(tester);

      // Search from the city list finds the Hawassa faktur.
      await tester.enterText(find.byType(TextField).first, 'Hawassa');
      await frames(tester, 3);
      expect(find.text('Hawassa One'), findsOneWidget);
      expect(find.text('Adama One'), findsNothing);
      await tester.enterText(find.byType(TextField).first, '');
      await frames(tester, 3);

      await tapText(tester, 'Adama');
      await frames(tester);
      expect(find.text('‹ Adama'), findsOneWidget);
      expect(find.text('Adama One'), findsOneWidget);
      expect(find.text('Adama Two'), findsOneWidget);
      expect(find.text('Hawassa One'), findsNothing);

      // Back from Adama returns to the cities.
      await tapText(tester, '‹ Adama');
      await frames(tester, 3);
      expect(cityCount(tester, 'Adama'), '2');

      // Give one fully -> Adama 1.
      await tapText(tester, 'Adama');
      await frames(tester);
      await tapText(tester, 'Adama One');
      await frames(tester);
      await tester.tap(find.byTooltip('Faktur options'));
      await settle(tester);
      await tapText(tester, 'Give all');
      await settle(tester);
      await tapText(tester, 'Give all');
      await frames(tester, 50);
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);
      await frames(tester, 20);
      await tester.tap(find.byTooltip('Back'));
      await frames(tester, 30);
      expect(find.text('Adama Two'), findsOneWidget);
      expect(find.text('Adama One'), findsNothing);
      await tapText(tester, '‹ Adama');
      await frames(tester, 3);
      expect(cityCount(tester, 'Adama'), '1');

      // Give the last -> back on the cities without Adama.
      await tapText(tester, 'Adama');
      await frames(tester);
      await tapText(tester, 'Adama Two');
      await frames(tester);
      await tester.tap(find.byTooltip('Faktur options'));
      await settle(tester);
      await tapText(tester, 'Give all');
      await settle(tester);
      await tapText(tester, 'Give all');
      await frames(tester, 50);
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);
      await frames(tester, 20);
      await tester.tap(find.byTooltip('Back'));
      await frames(tester, 30);
      expect(cityCount(tester, 'Adama'), isNull);
      expect(cityCount(tester, 'Hawassa'), '1');
      expect(tester.takeException(), isNull);
    } finally {
      await data.db.close();
    }
  }

  Future<void> runPickups(WidgetTester tester, Size size) async {
    final data = await seed();
    try {
      await pumpScreen(tester, data, size);
      await tapText(tester, 'ቀሪ እቃ');
      await frames(tester);
      // One list with every faktur, and the switch stays above it.
      expect(find.byType(AppSegmented), findsOneWidget);
      for (final name in ['Adama One', 'Adama Two', 'Hawassa One']) {
        expect(find.text(name), findsOneWidget, reason: name);
      }

      await tester.enterText(find.byType(TextField).first, 'Hawassa');
      await frames(tester, 3);
      expect(find.text('Hawassa One'), findsOneWidget);
      expect(find.text('Adama One'), findsNothing);
      await tester.enterText(find.byType(TextField).first, '');
      await frames(tester, 3);

      // Give one fully: only that one leaves.
      await tapText(tester, 'Adama One');
      await frames(tester);
      await tapText(tester, 'All');
      await frames(tester, 3);
      await tapText(tester, 'Hand over');
      await frames(tester, 50);
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);
      await frames(tester, 25);
      expect(find.text('Adama One'), findsNothing);
      expect(find.text('Adama Two'), findsOneWidget);
      expect(find.text('Hawassa One'), findsOneWidget);

      // The other lists are one tap away. The cards say Faktur too.
      await tester.tap(
        find.descendant(
          of: find.byType(AppSegmented),
          matching: find.text('Faktur'),
        ),
      );
      await frames(tester);
      expect(cityCount(tester, 'Adama'), '2');
      expect(tester.takeException(), isNull);
    } finally {
      await data.db.close();
    }
  }


  Future<void> runNoCity(WidgetTester tester) async {
    final data = await seed(withNoCity: true);
    try {
      await pumpScreen(tester, data, const Size(1280, 1000));
      await tapText(tester, 'Faktur');
      await frames(tester);
      expect(cityCount(tester, 'Adama'), '2');
      expect(cityCount(tester, 'Hawassa'), '1');
      expect(cityCount(tester, 'No city'), '1');
      expect(
        find.descendant(of: find.byType(AppSegmented), matching: find.text('4')),
        findsNWidgets(2),
      );
      await tapText(tester, 'No city');
      await frames(tester);
      expect(find.text('No City Customer'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await data.db.close();
    }
  }

  testWidgets('customer without a city sits under No city (Orders)', (
    tester,
  ) async {
    await tester.runAsync(() => runNoCity(tester));
  });

  testWidgets('the four lists are one switch, all in sight on a small phone', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final data = await seed();
      try {
        await pumpScreen(tester, data, const Size(320, 640), salesman: true);
        final bar = find.byType(AppSegmented);
        for (final name in ['Orders', 'Faktur', 'Salesman', 'ቀሪ እቃ']) {
          final at = tester.getRect(
            find.descendant(of: bar, matching: find.text(name)),
          );
          expect(at.left, greaterThanOrEqualTo(12), reason: name);
          expect(at.right, lessThanOrEqualTo(308), reason: name);
        }
        await tapText(tester, 'ቀሪ እቃ');
        await frames(tester);
        expect(tester.widget<AppSegmented>(bar).selectedIndex, 3);
        // The name and its count are white on the blue.
        for (final text in ['ቀሪ እቃ', '3']) {
          final shown = find.descendant(of: bar, matching: find.text(text));
          expect(tester.widget<Text>(shown.last).style!.color, Colors.white);
        }
        expect(find.text('Adama One'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await data.db.close();
      }
    });
  });

  for (final size in const [Size(1280, 1000), Size(400, 900)]) {
    final label = '${size.width.toInt()}px';
    testWidgets('Orders option city counts and back at $label', (
      tester,
    ) async {
      await tester.runAsync(() => runOrders(tester, size));
    });
    testWidgets('ቀሪ እቃ is one list at $label', (
      tester,
    ) async {
      await tester.runAsync(() => runPickups(tester, size));
    });
  }
}
