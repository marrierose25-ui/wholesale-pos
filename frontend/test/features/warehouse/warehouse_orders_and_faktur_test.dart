import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' show BulkOrderRepository, DateRange;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_history_screen.dart';

class _RefusedBulk implements BulkOrderRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw Exception('Permission denied.');
}

void main() {
  late Database db;
  late SqfliteBulkOrderRepository bulk;
  late SqflitePicklistRepository lists;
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
    lists = SqflitePicklistRepository(db);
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
            productNameSnapshot: 'Cement',
            unitLabel: 'bag',
            quantityMilliunits: 15000,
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
    await lists.createPicklist(
      Picklist(
        id: 'pick',
        customerName: 'Abdi',
        status: Picklist.statusPending,
        createdBy: 'owner',
        createdAt: now,
        updatedAt: now,
      ),
      [
        PicklistItem(
          id: 'item',
          picklistId: 'pick',
          productName: 'Sugar',
          requestedQty: 5,
          takenQty: 0,
          updatedAt: now,
        ),
      ],
    );
  });
  tearDown(() async => db.close());

  testWidgets('Orders and Faktur are separate and pickup removes the faktur', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      Future<void> frames([int n = 15]) async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump(const Duration(milliseconds: 30));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: WarehouseScreen(
            repository: lists,
            bulkOrders: bulk,
            currentUser: owner,
          ),
        ),
      );
      await frames();
      expect(find.text('Abdi'), findsOneWidget);
      expect(find.text('Almaz'), findsNothing);
      await tester.tap(find.textContaining('Faktur').first);
      await frames(3);
      await tester.tap(find.text('Jigjiga'));
      await frames();
      expect(find.text('Almaz'), findsOneWidget);
      expect(find.text('Abdi'), findsNothing);
      await tester.tap(find.text('Almaz'));
      await frames();
      await tester.tap(find.text('Send to ቀሪ እቃ'));
      await frames(4);
      await tester.tap(find.text('Send to ቀሪ እቃ').last);
      await frames(80);
      expect(
        await db.query('bulk_order_takes', where: "kind = 'LATER'"),
        hasLength(1),
      );
      await tester.pump(const Duration(seconds: 2));
      await frames();
      if (find.text('Sent to ቀሪ እቃ').evaluate().isNotEmpty) {
        await tester.tap(find.text('Sent to ቀሪ እቃ'));
        await frames();
      }
      await tester.tap(find.byTooltip('Back'));
      await frames(40);
      expect(find.text('Almaz'), findsNothing);
      expect(find.text('No fakturs to give'), findsOneWidget);
    });
  });

  testWidgets(
    'Cancelled lines are hidden and pickup takes stay out of warehouse history',
    (tester) async {
      await tester.runAsync(() async {
      for (final id in ['second', 'third']) {
        await db.insert('products', {
          'id': id,
          'name': id,
          'code': id,
          'unit': 'bag',
          'selling_price_minor_units': 5000,
          'avg_cost_mm': 1000,
          'is_active': 1,
          'created_at': stamp,
          'updated_at': stamp,
        });
        await db.insert('store_inventory', {
          'id': 'stock-$id',
          'store_id': 'store',
          'product_id': id,
          'on_hand_milliunits': 500000,
          'created_at': stamp,
          'updated_at': stamp,
        });
      }
      await bulk.cancelLines(orderId: 'order', userId: 'owner');
      await bulk.save(
        order: BulkOrder(
          id: 'three',
          customerId: 'customer',
          storeId: 'store',
          createdBy: 'owner',
          createdAt: now,
          updatedAt: now,
          lines: [
            for (final (index, id) in ['product', 'second', 'third'].indexed)
              BulkOrderLine(
                id: 'line-$id',
                orderId: 'three',
                lineNo: index + 1,
                productId: id,
                productNameSnapshot: id,
                unitLabel: 'bag',
                quantityMilliunits: 15000,
                listPriceMinorUnits: 5000,
                unitPriceMinorUnits: 5000,
                createdAt: now,
                updatedAt: now,
              ),
          ],
        ),
        userId: 'owner',
      );
      await bulk.release('three', userId: 'owner');
      await bulk.cancelLines(
        orderId: 'three',
        userId: 'owner',
        quantitiesMilliunits: {'line-third': 15000},
      );
      await bulk.take(
        lineId: 'line-second',
        quantityMilliunits: 15000,
        userId: 'owner',
      );
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
        Future<void> frames() async {
          for (var i = 0; i < 20; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 30));
            await tester.pump(const Duration(milliseconds: 30));
          }
        }

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: WarehouseScreen(
              repository: lists,
              bulkOrders: bulk,
              currentUser: owner,
            ),
          ),
        );
        await frames();
        await tester.tap(find.textContaining('Faktur').first);
        await frames();
        await tester.tap(find.text('Jigjiga'));
        await frames();
        expect(find.textContaining('product 15 bag'), findsOneWidget);
        expect(find.textContaining('second 15 bag'), findsOneWidget);
        expect(find.textContaining('third 15 bag'), findsNothing);
        expect(find.text('1 item left'), findsOneWidget);
        final number = (await bulk.get('three')).numberLabel;
        await tester.tap(find.text('Almaz'));
        await frames();
        expect(find.textContaining('$number · Almaz'), findsOneWidget);
        expect(find.text('1 of 2'), findsOneWidget);
        final source = WarehouseHistorySource(lists, bulkOrders: bulk);
        var entries = (await source.load(DateRange.today()))
            .where((e) => e.filterKeys.contains('faktur'))
            .toList();
        expect(entries, hasLength(1));
        expect(entries.single.lines.single.label, 'second');
        expect(entries.single.lines.single.qtyText, '15 bag');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await bulk.leaveForPickup(
          orderId: 'three',
          lineIds: ['line-product'],
          userId: 'owner',
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        await bulk.take(
          lineId: 'line-product',
          quantityMilliunits: 15000,
          userId: 'owner',
        );
        entries = (await source.load(DateRange.today()))
            .where((e) => e.filterKeys.contains('faktur'))
            .toList();
        expect(entries, hasLength(1));
        expect(entries.single.lines.single.label, 'second');
      });
    },
  );

  testWidgets('history opens for a worker who may not read fakturs', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      Future<void> frames([int n = 15]) async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump(const Duration(milliseconds: 30));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: WarehouseScreen(
            repository: lists,
            bulkOrders: _RefusedBulk(),
            currentUser: User(
              id: 'filler',
              username: 'filler',
              passwordHash: 'x',
              salt: 'x',
              role: 'CASHIER',
              permissions: const ['warehouse_fill'],
            ),
          ),
        ),
      );
      await frames();
      await tester.tap(find.byTooltip('Warehouse options'));
      await frames();
      await tester.tap(find.text('Warehouse history'));
      await frames(40); // past the page transition, so only history is on stage
      expect(find.text('Warehouse history'), findsOneWidget);
      expect(find.text('Abdi'), findsOneWidget);
      expect(find.text('Faktur'), findsNothing);
      expect(find.textContaining('denied'), findsNothing);
    });
  });

  testWidgets('the owner undoes 2 of 6 given on a faktur line', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      Future<void> frames([int n = 20]) async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump(const Duration(milliseconds: 30));
        }
      }

      Future<void> tapOn(Finder f) async {
        await tester.tap(f);
        await frames();
      }

      await bulk.cancelLines(orderId: 'order', userId: 'owner');
      await bulk.save(
        order: BulkOrder(
          id: 'ten',
          customerId: 'customer',
          storeId: 'store',
          createdBy: 'owner',
          createdAt: now,
          updatedAt: now,
          lines: [
            BulkOrderLine(
              id: 'line-ten',
              orderId: 'ten',
              lineNo: 1,
              productId: 'product',
              productNameSnapshot: 'Cement',
              unitLabel: 'bag',
              quantityMilliunits: 10000,
              listPriceMinorUnits: 5000,
              unitPriceMinorUnits: 5000,
              workersPriceMinorUnits: 100,
              createdAt: now,
              updatedAt: now,
            ),
          ],
        ),
        userId: 'owner',
      );
      await bulk.release('ten', userId: 'owner');
      await bulk.take(
        lineId: 'line-ten',
        quantityMilliunits: 6000,
        userId: 'owner',
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: WarehouseScreen(
            repository: lists,
            bulkOrders: bulk,
            currentUser: owner,
          ),
        ),
      );
      await frames();
      await tapOn(find.textContaining('Faktur').first);
      await tapOn(find.text('Jigjiga'));
      await tapOn(find.text('Almaz'));
      // The line's menu is there on a computer and on a phone.
      for (final width in [1400.0, 400.0]) {
        tester.view.physicalSize = Size(width, 900);
        await frames();
        await tapOn(
          find.byWidgetPredicate(
            (w) => w is MoreMenu && w.tooltip != 'Faktur options',
          ),
        );
        expect(find.text('Undo give'), findsOneWidget, reason: '$width');
        if (width == 1400) {
          await tester.tapAt(const Offset(5, 895));
          await frames();
        }
      }
      await tapOn(find.text('Undo give'));
      await tester.enterText(find.byKey(const Key('take_qty_field')), '2');
      await frames();
      await tapOn(find.byKey(const Key('take_confirm')));
      expect(find.text('Undo giving 2 bag of Cement?'), findsOneWidget);
      await tapOn(find.text('Undo give').last);
      await frames(80);
      final order = await bulk.get('ten');
      expect(BulkOrderMath.taken(order.lines.single, order.takes), 4000);
      final pay = await db.rawQuery(
        "SELECT SUM(amount_minor_units) AS s FROM workers_pay_entries",
      );
      expect(pay.single['s'], 400);

      // In history there is nothing to press.
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          theme: AppTheme.dark(),
          home: WarehouseHistoryScreen(
            repository: lists,
            bulkOrders: bulk,
            currentUser: owner,
          ),
        ),
      );
      await frames(40);
      await tapOn(find.textContaining('Today'));
      await tapOn(find.textContaining('Almaz').first);
      expect(find.text('Undo give'), findsNothing);
      expect(find.byType(MoreMenu), findsNothing);
    });
  });
}
