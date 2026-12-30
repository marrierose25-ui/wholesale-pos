import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' show BulkOrderRepository, DateRange;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';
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
      expect(find.text('Almaz'), findsOneWidget);
      expect(find.text('1 item waiting'), findsOneWidget);
      await tester.tap(find.text('Almaz'));
      await frames();
      // 20 of 50 bags are left, and the price is of those 20.
      expect(find.text('Sold price'), findsOneWidget);
      expect(find.text('20 bag'), findsOneWidget);
      expect(find.text('1,000'), findsWidgets);
      expect(find.text('Bought'), findsOneWidget);
      expect(find.text('50 bag'), findsOneWidget);
      expect(find.text('Given'), findsOneWidget);
      expect(find.text('30 bag'), findsOneWidget);
      // The faktur ቀሪ እቃ page has no history card.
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
      expect(entries.single.lines.single.qtyText, '50 bag · 20 given');
      final warehouse = WarehouseHistorySource(
        SqflitePicklistRepository(db),
        bulkOrders: bulk,
      );
      final gives = (await warehouse.load(DateRange.today()))
          .where((e) => e.filterKeys.contains('faktur'))
          .toList();
      expect(gives, hasLength(1));
      expect(gives.single.lines.single.qtyText, '50 bag · 30 given');
      expect((await bulk.get('order')).hasPickupLeft, isFalse);
      expect(find.text('Almaz'), findsNothing);
      expect(find.text('No customers waiting to collect'), findsOneWidget);
    });
  });

  Future<void> frames(WidgetTester tester, [int n = 20]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await tester.pump(const Duration(milliseconds: 30));
    }
  }

  testWidgets('history keeps what was bought, given and refunded', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      // 30 of 50 were given by warehouse and 20 wait in ቀሪ እቃ: refund them.
      await bulk.cancelLines(
        orderId: 'order',
        quantitiesMilliunits: {'line': 20000},
        refundMethod: 'REST',
        userId: 'owner',
      );
      for (final source in <HistorySource>[
        PickupHistorySource(pickups, bulkOrders: bulk),
        WarehouseHistorySource(SqflitePicklistRepository(db), bulkOrders: bulk),
      ]) {
        final entry = (await source.load(
          DateRange.today(),
        )).singleWhere(
          (e) =>
              e.filterKeys.contains('faktur') &&
              // The refund has its own card, on the day it was made.
              !e.filterKeys.contains('refunds'),
        );
        expect(
          entry.lines.single.qtyText,
          '50 bag · 30 given · 20 refunded',
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark(),
            home: Builder(
              builder: (context) => TextButton(
                onPressed: () => source.open(context, entry),
                child: const Text('open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await frames(tester);
        for (final text in ['50 bag', '30 bag', '20 bag', '0 bag']) {
          expect(find.text(text), findsOneWidget);
        }
        await tester.tap(find.text('By time'));
        await frames(tester, 5);
        expect(find.textContaining('Given by warehouse'), findsOneWidget);
        expect(find.textContaining('Sent to ቀሪ እቃ'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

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
      await tester.tap(find.text('Bekele'));
      await frames(tester);
      // No phone on this customer: the header is the city alone.
      expect(find.text('Jigjiga'), findsOneWidget);
      expect(find.text('Rice'), findsOneWidget);
      expect(find.text('Sugar'), findsNothing);
      // No history card on the faktur ቀሪ እቃ page.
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
      // History card stays off the faktur ቀሪ እቃ page.
      expect(find.textContaining('Handed over: Rice'), findsNothing);
      final texts = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .where((t) => t.startsWith('● '))
          .toList();
      expect(texts, isEmpty);
    });
  });

  Future<void> openAlmaz(WidgetTester tester, {Size? size}) async {
    await open(tester, user: owner, bulkOrders: bulk);
    if (size != null) {
      tester.view.physicalSize = size;
      await frames(tester, 3);
    }
    await tester.tap(find.text('Almaz'));
    await frames(tester);
  }

  Future<int> stock() async =>
      (await db.query('store_inventory')).single['on_hand_milliunits'] as int;

  for (final size in const [Size(1280, 900), Size(360, 740)]) {
    testWidgets('Refund beside Hand over: chosen items at ${size.width}', (
      tester,
    ) async {
      bankListLoader = () async => ['CBE', 'Awash'];
      addTearDown(() => bankListLoader = null);
      await tester.runAsync(() async {
        // 2,500 paid, all of it by bank.
        await bulk.payFaktur(
          orderId: 'order',
          cashMinor: 0,
          bankMinor: 250000,
          bankName: 'CBE',
          full: true,
          userId: 'owner',
        );
        final before = await stock();
        await openAlmaz(tester, size: size);
        // Both buttons stand in one row.
        final refund = tester.getRect(find.byKey(const Key('faktur_refund')));
        final give = tester.getRect(
          find.widgetWithText(BusyButton, 'Hand over'),
        );
        expect(refund.center.dy, closeTo(give.center.dy, 1));
        expect(give.right, lessThanOrEqualTo(refund.left));

        await tester.tap(find.byKey(const Key('faktur_refund')));
        await frames(tester);
        BusyButton confirm() =>
            tester.widget(find.byKey(const Key('faktur_refund_confirm')));
        // Nothing is chosen until the person chooses it.
        expect(find.text('Money back'), findsOneWidget);
        expect(confirm().onPressed, isNull);
        await tester.enterText(
          find.byKey(const ValueKey('faktur_refund_line')),
          '4',
        );
        await frames(tester, 3);
        expect(find.text('Money back'), findsOneWidget);
        expect(find.text('200'), findsWidgets);
        // By bank it asks which one.
        await tester.tap(find.byKey(const ValueKey('pickup_refund_BANK')));
        await frames(tester);
        expect(confirm().onPressed, isNull);
        await tester.ensureVisible(find.byKey(const Key('bank_picker')));
        await tester.tap(find.byKey(const Key('bank_picker')));
        await frames(tester);
        await tester.tap(find.text('Awash').last);
        await frames(tester);
        expect(confirm().onPressed, isNotNull);
        await tester.tap(find.byKey(const Key('faktur_refund_confirm')));
        await frames(tester, 40);
        expect(tester.takeException(), isNull);

        final order = await bulk.get('order');
        final back = order.payments.where((p) => p.kind == 'REFUND').single;
        expect(back.amountMinorUnits, 20000);
        expect(back.method, 'BANK');
        expect(back.bankName, 'Awash');
        expect(order.lines.single.cancelledMilliunits, 4000);
        expect(order.balance, 0);
        expect(await stock(), before + 4000);
        // The rest still waits.
        expect(order.hasPickupLeft, isTrue);
      });
    });
  }

  testWidgets('Refund of an unpaid faktur: all the money, or none when chosen', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final before = await stock();
      await openAlmaz(tester);
      await tester.tap(find.byKey(const Key('faktur_refund')));
      await frames(tester);
      await tester.enterText(
        find.byKey(const ValueKey('faktur_refund_line')),
        '5',
      );
      await frames(tester);
      await tester.tap(find.byKey(const Key('faktur_refund_confirm')));
      await frames(tester, 40);
      // Cash comes out of the drawer, so without one nothing happens.
      expect(find.textContaining('Open the register first'), findsOneWidget);
      expect((await bulk.get('order')).payments, isEmpty);
      expect(await stock(), before);
      final shifts = SqfliteShiftRepository(db);
      final shift = await shifts.ensureActiveShift('owner');
      await shifts.addCashMovement(shift.id, 'DEPOSIT', 25000, 'Cash in', userId: 'owner');
      await tester.tap(find.text('OK'));
      await frames(tester);
      await tester.tap(find.byKey(const Key('faktur_refund')));
      await frames(tester);
      await tester.enterText(
        find.byKey(const ValueKey('faktur_refund_line')),
        '5',
      );
      await frames(tester);
      await tester.tap(find.byKey(const Key('faktur_refund_confirm')));
      await frames(tester, 40);
      var order = await bulk.get('order');
      expect(order.payments.single.amountMinorUnits, 5 * 5000);
      expect(order.payments.single.method, 'CASH');
      expect((order.totals.paid, order.balance), (0, 45 * 5000));
      // Cash given back leaves the drawer.
      expect(
        (await shifts.getShiftSummary(shift))['expected_cash'],
        shift.openingCashMinorUnits,
      );
      // The result card closes by itself.
      await frames(tester, 60);
      await tester.tap(find.byKey(const Key('faktur_refund')));
      await frames(tester);
      await tester.enterText(
        find.byKey(const ValueKey('faktur_refund_line')),
        '15',
      );
      await frames(tester);
      await tester.tap(find.byKey(const ValueKey('pickup_refund_REST')));
      await frames(tester);
      await tester.tap(find.byKey(const Key('faktur_refund_confirm')));
      await frames(tester, 40);
      order = await bulk.get('order');
      expect(order.payments, hasLength(1));
      expect(order.hasPickupLeft, isFalse);
      expect(order.balance, 30 * 5000);
      expect(await stock(), before + 20000);
    });
  });

  testWidgets('Refund of a partly paid faktur gives back the full value', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final shifts = SqfliteShiftRepository(db);
      final shift = await shifts.ensureActiveShift('owner');
      await shifts.addCashMovement(shift.id, 'DEPOSIT', 100000, 'Cash in', userId: 'owner');
      await bulk.payFaktur(
        orderId: 'order',
        cashMinor: 50000,
        bankMinor: 0,
        full: false,
        userId: 'owner',
      );
      await openAlmaz(tester);
      await tester.tap(find.byKey(const Key('faktur_refund')));
      await frames(tester);
      await tester.enterText(
        find.byKey(const ValueKey('faktur_refund_line')),
        '20',
      );
      await frames(tester);
      // 20 left are worth 1,000. All of it goes back, though only 500 is
      // marked as paid. The page behind shows it once more as the sold price.
      expect(find.text('1,000'), findsNWidgets(3));
      expect(find.byKey(const ValueKey('pickup_refund_REST')), findsOneWidget);
      await tester.tap(find.byKey(const Key('faktur_refund_confirm')));
      await frames(tester, 40);
      final order = await bulk.get('order');
      final back = order.payments.where((p) => p.kind == 'REFUND').single;
      expect((back.method, back.amountMinorUnits), ('CASH', 100000));
      expect(order.totals.paid, 0);
      expect(order.balance, 30 * 5000);
    });
  });

  testWidgets('faktur history shows its ቀሪ እቃ like Warehouse history, with the detail', (
    tester,
  ) async {
    await tester.runAsync(() async {
      // Nothing is paid, and history does not ask for it.
      await bulk.archive('order', userId: 'owner');
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<void> showHistory() async {
        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            theme: AppTheme.dark(),
            home: Scaffold(
              body: BulkOrdersScreen(repository: bulk, currentUser: owner),
            ),
          ),
        );
        await frames(tester);
        await tester.tap(find.text('Jigjiga'));
        await frames(tester);
        await tester.tap(
          find.byKey(const ValueKey('bulk_customer_row_customer')),
        );
        await frames(tester);
        // The customer's page has no ቀሪ እቃ list any more.
        expect(find.text('ቀሪ እቃ'), findsNothing);
        await tester.tap(find.byKey(const Key('more-menu-button')).last);
        await frames(tester);
        await tester.tap(find.text('History').last);
        await frames(tester);
        await tester.tap(find.text('ቀሪ እቃ').first);
        await frames(tester);
      }

      await showHistory();
      // The filter stands above the search box.
      expect(
        tester.getRect(find.text('ቀሪ እቃ').first).bottom,
        lessThanOrEqualTo(tester.getRect(find.byType(TextField).first).top),
      );
      // Goods that still wait are on the ቀሪ እቃ list, not in history.
      expect(find.text('No matching entries'), findsOneWidget);

      await bulk.take(lineId: 'line', quantityMilliunits: 15000, userId: 'owner');
      await bulk.cancelLines(
        orderId: 'order',
        quantitiesMilliunits: {'line': 5000},
        refundMethod: 'REST',
        userId: 'owner',
      );
      await showHistory();
      expect(
        find.textContaining('15 given · 5 refunded'),
        findsOneWidget,
      );
      expect(find.text('Finished'), findsNothing);
      await tester.tap(find.textContaining('15 given · 5 refunded'));
      await frames(tester);
      for (final column in ['Bought', 'Given', 'Refunded', 'Left']) {
        expect(find.text(column), findsOneWidget);
      }
      expect(find.text('5 bag'), findsOneWidget);
      expect(find.text('By time'), findsOneWidget);
    });
  });

  Future<void> addWorker(String permissions) => db.insert('users', {
    'id': 'worker-id',
    'username': 'Hodan',
    'password_hash': 'x',
    'salt': 'x',
    'role': 'CASHIER',
    'permissions': permissions,
    'created_at': stamp,
  });

  Future<void> openFakturPage(WidgetTester tester, User user) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: AppTheme.dark(),
        home: BulkOrdersScreen(repository: bulk, currentUser: user),
      ),
    );
    await frames(tester);
    await tester.tap(find.text('ቀሪ እቃ'));
    await frames(tester);
  }

  testWidgets('ቀሪ እቃ in Faktur and in Warehouse is one list', (tester) async {
    await tester.runAsync(() async {
      await addWorker('["bulk_orders","pickups"]');
      final user = worker(const ['bulk_orders', 'pickups']);
      Future<void> handOver(String amount) async {
        await tester.tap(find.text('Almaz'));
        await frames(tester);
        await tester.enterText(find.byType(TextField), amount);
        await frames(tester, 3);
        await tester.tap(find.text('Hand over'));
        await frames(tester, 60);
      }

      // Given in Faktur: Warehouse has less too.
      await openFakturPage(tester, user);
      expect(find.text('20 bag waiting'), findsOneWidget);
      await handOver('5');
      await tester.pumpWidget(const SizedBox());
      await open(tester, user: user, bulkOrders: bulk);
      expect(find.text('15 bag waiting'), findsOneWidget);

      // Given in Warehouse: Faktur has less too.
      await handOver('5');
      await tester.pumpWidget(const SizedBox());
      await openFakturPage(tester, user);
      expect(find.text('10 bag waiting'), findsOneWidget);

      // The rest is refunded in Faktur: it leaves both lists.
      await tester.tap(find.text('Almaz'));
      await frames(tester);
      await tester.tap(find.byKey(const Key('faktur_refund')));
      await frames(tester);
      await tester.enterText(
        find.byKey(const ValueKey('faktur_refund_line')),
        '10',
      );
      await frames(tester, 3);
      await tester.tap(find.text('No money back'));
      await frames(tester, 3);
      await tester.tap(find.byKey(const Key('faktur_refund_confirm')));
      await frames(tester, 60);
      expect((await bulk.get('order')).hasPickupLeft, isFalse);
      expect(find.text('No customers waiting to collect'), findsOneWidget);

      // And stands in the ቀሪ እቃ history of both.
      const done = '50 bag · 10 given · 10 refunded';
      Future<void> history() async {
        await tester.tap(find.byKey(const Key('more-menu-button')).last);
        await frames(tester);
        await tester.tap(find.text('History').last);
        await frames(tester);
        expect(find.text('ቀሪ እቃ history'), findsOneWidget);
        expect(find.text(done), findsWidgets);
      }

      await history();
      await tester.pumpWidget(const SizedBox());
      await open(tester, user: user, bulkOrders: bulk);
      expect(find.text('No customers waiting to collect'), findsOneWidget);
      await history();
    });
  });

  testWidgets('a Faktur user without the ቀሪ እቃ tick reads the list but cannot '
      'hand over', (tester) async {
    await tester.runAsync(() async {
      await addWorker('["bulk_orders"]');
      await openFakturPage(tester, worker(const ['bulk_orders']));
      expect(find.text('20 bag waiting'), findsOneWidget);
      await tester.tap(find.text('Almaz'));
      await frames(tester);
      expect(find.text('Sold price'), findsOneWidget);
      expect(find.text('Hand over'), findsNothing);
      expect(find.byType(QtyStepper), findsNothing);
      expect(
        bulk.take(
          lineId: 'line',
          quantityMilliunits: 1000,
          userId: 'worker-id',
        ),
        throwsException,
      );
    });
  });

  // M14 'pickups' covers everything on ቀሪ እቃ, fakturs included.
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
      expect(find.text('No customers waiting to collect'), findsOneWidget);
      expect(refused.calls, greaterThan(0));
    });
  });

  testWidgets('a faktur failure is said beside the orders', (tester) async {
    await tester.runAsync(() async {
      await open(tester, user: owner, bulkOrders: _RefusedBulk());
      expect(find.text('No customers waiting to collect'), findsOneWidget);
      expect(find.textContaining('Fakturs not shown'), findsOneWidget);
    });
  });
}
