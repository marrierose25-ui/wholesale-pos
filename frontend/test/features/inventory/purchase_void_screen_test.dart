import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/features/inventory/purchased_screen.dart';
import 'package:wholesale_pos_app/features/register/register_screen.dart';

/// Round 6 M13 (mockups 07, 35, 37, 38) on the real database: the cashier
/// asks, the owner answers in the Register, sold goods block it by name.
void main() {
  late Database db;
  late SqfliteDirectPurchaseRepository purchases;
  late DirectPurchase bought;
  User user(String id, String role, List<String> can) => User(
    id: id,
    username: id,
    passwordHash: '',
    salt: '',
    role: role,
    permissions: can,
  );
  final owner = user('Aymeni', 'OWNER', const []);
  final sara = user('Sara', 'CASHIER', const ['inventory', 'purchased']);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    purchases = SqfliteDirectPurchaseRepository(db);
    final now = DateTime.now().toIso8601String();
    for (final u in [owner, sara]) {
      await db.insert('users', {
        'id': u.id,
        'username': u.username,
        'password_hash': 'x',
        'salt': 'y',
        'role': u.role,
        'permissions': '["inventory","purchased"]',
        'created_at': now,
      });
    }
    await db.insert('stores', {
      'id': 'st',
      'name': 'megazen',
      'code': 'M',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'p1',
      'name': 'pasta',
      'code': 'P',
      'unit': 'carton',
      'selling_price_minor_units': 200,
      'created_at': now,
      'updated_at': now,
    });
    bought = await purchases.createPurchase(
      storeId: 'st',
      paymentMethod: 'CASH',
      userId: 'Sara',
      purchaseId: '3f2a91c0-aaaa',
      lines: const [
        DirectPurchaseLineInput(
          productId: 'p1',
          quantityMilliunits: 80000,
          unitCostMinorUnits: 110000,
        ),
      ],
    );
  });
  tearDown(() => db.close());

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openPurchase(WidgetTester tester, User who) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: PurchasedScreen(
          directPurchaseRepository: purchases,
          currentUser: who,
        ),
      ),
    );
    await settle(tester);
    await tester.tap(find.textContaining('Today'));
    await settle(tester);
  }

  testWidgets('cashier asks, the owner approves, the list shows who and why', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await openPurchase(tester, sara);
      await tester.tap(find.textContaining('DP-3F2A91C0'));
      await settle(tester);
      expect(find.text('Void purchase'), findsNothing);
      await tester.tap(find.text('Ask to void'));
      await settle(tester);
      await tester.enterText(
        find.byKey(const Key('purchase_void_reason')),
        'entered twice',
      );
      await settle(tester);
      await tester.tap(find.byKey(const Key('purchase_void_send')));
      await settle(tester);
      expect((await purchases.pendingPurchaseVoids()).single.id, bought.id);

      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: RegisterScreen(
            currentUser: owner,
            shiftRepository: SqfliteShiftRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            directPurchaseRepository: purchases,
            onShiftUpdated: () {},
          ),
        ),
      );
      await settle(tester);
      await tester.scrollUntilVisible(
        find.text('Approve'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Void purchase DP-3F2A91C0'), findsOneWidget);
      expect(find.text('Sara · "entered twice"'), findsOneWidget);
      expect(
        find.text(
          "Takes back 80 carton pasta, their cost and the workers' pay.",
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(find.text('Approve'));
      await settle(tester);
      await tester.tap(find.text('Approve'));
      await settle(tester);
      expect((await purchases.getPurchase(bought.id))!.isVoided, isTrue);

      await openPurchase(tester, sara);
      expect(find.text('Voided'), findsOneWidget);
      expect(find.textContaining('Voided by Aymeni: entered twice'), findsOneWidget);
      expect(find.textContaining('0 purchases'), findsOneWidget);
      await tester.tap(find.textContaining('DP-3F2A91C0'));
      await settle(tester);
      expect(find.text('Ask to void'), findsNothing);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('the Changes of an edited purchase show on a wide screen', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await purchases.editPurchase(
        purchaseId: bought.id,
        expectedEditCount: 0,
        userId: 'Aymeni',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'p1',
            quantityMilliunits: 70000,
            unitCostMinorUnits: 110000,
          ),
        ],
      );
      await openPurchase(tester, owner);
      await tester.tap(find.textContaining('DP-3F2A91C0'));
      await settle(tester);
      tester.view.physicalSize = const Size(1400, 800);
      await settle(tester);
      await tester.tap(find.text('Changes'));
      await settle(tester);
      expect(find.textContaining('→'), findsWidgets);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('sold goods: the owner sees the sales in the way', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final now = DateTime.now().toIso8601String();
      await db.insert('devices', {'id': 'd', 'name': 'T', 'platform': 'w'});
      await SqfliteSaleRepository(db).saveSale(
        Sale(
          id: 's1',
          receiptNumber: 'REC-0014',
          cashierId: 'Aymeni',
          deviceId: 'd',
          shiftId: (await SqfliteShiftRepository(
            db,
          ).ensureActiveShift('Aymeni')).id,
          subtotalMinorUnits: 400,
          discountMinorUnits: 0,
          totalMinorUnits: 400,
          amountPaidMinorUnits: 400,
          changeMinorUnits: 0,
          createdAt: DateTime.now(),
          items: [
            SaleItem(
              id: 'i1',
              saleId: 's1',
              productId: 'p1',
              stockStoreId: 'st',
              productNameSnapshot: 'pasta',
              unitPriceSnapshotMinorUnits: 200,
              quantityText: '2 carton',
              billingQuantityMilliunits: 2000,
              lineTotalMinorUnits: 400,
              takeNowBillingMilliunits: 2000,
            ),
          ],
          payments: [
            SalePayment(
              id: 'y1',
              saleId: 's1',
              method: 'CASH',
              amountMinorUnits: 400,
              createdAt: DateTime.parse(now),
            ),
          ],
        ),
      );
      await openPurchase(tester, owner);
      await tester.tap(find.textContaining('DP-3F2A91C0'));
      await settle(tester);
      await tester.tap(find.text('Void purchase'));
      await settle(tester);
      expect(find.text("This purchase can't be voided"), findsOneWidget);
      expect(find.text('Some of its pasta is already sold'), findsOneWidget);
      expect(find.text('Berari'), findsOneWidget);
      expect(find.text('REC-0014'), findsOneWidget);
      expect(find.text('2 carton'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await settle(tester);
      expect((await purchases.getPurchase(bought.id))!.isVoided, isFalse);
    });
    expect(tester.takeException(), isNull);
  });
}
