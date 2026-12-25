import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' show BulkOrderRepository, DateRange;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_history_screen.dart';

class _RefusedBulk implements BulkOrderRepository {
  int calls = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls++;
    throw Exception('Permission denied.');
  }
}

void main() {
  late Database db;
  late SqfliteBulkOrderRepository bulk;
  late SqflitePickupRepository pickups;
  final now = DateTime.now();
  final stamp = now.toIso8601String();
  final owner = User(
    id: 'owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'x',
    role: 'OWNER',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    bulk = SqfliteBulkOrderRepository(db);
    pickups = SqflitePickupRepository(db);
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
      'avg_cost_mm': 1000,
      'is_active': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('store_inventory', {
      'id': 'stock',
      'store_id': 'store',
      'product_id': 'product',
      'on_hand_milliunits': 500000,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('pos_customers', {
      'id': 'customer',
      'name': 'Almaz',
      'created_at': stamp,
      'updated_at': stamp,
    });
    final city = await bulk.saveCity(name: 'Jigjiga', userId: 'owner');
    await bulk.addBulkCustomer('customer', cityId: city.id, userId: 'owner');
    await bulk.save(
      order: BulkOrder(
        id: 'order',
        customerId: 'customer',
        storeId: 'store',
        createdBy: 'owner',
        createdAt: now,
        updatedAt: now,
        lines: [
          BulkOrderLine(
            id: 'line',
            orderId: 'order',
            lineNo: 1,
            productId: 'product',
            productNameSnapshot: 'Duket',
            unitLabel: 'bag',
            quantityMilliunits: 50000,
            listPriceMinorUnits: 5000,
            unitPriceMinorUnits: 5000,
            createdAt: now,
            updatedAt: now,
          ),
        ],
      ),
      userId: 'owner',
    );
    await bulk.release('order', userId: 'owner');
    await bulk.take(lineId: 'line', quantityMilliunits: 30000, userId: 'owner');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await bulk.leaveForPickup(orderId: 'order', userId: 'owner');
  });
  tearDown(() async => db.close());
  testWidgets('Faktur pickup separates warehouse and hand-over quantities', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      Future<void> frames([int n = 20]) async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump(const Duration(milliseconds: 30));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: PickupsScreen(
            repository: pickups,
            bulkOrders: bulk,
            currentUser: owner,
          ),
        ),
      );
      await frames();
      expect(find.text('Almaz'), findsNothing);
      await tester.tap(find.text('Faktur').first);
      await frames();
      await tester.tap(find.text('Jigjiga')); // Round 6: D7
      await frames();
      expect(find.text('Almaz'), findsOneWidget);
      expect(find.textContaining('1 item left'), findsOneWidget);
      await tester.tap(find.text('Almaz'));
      await frames();
      // Round 6: D3 — the faktur ቀሪ እቃ page has no history card.
      expect(find.textContaining('Given by warehouse'), findsNothing);
      await tester.tap(find.text('All'));
      await frames(3);
      await tester.tap(find.text('Hand over'));
      await frames();
      expect(
        await db.query('bulk_order_takes', where: "kind = 'TAKE'"),
        hasLength(2),
      );
      if (find.text('Handed over').evaluate().isNotEmpty) {
        await tester.tapAt(const Offset(10, 100));
      }
      await frames(40);
      final history = PickupHistorySource(pickups, bulkOrders: bulk);
      final entries = (await history.load(DateRange.today()))
          .where((e) => e.filterKeys.contains('faktur'))
          .toList();
      expect(entries, hasLength(1));
      expect(entries.single.lines.single.qtyText, '20 bag');
      final warehouse = WarehouseHistorySource(
        SqflitePicklistRepository(db),
        bulkOrders: bulk,
      );
      final gives = (await warehouse.load(DateRange.today()))
          .where((e) => e.filterKeys.contains('faktur'))
          .toList();
      expect(gives, hasLength(1));
      expect(gives.single.lines.single.qtyText, '30 bag');
      expect((await bulk.get('order')).hasPickupLeft, isFalse);
      expect(find.text('Almaz'), findsNothing);
      expect(find.text('No fakturs waiting to collect'), findsOneWidget);
    });
  });

  Future<void> frames(WidgetTester tester, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  Future<void> open(
    WidgetTester tester, {
    required User user,
    required BulkOrderRepository bulkOrders,
  }) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: PickupsScreen(
          repository: pickups,
          bulkOrders: bulkOrders,
          currentUser: user,
        ),
      ),
    );
    await frames(tester);
  }

  User worker(List<String> permissions) => User(
    id: 'worker-id',
    username: 'Hodan',
    passwordHash: 'x',
    salt: 'x',
    role: 'CASHIER',
    permissions: permissions,
  );

  BulkOrderLine line(String id, int no, String name, int qty) => BulkOrderLine(
    id: id,
    orderId: 'order2',
    lineNo: no,
    productId: 'product',
    productNameSnapshot: name,
    unitLabel: 'bag',
    quantityMilliunits: qty,
    listPriceMinorUnits: 5000,
    unitPriceMinorUnits: 5000,
    createdAt: now,
    updatedAt: now,
  );

  testWidgets('detail shows only lines left for pickup, partial hand-over and '
      'the worker name', (tester) async {
    await tester.runAsync(() async {
      await db.insert('users', {
        'id': 'worker-id',
        'username': 'Hodan',
        'password_hash': 'x',
        'salt': 'x',
        'role': 'CASHIER',
        'permissions': '["bulk_orders_take"]',
        'created_at': stamp,
      });
      await db.insert('pos_customers', {
        'id': 'customer2',
        'name': 'Bekele',
        'created_at': stamp,
        'updated_at': stamp,
      });
      final city = (await bulk.listCities()).first;
      await bulk.addBulkCustomer(
        'customer2',
        cityId: city.id,
        userId: 'owner',
      );
      await bulk.save(
        order: BulkOrder(
          id: 'order2',
          customerId: 'customer2',
          storeId: 'store',
          createdBy: 'owner',
          createdAt: now,
          updatedAt: now,
          lines: [
            line('given', 1, 'Sugar', 10000),
            line('left', 2, 'Rice', 20000),
          ],
        ),
        userId: 'owner',
      );
      await bulk.release('order2', userId: 'owner');
      await bulk.take(
        lineId: 'given',
        quantityMilliunits: 10000,
        userId: 'worker-id',
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await bulk.leaveForPickup(orderId: 'order2', userId: 'owner');

      await open(
        tester,
        user: worker(const ['pickups', 'bulk_orders_take']),
        bulkOrders: bulk,
      );
      await tester.tap(find.text('Faktur').first);
      await frames(tester);
      await tester.tap(find.text('Jigjiga')); // Round 6: D7
      await frames(tester);
      await tester.tap(find.text('Bekele'));
      await frames(tester);
      // No phone on this customer: the header is the city alone.
      expect(find.text('Jigjiga'), findsOneWidget);
      expect(find.text('Rice'), findsOneWidget);
      expect(find.text('Sugar'), findsNothing);
      // Round 6: D3 — no history card on the faktur ቀሪ እቃ page.
      expect(find.textContaining('Given by warehouse'), findsNothing);
      expect(find.textContaining('worker-id'), findsNothing);

      await tester.enterText(find.byType(TextField).last, '5');
      await frames(tester, 3);
      await tester.tap(find.text('Hand over'));
      await frames(tester);
      if (find.text('Handed over').evaluate().isNotEmpty) {
        await tester.tapAt(const Offset(10, 100));
      }
      for (var i = 0; i < 10 && find.text('15 bag').evaluate().isEmpty; i++) {
        await frames(tester, 20);
      }
      expect(find.text('15 bag'), findsOneWidget);
      // Round 6: D3 — history card stays off the faktur ቀሪ እቃ page.
      expect(find.textContaining('Handed over: Rice'), findsNothing);
      final texts = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .where((t) => t.startsWith('● '))
          .toList();
      expect(texts, isEmpty);
    });
  });

  // Round 6: M14 'pickups' covers everything on ቀሪ እቃ, fakturs included.
  testWidgets('a user with only pickups also gets the fakturs', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final refused = _RefusedBulk();
      await open(
        tester,
        user: worker(const ['pickups']),
        bulkOrders: refused,
      );
      expect(find.text('Orders'), findsOneWidget); // Round 6: D4
      expect(find.text('Faktur'), findsOneWidget);
      expect(find.text('No customers waiting to collect'), findsOneWidget);
      expect(find.textContaining('denied'), findsNothing);
      expect(refused.calls, greaterThan(0));
    });
  });

  testWidgets('a faktur failure stays under the Faktur pill', (tester) async {
    await tester.runAsync(() async {
      await open(tester, user: owner, bulkOrders: _RefusedBulk());
      expect(find.text('No customers waiting to collect'), findsOneWidget);
      expect(find.textContaining('denied'), findsNothing);
      await tester.tap(find.text('Faktur').first);
      await frames(tester, 3);
      expect(find.textContaining('denied'), findsOneWidget);
    });
  });
}
