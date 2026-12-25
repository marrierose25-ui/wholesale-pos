import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/register/register_history_screen.dart';

// Register History day drill-down (Round 3, C7): the day-grouped
// RegisterHistoryScreen lists each Addis day; on a phone, tapping a day pushes
// RegisterDayScreen whose Sales/Credits/Debits tabs show that day's completed
// sales, deposits and withdrawals one section at a time. Runs against the real
// in-memory schema.
void main() {
  late Database db;
  late PeriodController period;

  final owner = User(
    id: 'u-owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  final day = DateTime(2026, 8, 8);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    period = PeriodController.allTime();
    final stamp = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': stamp,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till 1',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 5000,
      'status': 'OPEN',
      'opened_at': DateTime(2026, 8, 8, 9).toIso8601String(),
    });
    await db.insert('shifts', {
      'id': 'shift-2',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 0,
      'expected_cash_minor_units': 0,
      'closing_cash_minor_units': -1000,
      'status': 'CLOSED',
      'opened_at': DateTime(2026, 8, 7, 9).toIso8601String(),
      'closed_at': DateTime(2026, 8, 7, 18).toIso8601String(),
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Sugar 50kg',
      'code': 'SGR50',
      'unit': 'bag',
      'selling_price_minor_units': 12000,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main Store',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 100000,
      'reorder_milliunits': 0,
      'created_at': stamp,
      'updated_at': stamp,
    });

    // 8 Aug: one cash sale + one deposit + one withdrawal.
    await SqfliteSaleRepository(db).saveSale(
      Sale(
        id: 'sale-aug8',
        receiptNumber: 'REC-20260808-0001',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 12000,
        discountMinorUnits: 0,
        totalMinorUnits: 12000,
        amountPaidMinorUnits: 12000,
        changeMinorUnits: 0,
        createdAt: DateTime(2026, 8, 8, 12),
        items: [
          SaleItem(
            id: 'item-aug8',
            saleId: 'sale-aug8',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar 50kg',
            unitPriceSnapshotMinorUnits: 12000,
            quantityText: '1 bag',
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 12000,
          ),
        ],
      ),
    );
    await db.insert('cash_movements', {
      'id': 'mv-in',
      'shift_id': 'shift-1',
      'type': 'DEPOSIT',
      'amount_minor_units': 5000,
      'reason': 'Float top-up',
      'created_at': DateTime(2026, 8, 8, 10).toIso8601String(),
      'user_id': 'u-owner',
    });
    await db.insert('cash_movements', {
      'id': 'mv-out',
      'shift_id': 'shift-1',
      'type': 'WITHDRAWAL',
      'amount_minor_units': 2000,
      'reason': 'Bank drop',
      'created_at': DateTime(2026, 8, 8, 15, 30).toIso8601String(),
      'user_id': 'u-owner',
    });
    // A neighbouring day that must NOT leak into the 8 Aug drill-down.
    await db.insert('cash_movements', {
      'id': 'mv-other',
      'shift_id': 'shift-1',
      'type': 'EXPENSE',
      'amount_minor_units': 1000,
      'reason': 'Taxi fare',
      'created_at': DateTime(2026, 8, 7, 9).toIso8601String(),
      'user_id': 'u-owner',
    });
  });

  tearDown(() async {
    period.dispose();
    await db.close();
  });

  // The history queries resolve on the REAL event loop while the spinner
  // animates, so pumpAndSettle never settles — advance real time and frames
  // together instead. Timed pumps also complete the pushed route's slide-in.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  // The day list stays in the tree under the pushed day screen, so day-detail
  // assertions must scope to RegisterDayScreen itself.
  Finder inDay(String text) => find.descendant(
    of: find.byType(RegisterDayScreen),
    matching: find.text(text),
  );

  Finder inDayContaining(String text) => find.descendant(
    of: find.byType(RegisterDayScreen),
    matching: find.textContaining(text),
  );

  Future<void> pumpLedger(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: RegisterHistoryScreen(
            shiftRepository: SqfliteShiftRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            currentUser: owner,
            periodController: period,
          ),
        ),
      );
      // The ledger query resolves on the real event loop; a single fixed
      // wait raced it under parallel file runs. Advance real time and
      // frames together until the day list lands.
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
      }
    });
  }

  // Tap one of the day panel's Sales/Cash in/Cash out segments. Labels carry
  // counts ("Credits 1"), so match by prefix inside AppSegmented.
  Future<void> tapTab(WidgetTester tester, String label) async {
    await tester.tap(
      find.descendant(
        of: find.byType(AppSegmented),
        matching: find.textContaining(label),
      ),
    );
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await tester.pump();
    }
  }

  Future<void> openDay(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.tap(find.text('8 Aug 2026'));
      // Double settle so the route slide-in fully lands at x=0.
      await settle(tester);
      await settle(tester);
    });
  }

  testWidgets(
    'tapping a ledger day opens its tabbed sales, credits and debits',
    (tester) async {
      await pumpLedger(tester);

      // Day headers render in the friendly '8 Aug 2026' format, and the
      // list itself carries no All/Credits/Debits tabs anymore.
      expect(find.text('8 Aug 2026'), findsOneWidget);
      expect(find.text('7 Aug 2026'), findsOneWidget);
      // Register history lists each day with counts and its drawer balance.
      expect(find.textContaining('1 sale'), findsWidgets); // Round 5: A11
      expect(find.text('Drawer end'), findsWidgets);
      expect(
        find.descendant(
          of: find.byType(RegisterHistoryScreen),
          matching: find.text('Credits 1'),
        ),
        findsNothing,
      );

      await openDay(tester);

      // Sales tab (default): the day's sale in a shared history card, with
      // its item and quantity. The 4 KPIs frame the day's cash movement.
      expect(inDay('Sales 1'), findsOneWidget);
      expect(inDay('Berari'), findsOneWidget);
      expect(inDay('Sugar 50kg'), findsOneWidget);
      expect(inDayContaining('1 bag'), findsWidgets);
      expect(inDayContaining('120'), findsWidgets);
      expect(inDay('Drawer start'), findsOneWidget);
      expect(inDay('Money in'), findsOneWidget);
      expect(inDay('Money out'), findsOneWidget);
      expect(inDay('Drawer end'), findsOneWidget);
      expect(inDay('Float top-up'), findsNothing);
      expect(inDay('Bank drop'), findsNothing);
      // Other days' movements stay out.
      expect(inDay('Taxi fare'), findsNothing);

      // Round 4: A5 the tabs are Cash in / Cash out — each shows only its own rows.
      await tester.runAsync(() async {
        await tapTab(tester, 'Cash in');
        await settle(tester);
      });
      expect(inDay('Cash in 1'), findsOneWidget);
      expect(inDay('Float top-up'), findsOneWidget);
      expect(inDayContaining('50'), findsWidgets);
      expect(inDay('Bank drop'), findsNothing);
      expect(inDay('Sugar 50kg'), findsNothing);

      await tester.runAsync(() async {
        await tapTab(tester, 'Cash out');
        await settle(tester);
      });
      expect(inDay('Cash out 1'), findsOneWidget);
      expect(inDay('Bank drop'), findsOneWidget);
      expect(inDayContaining('20'), findsWidgets);
      expect(inDay('Float top-up'), findsNothing);
    },
  );

  testWidgets('tapped day lists every movement type across its tabs', (
    tester,
  ) async {
    await pumpLedger(tester);
    await openDay(tester);

    // The day detail carries the whole picture across its tabs — the deposit,
    // the withdrawal and the cash sale included.
    expect(inDay('Float top-up'), findsNothing);
    expect(inDay('Bank drop'), findsNothing);
    expect(inDay('Sugar 50kg'), findsOneWidget);

    await tester.runAsync(() async {
      await tapTab(tester, 'Cash in');
      await settle(tester);
    });
    expect(inDay('Float top-up'), findsOneWidget);

    await tester.runAsync(() async {
      await tapTab(tester, 'Cash out');
      await settle(tester);
    });
    expect(inDay('Bank drop'), findsOneWidget);
  });

  testWidgets('day drill-down lays out at phone width', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late RegisterDay loadedDay;
    await tester.runAsync(() async {
      final days = await SqfliteShiftRepository(db).listRegisterDays(
        DateRange(start: day, end: DateTime(2026, 8, 9)),
        userId: owner.id,
      );
      loadedDay = days.firstWhere((d) => d.day == day);
    });

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: RegisterDayScreen(
            day: loadedDay,
            shiftRepository: SqfliteShiftRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            currentUser: owner,
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await tester.pump();
    });

    expect(tester.takeException(), isNull);
    expect(find.text('8 Aug 2026'), findsOneWidget);
    // Phone redesign (Dec 2026): one line of small text holds this now.
    expect(find.textContaining('Sugar 50kg'), findsOneWidget);
  });
}
