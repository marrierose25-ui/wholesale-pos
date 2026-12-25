import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/register.dart';
import 'package:wholesale_pos_app/features/register/register_history_screen.dart';
import 'package:wholesale_pos_app/features/register/register_kit.dart';
import 'package:wholesale_pos_app/features/register/register_screen.dart';

import '../../helpers/sale_fixtures.dart';

// Round 4 H2: the "Workers' pay" pill in the Register top bar, the ledger
// dialog behind it and the owner's pay action. The drawer card row and the
// register-day debits exclusion are covered by the repository tests
// (workers_pay_test.dart); here the pill, the dialog and the pay flow are.
void main() {
  const ownerId = 'u-owner';
  late Database db;
  late SqfliteWorkersPayRepository workersPay;

  for (final width in [1200.0, 392.0]) {
    testWidgets("workers ledger shows the faktur number at $width", (tester) async {
      tester.view.physicalSize = Size(width, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) =>
        Scaffold(body: TextButton(onPressed: () => showWorkersPayDialog(context,
          isOwner: false, balance: 120000, userId: 'owner', pay: (_) async {},
          entries: [WorkersPayEntry(id: 'w', kind: 'BULK_LOAD',
            sourceId: 'take', amountMinorUnits: 120000, createdBy: 'owner',
            createdAt: DateTime(2026, 12, 23), item: 'duket',
            quantityMilliunits: 20000, unit: 'kuntal', rateMinorUnits: 6000,
            description: 'F-00012', customerId: 'c1', customerName: 'Aymen'),
            // A second customer with the same name stays apart.
            WorkersPayEntry(id: 'w2', kind: 'BULK_LOAD',
              sourceId: 'take2', amountMinorUnits: 5000, createdBy: 'owner',
              createdAt: DateTime(2026, 12, 23), item: 'sugar',
              quantityMilliunits: 1000, unit: 'kuntal', rateMinorUnits: 5000,
              description: 'F-00013', customerId: 'c2', customerName: 'Aymen')]), child: const Text('Open'))))));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(find.text('Purchase'), findsOneWidget);
      expect(find.text('+1,250'), findsOneWidget);
      expect(find.textContaining('F-00012'), findsNothing);
      await tester.tap(find.text('Faktur'));
      await tester.pumpAndSettle();
      expect(find.text('Aymen'), findsNWidgets(2));
      expect(find.text('+50'), findsOneWidget);
      expect(find.textContaining('F-00012'), findsNothing);
      await tester.tap(find.text('+1,200'));
      await tester.pumpAndSettle();
      expect(find.textContaining('F-00012'), findsWidgets);
      expect(find.textContaining('F-00013'), findsNothing);
      if (width == 1200) {
        for (final heading in ['Date', 'What', 'Item', 'Qty', 'Rate', 'Amount']) {
          expect(find.text(heading), findsOneWidget);
        }
      } else {
        expect(find.text('duket · 20 kuntal'), findsOneWidget);
      }
      // The printer offers the same menu as every other page.
      await tester.tap(find.byIcon(CupertinoIcons.printer).last);
      await tester.pumpAndSettle();
      expect(find.text('Save as PDF'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      // Back goes one level up, not out of the window.
      await tester.tap(find.text('Back').last);
      await tester.pumpAndSettle();
      expect(find.text('Aymen'), findsNWidgets(2));
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();
      expect(find.text('Purchase'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  final owner = User(
    id: ownerId,
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );
  final cashier = User(
    id: 'u-cashier',
    username: 'cashier',
    passwordHash: 'x',
    salt: 'y',
    role: 'CASHIER',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    workersPay = SqfliteWorkersPayRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': ownerId,
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('users', {
      'id': 'u-cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'permissions': '["register"]',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': ownerId,
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    // Cash in the drawer so the owner can pay.
    await db.insert('cash_movements', {
      'id': 'dep-1',
      'shift_id': 'shift-1',
      'user_id': ownerId,
      'type': 'DEPOSIT',
      'amount_minor_units': 100000,
      'reason': 'Change float',
      'created_at': now,
    });
    await db.insert('direct_purchases', {
      'id': 'dp-1', 'store_id': 'store-1', 'payment_method': 'CASH',
      'purchased_by': ownerId, 'purchased_at': now, 'created_at': now,
    });
    await db.insert('direct_purchase_lines', {
      'id': 'line-1', 'purchase_id': 'dp-1', 'line_no': 1,
      'product_id': 'prod-1', 'product_name': 'Sugar', 'unit': 'carton',
      'quantity_milliunits': 1000, 'unit_cost_minor_units': 10000,
      'workers_price_minor_units': 50000,
    });
    // The workers earned 500 unloading a purchase.
    await db.insert('workers_pay_entries', {
      'id': 'wp:purchase:dp-1',
      'kind': 'PURCHASE',
      'source_id': 'dp-1',
      'amount_minor_units': 50000,
      'note': 'Purchase dp-1',
      'created_by': ownerId,
      'created_at': now,
    });
  });

  tearDown(() async => db.close());

  Widget screen(User user) => RegisterScreen(
        currentUser: user,
        shiftRepository: SqfliteShiftRepository(db),
        saleRepository: SqfliteSaleRepository(db),
        workersPayRepository: workersPay,
        onShiftUpdated: () {},
      );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  /// The top bar holds the pills; the default 800x600 test surface
  /// overflows it, so widen like the shell layout tests do.
  Future<void> wide(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('the pill shows the balance and opens the ledger dialog',
      (WidgetTester tester) async {
    await wide(tester);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: screen(owner)));
      await settle(tester);

      expect(find.text("Workers' pay 500"), findsOneWidget);

      await tester.tap(find.text("Workers' pay 500"));
      await settle(tester);

      // The dialog: window summary, the ledger table and the owner's pay
      // controls prefilled with the full balance.
      expect(find.text("Workers' pay"), findsWidgets);
      expect(find.text('Purchase'), findsOneWidget);
      expect(find.text('+500'), findsOneWidget);
      expect(find.text('To pay'), findsOneWidget);
      expect(find.text('500'), findsWidgets);
      expect(find.byKey(const Key('workers_pay_amount')), findsOneWidget);
      expect(find.byKey(const Key('workers_pay_button')), findsOneWidget);
      await tester.tap(find.text('Purchase'));
      await settle(tester);
      expect(find.text('DP-DP-1'), findsOneWidget);
      // On the window under it, the item row and the total.
      expect(find.text('+500'), findsNWidgets(3));
    });
  });

  testWidgets('pay workers moves the money from the drawer to the ledger',
      (WidgetTester tester) async {
    await wide(tester);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: screen(owner)));
      await settle(tester);
      await tester.tap(find.text("Workers' pay 500"));
      await settle(tester);

      await tester.enterText(
        find.byKey(const Key('workers_pay_amount')),
        '100',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('workers_pay_button')));
      // The BusyButton runs its future; give the repo write + result card
      // time, then outlive the 1.6 s auto-close of the result overlay.
      await settle(tester);
      await tester.pump(const Duration(seconds: 2));

      expect(await workersPay.balance(), 40000);
      final drawer = await SqfliteShiftRepository(db)
          .drawerBalanceAt(DateTime.now(), 'shift-1');
      expect(drawer, 90000);
      final day = await SqfliteShiftRepository(db).getRegisterDay(
        DateTime.now(),
        userId: ownerId,
      );
      expect(day.workersPaid, 10000);
      expect(day.debitsOut, 0);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('a past payment in Register history shows what it was for',
      (WidgetTester tester) async {
    await wide(tester);
    await tester.runAsync(() async {
      await workersPay.payWorkers(amountMinor: 30000, userId: ownerId);
      await tester.pumpWidget(MaterialApp(
        home: RegisterHistoryScreen(
          shiftRepository: SqfliteShiftRepository(db),
          saleRepository: SqfliteSaleRepository(db),
          currentUser: owner,
          workersPay: workersPay,
        ),
      ));
      await settle(tester);
      await tester.tap(find.text('Cash out 1'));
      await settle(tester);
      await tester.tap(find.text("Workers' pay"));
      await settle(tester);
      expect(find.text('What this paid for'), findsOneWidget);
      expect(find.text('+500'), findsOneWidget);
      expect(find.text('Left after this payment'), findsOneWidget);
      expect(find.text('200'), findsOneWidget);
      await tester.tap(find.text('Purchase'));
      await settle(tester);
      expect(find.text('DP-DP-1'), findsOneWidget);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('a cashier sees the pill and the ledger but no pay controls',
      (WidgetTester tester) async {
    await wide(tester);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(home: screen(cashier)));
      await settle(tester);

      await tester.tap(find.text("Workers' pay 500"));
      await settle(tester);

      expect(find.text('Purchase'), findsOneWidget);
      expect(find.byKey(const Key('workers_pay_amount')), findsNothing);
      expect(find.byKey(const Key('workers_pay_button')), findsNothing);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('the pill hides when the balance is 0 and nothing recent',
      (WidgetTester tester) async {
    await wide(tester);
    await tester.runAsync(() async {
      // Clear the setUp ledger: balance 0 and nothing within the 30-day
      // visibility window -> the pill stays hidden.
      await db.delete('workers_pay_entries');
      await tester.pumpWidget(MaterialApp(home: screen(owner)));
      await settle(tester);
      expect(find.textContaining("Workers' pay"), findsNothing);
    });
    expect(tester.takeException(), isNull);
  });
}
