import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/app_shell.dart';
import 'package:wholesale_pos_app/core/backend/native_backend.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/salesman/salesman_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/salesman_give_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';

/// The client's Salesman example, tapped through the real pages on a real
/// database, on a computer and on a phone.
void main() {
  late Database db;
  late SqfliteSalesmanRepository repo;
  late WidgetTester t;
  final frame = GlobalKey();
  int br(int birr) => birr * 100;

  User user(String id, String role, List<String> rights) => User(
    id: id,
    username: id,
    passwordHash: 'x',
    salt: 'x',
    role: role,
    permissions: rights,
  );
  final owner = user('owner', 'OWNER', const []);
  final seller = user('seller', 'CASHIER', const ['salesman']);
  final store = user('store', 'CASHIER', const ['warehouse', 'bulk_orders_take']);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repo = SqfliteSalesmanRepository(db);
    for (final (u, rights) in [
      (owner, '[]'),
      (seller, '["salesman"]'),
      (store, '["warehouse","bulk_orders_take"]'),
    ]) {
      await db.insert('users', {
        'id': u.id,
        'username': u.username,
        'password_hash': 'x',
        'salt': 'x',
        'role': u.role,
        'permissions': rights,
        'is_active': 1,
        'created_at': DateTime.now().toIso8601String(),
      });
    }
    await db.insert('shifts', {
      'id': 'shift',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'opened_at': DateTime.now().toIso8601String(),
      'status': 'OPEN',
    });
  });
  tearDown(() => db.close());

  Future<void> settle([int n = 14]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  /// Every page stops here once: nothing may overflow.
  Future<void> page(String name) async {
    expect(t.takeException(), isNull, reason: name);
  }

  Future<void> tap(Finder f) async {
    await t.ensureVisible(f.last);
    await t.pump();
    await t.tap(f.last);
    await settle();
  }

  Future<void> tapText(String text) => tap(find.text(text));
  Future<void> type(String key, String text) async {
    await t.enterText(find.byKey(ValueKey(key)), text);
    await t.pump();
  }

  Future<void> save() async {
    await tap(find.byKey(const ValueKey('salesman_dialog_save')));
    // The ✓ card closes by itself.
    await settle(60);
  }

  Future<void> back() async {
    await tap(find.byKey(const ValueKey('app-top-bar-back')));
  }

  Future<void> show(Widget home) async {
    await t.pumpWidget(
      RepaintBoundary(
        key: frame,
        child: MaterialApp(
          key: UniqueKey(),
          theme: AppTheme.light(),
          home: home,
        ),
      ),
    );
    await settle();
  }

  Widget salesman(User u) => SalesmanScreen(repository: repo, currentUser: u);
  Widget warehouse(User u) => WarehouseScreen(
    repository: SqflitePicklistRepository(db),
    salesman: repo,
    currentUser: u,
  );

  Future<void> newItem(String name, String bought, String selling) async {
    await tap(find.byKey(const ValueKey('salesman_new_item')));
    await type('salesman_name', name);
    await type('salesman_qty', '400');
    await type('salesman_bought', bought);
    await type('salesman_selling', selling);
  }

  Future<void> sell(String customer, String qty) async {
    await tap(find.byKey(const ValueKey('salesman_add_customer')));
    await type('salesman_customer', customer);
    await type('salesman_sale_qty', qty);
  }

  for (final (width, height) in [(1280.0, 800.0), (400.0, 800.0)]) {
    final phone = width < 600;
    testWidgets(
      "the client's example at ${width.toInt()} wide",
      (tester) => tester.runAsync(() async {
        t = tester;
        tester.view.physicalSize = Size(width, height);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        bankListLoader = () async => ['CBE', 'Awash'];
        addTearDown(() => bankListLoader = null);

        await show(salesman(owner));
        await page('empty');
        await newItem('Sosi', '900', '1000');
        await page('new item');
        await save();
        expect(find.text('0 of 400 sold'), findsOneWidget);
        await page('items');

        await tapText('Sosi');
        expect(find.textContaining('No customers yet'), findsOneWidget);
        await sell('Omer', '50');
        expect(find.text('Add Omer'), findsOneWidget);
        expect(find.text('50,000'), findsOneWidget);
        await type('salesman_sale_price', '800');
        expect(find.text('Below the bought price'), findsOneWidget);
        await type('salesman_sale_price', '1000');
        await type('salesman_sale_qty', '401');
        expect(find.text('Only 400 carton left.'), findsOneWidget);
        await type('salesman_sale_qty', '50');
        await page('add customer');
        await save();
        expect(find.text('350 carton'), findsOneWidget);
        expect(find.text('5,000'), findsOneWidget); // profit
        expect(find.text('bought at 900'), findsOneWidget);
        await page('item');

        await tapText('Omer');
        expect(find.text('Sale S-00001'), findsOneWidget);
        expect(find.text('Left: 350 carton of Sosi.'), findsOneWidget);
        await page('sale saved');
        await tapText('Release');
        await settle(60);
        expect(find.text('Release'), findsNothing);
        expect(find.text('Send to history'), findsNothing);
        await page('sale released');

        // The warehouse gives it, all at once.
        await show(warehouse(store));
        await tapText('Salesman');
        expect(find.textContaining('S-00001'), findsOneWidget);
        expect(find.textContaining('50 carton'), findsOneWidget);
        await page('warehouse');
        await tapText('Omer');
        expect(find.textContaining('50,000'), findsNothing);
        await page('give');
        await tap(find.byKey(const ValueKey('salesman_give')));
        await tapText('Give');
        await settle(60);
        expect(find.text('No Salesman sales to give'), findsOneWidget);

        // Paid in two parts, then history.
        await show(salesman(owner));
        await tapText('Sosi');
        await tapText('Omer');
        expect(find.text('Cancel sale'), findsNothing);
        await tapText('Mark as paid');
        // Nothing is filled in before the owner types it.
        for (final key in ['salesman_cash', 'salesman_bank']) {
          final box = find.byKey(ValueKey(key));
          expect(t.widget<TextField>(box).controller!.text, isEmpty);
        }
        await type('salesman_cash', '20000');
        expect(find.text('30,000 remaining after this'), findsOneWidget);
        await page('pay');
        await save();
        expect(find.text('Send to history'), findsNothing);
        // Given but not paid: still selling, with the debt in red.
        await back();
        await back();
        expect(find.text('−30,000'), findsOneWidget);
        expect(
          t.widget<Text>(find.text('−30,000')).style!.color,
          AppDesign.amountRed,
        );
        await tapText('Sosi');
        await tapText('Omer');
        await tapText('Mark as paid');
        await type('salesman_cash', '');
        await type('salesman_bank', '30001');
        expect(find.text('1 too much'), findsOneWidget);
        await type('salesman_bank', '30000');
        await settle(3);
        expect(
          t
              .widget<BusyButton>(
                find.byKey(const ValueKey('salesman_dialog_save')),
              )
              .onPressed,
          isNull,
        );
        await tap(find.byKey(const Key('bank_picker')));
        await tapText('Awash');
        await save();
        expect(
          (await db.query('salesman_payments', where: "method = 'BANK'"))
              .single['bank_name'],
          'Awash',
        );
        await page('sale paid');
        await settle(60);
        expect(find.text('By itself when it is given and paid'), findsOneWidget);
        expect(find.text('Mark as paid'), findsNothing);
        await back();
        await back();

        await newItem('sosi', '920', '1050');
        expect(find.text('Saved as Sosi 2'), findsOneWidget);
        await save();
        await tapText('Sosi 2');
        await tapText('Adjustment');
        await tapText('Take off');
        await type('salesman_adjust_qty', '20');
        await type('salesman_adjust_reason', 'megazen');
        expect(find.text('380 carton'), findsOneWidget);
        await page('adjustment');
        await save();
        expect(find.text('380 carton'), findsOneWidget);
        await sell('omer', '20');
        await save();
        await page('item 2');
        await tapText('Omer');
        await tapText('Mark as paid');
        await type('salesman_cash', '11000');
        await save();
        await back();
        await back();

        await tapText('Dashboard');
        for (final value in [
          '71,000',
          '7,600',
          '646,200',
          '10,000',
          '31,000',
          '30,000',
        ]) {
          expect(find.text(value), findsWidgets, reason: value);
        }
        expect(find.text('1 to collect'), findsOneWidget);
        await page('dashboard');
        await t.drag(find.byType(ListView).last, const Offset(0, -600));
        await settle();
        await page('dashboard below');

        await tapText('History');
        await page('history');
        if (phone) await tap(find.textContaining('Today'));
        expect(find.textContaining('S-00001'), findsOneWidget);
        expect(find.text('S-00002'), findsNothing);
        await page('history day');
      }),
    );
  }

  testWidgets(
    'a seller sees no bought price, profit or owner button',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final item = await repo.saveItem(
        name: 'Sosi',
        unit: 'carton',
        boughtPriceMinorUnits: br(900),
        sellingPriceMinorUnits: br(1000),
        quantityMilliunits: 400000,
        userId: 'owner',
      );
      await repo.saveSale(
        itemId: item,
        customerName: 'Omer',
        quantityMilliunits: 50000,
        unitPriceMinorUnits: br(1000),
        userId: 'seller',
      );

      void clean() {
        for (final e in find.byType(Text).evaluate()) {
          final text = (e.widget as Text).data ?? '';
          expect(
            text.contains(RegExp(r'Profit|[Bb]ought|Dashboard|\b900\b')),
            isFalse,
            reason: text,
          );
        }
      }

      await show(salesman(seller));
      expect(find.byKey(const ValueKey('salesman_new_item')), findsNothing);
      clean();
      await tapText('Sosi');
      expect(find.text('Adjustment'), findsNothing);
      clean();
      await sell('Omer', '1');
      await type('salesman_sale_price', '800');
      clean();
      await tapText('Close');
      await tapText('Omer');
      for (final b in ['Cancel sale', 'Edit']) {
        expect(find.widgetWithText(BusyButton, b), findsNothing, reason: b);
      }
      clean();

      // A payment only asks, and the owner answers.
      await tapText('Release');
      await settle(60);
      await tapText('Mark as paid');
      await type('salesman_cash', '20000');
      expect(find.text('Send to the owner'), findsOneWidget);
      await save();
      expect(find.text('Waiting for the owner'), findsOneWidget);
      expect(find.text('Approve'), findsNothing);
      clean();
      await show(salesman(owner));
      expect(find.text('Sosi'), findsOneWidget);
      await tapText('Sosi');
      expect(find.text('Payment waiting'), findsOneWidget);
      await tapText('Omer');
      await tapText('Approve');
      await settle(60);
      expect(
        (await db.query('salesman_payments')).single['status'],
        'APPROVED',
      );
      expect(find.text('Waiting for the owner'), findsNothing);
      await page('approved');
    }),
  );

  testWidgets(
    'a new item suggests names that are already in the app',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final now = DateTime.now().toIso8601String();
      await db.insert('products', {
        'id': 'p1',
        'name': 'Indomie 50g',
        'code': 'P1',
        'unit': 'carton',
        'selling_price_minor_units': 100,
        'created_at': now,
        'updated_at': now,
      });
      await repo.saveItem(
        name: 'Indomie 70g',
        unit: 'pcs',
        boughtPriceMinorUnits: 1,
        sellingPriceMinorUnits: 1,
        quantityMilliunits: 1000,
        userId: 'owner',
      );
      await show(
        SalesmanScreen(
          repository: repo,
          products: SqfliteProductRepository(db),
          currentUser: owner,
        ),
      );
      await tap(find.byKey(const ValueKey('salesman_new_item')));
      await type('salesman_name', 'indo');
      await settle();
      expect(find.text('Already in the app:'), findsOneWidget);
      // The Salesman item is also on the page behind.
      expect(find.text('Indomie 70g'), findsWidgets);
      await tapText('Indomie 50g');
      expect(
        t
            .widget<TextField>(find.byKey(const ValueKey('salesman_name')))
            .controller!
            .text,
        'Indomie 50g',
      );
      expect(find.text('Already in the app:'), findsNothing);
      await page('suggestion');
    }),
  );

  testWidgets(
    'a sale that two devices took the money of says it is paid too much',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final item = await repo.saveItem(
        name: 'Sosi',
        unit: 'carton',
        boughtPriceMinorUnits: br(900),
        sellingPriceMinorUnits: br(1000),
        quantityMilliunits: 400000,
        userId: 'owner',
      );
      final sale = await repo.saveSale(
        itemId: item,
        customerName: 'Omer',
        quantityMilliunits: 50000,
        unitPriceMinorUnits: br(1000),
        userId: 'owner',
      );
      // As sync leaves it: each device paid the sale without the other's row.
      for (final (id, birr) in [('here', 50000), ('there', 20000)]) {
        await db.insert('salesman_payments', {
          'id': id,
          'sale_id': sale,
          'method': 'CASH',
          'amount_minor_units': br(birr),
          'created_by': 'owner',
          'created_at': DateTime.now().toIso8601String(),
        });
      }
      await show(salesman(owner));
      await tapText('Sosi');
      expect(find.text('Paid too much: 20,000'), findsOneWidget);
      expect(find.text('Paid'), findsNothing);
      await tapText('Omer');
      expect(find.text('Paid too much'), findsOneWidget);
      expect(find.text('Remaining'), findsNothing);
      expect(find.textContaining('−20,000'), findsNothing);
      await page('paid too much');

      // Given, it goes to history and still says so.
      await db.update('salesman_sales', {
        'released_at': DateTime.now().toIso8601String(),
        'given_at': DateTime.now().toIso8601String(),
      });
      await show(salesman(owner));
      await tapText('History');
      await tap(find.textContaining('Today'));
      expect(find.text('Paid too much: 20,000'), findsOneWidget);
    }),
  );

  testWidgets(
    'undo asks first, and a cancelled sale has no undo',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final item = await repo.saveItem(
        name: 'Sosi',
        unit: 'carton',
        boughtPriceMinorUnits: br(900),
        sellingPriceMinorUnits: br(1000),
        quantityMilliunits: 400000,
        userId: 'owner',
      );
      final sale = await repo.saveSale(
        itemId: item,
        customerName: 'Omer',
        quantityMilliunits: 50000,
        unitPriceMinorUnits: br(1000),
        userId: 'owner',
      );
      for (final birr in [600, 400]) {
        await repo.pay(
          sale,
          cashMinor: br(birr),
          bankMinor: 0,
          bankName: null,
          userId: 'owner',
        );
      }
      Future<int> paid() async =>
          (await repo.book(userId: 'owner')).sale(sale).paid;
      await show(salesman(owner));
      await tapText('Sosi');
      await tapText('Omer');
      expect(find.text('Undo'), findsNWidgets(2));
      await tapText('Undo');
      expect(await paid(), br(1000), reason: 'it asks first');
      final last = (await repo.book(userId: 'owner')).sale(sale).payments.last;
      await tapText('Undo payment');
      await settle(60);
      expect(await paid(), br(1000) - last.amountMinorUnits);
      expect(find.text('Undo'), findsOneWidget);

      await repo.cancel(sale, refund: RefundWay.cash, userId: 'owner');
      await show(salesman(owner));
      await tapText('Sosi');
      await tapText('Omer');
      expect(find.textContaining('Cancelled'), findsWidgets);
      expect(find.text('Undo'), findsNothing);
      await page('cancelled');
    }),
  );

  Future<String> paidSale() async {
    final item = await repo.saveItem(
      name: 'Sosi',
      unit: 'carton',
      boughtPriceMinorUnits: br(90),
      sellingPriceMinorUnits: br(100),
      quantityMilliunits: 400000,
      userId: 'owner',
    );
    final sale = await repo.saveSale(
      itemId: item,
      customerName: 'Omer',
      quantityMilliunits: 10000,
      unitPriceMinorUnits: br(100),
      userId: 'owner',
    );
    await repo.pay(
      sale,
      cashMinor: br(1000),
      bankMinor: 0,
      bankName: null,
      userId: 'owner',
    );
    return sale;
  }

  testWidgets(
    'a return of 3 from a given and paid sale gives 300 back',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sale = await paidSale();
      await db.update('salesman_sales', {
        'released_at': DateTime.now().toIso8601String(),
        'given_at': DateTime.now().toIso8601String(),
      });
      await show(salesman(owner));
      await tapText('History');
      await tap(find.textContaining('Today'));
      await tap(find.textContaining('Omer').first);
      await tap(find.byTooltip('Sale options'));
      await tapText('Return');
      await type('salesman_return_qty', '3');
      await type('salesman_return_reason', 'Damaged');
      expect(find.text('Money back'), findsOneWidget);
      expect(find.text(formatMoney(br(300))), findsWidgets);
      await tap(find.byKey(const ValueKey('pickup_refund_CASH')));
      await tap(find.text('Return goods').last);
      await settle(60);
      final after = (await repo.book(userId: 'owner')).sale(sale);
      expect(after.returns.single.quantityMilliunits, 3000);
      expect(after.moneyBack, br(300));
      await page('returned');
    }),
  );

  testWidgets(
    'cancelling a paid sale asks how the money goes back',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sale = await paidSale();
      await show(salesman(owner));
      await tapText('Sosi');
      await tapText('Omer');
      await tap(find.byTooltip('Sale options'));
      await tapText('Cancel sale');
      expect(find.text('Money back'), findsOneWidget);
      await tapText('Back');
      final after = (await repo.book(userId: 'owner')).sale(sale);
      expect(after.isCancelled, isFalse);
      expect(after.paid, br(1000));
      expect(after.moneyBack, 0);
    }),
  );

  testWidgets(
    'Undo give keeps the money, and is gone after a return',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final sale = await paidSale();
      final now = DateTime.now().toIso8601String();
      await db.update('salesman_sales', {'released_at': now, 'given_at': now});
      Future<void> openSale() async {
        await show(salesman(owner));
        await tapText('History');
        await tap(find.textContaining('Today'));
        await tap(find.textContaining('Omer').first);
        await tap(find.byTooltip('Sale options'));
      }

      await openSale();
      await tapText('Undo give');
      await tap(find.text('Undo give').last);
      await settle(60);
      final row = (await db.query('salesman_sales')).single;
      expect(row['given_at'], isNull);
      expect((await repo.book(userId: 'owner')).sale(sale).paid, br(1000));

      await db.update('salesman_sales', {'given_at': now});
      await repo.returnGoods(
        sale,
        quantityMilliunits: 1000,
        reason: 'Damaged',
        refund: RefundWay.cash,
        userId: 'owner',
      );
      await openSale();
      expect(find.text('Undo give'), findsNothing);
    }),
  );

  testWidgets(
    'the menu follows the rights',
    (tester) => tester.runAsync(() async {
      t = tester;
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<List<String>> menu(User u) async {
        await show(
          MainScaffold(
            backend: NativeBackend(
              db: db,
              deviceId: 'device-1',
              users: SqfliteUserRepository(db),
            ),
            currentUser: u,
            onLogout: () {},
            isDarkMode: false,
            onToggleTheme: () {},
          ),
        );
        t.takeException();
        const names = ['Warehouse', 'Purchased', 'Salesman', 'Customers'];
        final shown = [
          for (final n in names)
            if (find.text(n).evaluate().isNotEmpty)
              (n, t.getTopLeft(find.text(n).first).dy),
        ]..sort((a, b) => a.$2.compareTo(b.$2));
        return [for (final s in shown) s.$1];
      }

      expect(await menu(owner), [
        'Warehouse',
        'Purchased',
        'Salesman',
        'Customers',
      ]);
      expect(await menu(seller), ['Salesman']);
      await menu(store);
      expect(find.byIcon(CupertinoIcons.briefcase), findsNothing);
    }),
  );

  test('the warehouse print builds', () async {
    final doc = await buildSalesmanGivePrint(
      SalesmanSale(
        id: 's',
        saleNo: 1,
        itemId: 'i',
        itemName: 'Sosi',
        unit: 'carton',
        customerId: 'c',
        customerName: 'Omer',
        quantityMilliunits: 50000,
        unitPriceMinorUnits: br(1000),
        createdAt: DateTime(2026, 12, 23),
      ),
    );
    expect(await doc.save(), isNotEmpty);
  });
}
