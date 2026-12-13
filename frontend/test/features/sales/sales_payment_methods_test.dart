import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

import '../../helpers/sale_fixtures.dart';

// Walkthrough coverage for the single-screen New Sale checkout: the form
// must stay usable above the on-screen keyboard, cash/bank tenders split
// the bill with any remainder recorded as customer credit, and the split
// persists as sale_payments rows — a loan portion collects nothing toward
// the register's cash.
void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'test-device',
      'name': 'Till',
      'platform': 'Windows',
    });
    // Inventory-only selling: the sale needs a stocked product in a
    // POS-enabled store, both in SQLite (deduction) and in the catalogue
    // lookup the form searches.
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      storeName: 'Main Store',
      productName: 'Sugar',
      unit: 'piece',
      sellingPriceMinorUnits: 50000,
    );
    // A credit customer for loan sales to land on.
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Almaz Trading',
      'phone': '0911000000',
      'notes': null,
      'created_at': now,
      'updated_at': null,
      'deleted_at': null,
    });
  });

  tearDown(() async {
    await db.close();
  });

  final owner = User(
    id: 'u-1',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  final inventory = FakePosInventoryRepository()
    ..stores = [PosSellableStore(id: 'store-1', name: 'Main Store')]
    ..results['store-1'] = [
      PosInventoryProductMatch(
        product: Product(
          id: 'prod-1',
          name: 'Sugar',
          code: '',
          unit: 'piece',
          sellingPriceMinorUnits: 50000,
          boughtPriceMinorUnits: 0,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
        storeId: 'store-1',
        storeName: 'Main Store',
        onHandMilliunits: 100000,
      ),
    ];

  Widget host() => MaterialApp(
    home: Scaffold(
      body: SalesScreen(
        saleRepository: SqfliteSaleRepository(db),
        shiftRepository: SqfliteShiftRepository(db),
        inventoryRepository: inventory,
        creditRepository: SqfliteCreditRepository(db),
        deviceId: 'test-device',
        currentUser: owner,
        onSaleCompleted: () {},
      ),
    ),
  );

  Future<void> pumpFrames(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  /// Opens the checkout and fills it through the reason field, stopping
  /// before the tender fields so each test chooses its own split.
  Future<void> openFilledForm(WidgetTester tester) async {
    await tester.tap(find.byIcon(CupertinoIcons.plus));
    await pumpFrames(tester, 8);
    // Store.
    await tester.tap(find.byIcon(CupertinoIcons.house).first);
    await pumpFrames(tester, 10);
    await tester.tap(find.text('Main Store').last);
    await pumpFrames(tester, 8);
    // Product: qty 2 at Br 500 -> Br 1,000.00 total.
    await tester.tap(find.text('Select Item').first);
    await pumpFrames(tester, 10);
    await tester.tap(find.text('Sugar').last);
    await pumpFrames(tester, 3);
    await tester.enterText(
      find.widgetWithText(TextField, '0.0').first,
      '2',
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Price').first,
      '500',
    );
    await tester.pump();
  }

  /// Advances from step 1 (store/items/customer) to step 2 (payment).
  Future<void> nextStep(WidgetTester tester) async {
    await tester.tap(find.text('Next'));
    await pumpFrames(tester, 5);
  }

  /// Enters cash/bank tender amounts (major units, e.g. '400' = Br 400),
  /// fills the reason and taps Complete Sale, polling until the sale lands.
  Future<void> tenderAndPost(
    WidgetTester tester, {
    String? cash,
    String? bank,
    required String reason,
  }) async {
    await nextStep(tester);
    if (cash != null) {
      await tester.enterText(
        find.widgetWithText(TextField, 'Cash received'),
        cash,
      );
    }
    if (bank != null) {
      await tester.enterText(
        find.widgetWithText(TextField, 'Bank transfer'),
        bank,
      );
    }
    await tester.pump();
    await tester.enterText(
      find.widgetWithText(TextField, 'Why is this sale being recorded?'),
      reason,
    );
    await tester.pump();
    await tester.tap(find.text('Complete Sale'));
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
      final rows = await SqfliteSaleRepository(db).getSales();
      if (rows.isNotEmpty) return;
    }
  }

  testWidgets('the checkout and Complete Sale stay above the keyboard', (
    tester,
  ) async {
    // A tall phone with a 320px soft keyboard.
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await nextStep(tester);

      // Top edge of the keyboard.
      final keyboardTop = 844.0 - 320.0;

      // The post bar is pinned above the keyboard; scroll the reason field
      // into view and confirm it is not buried either.
      await tester.ensureVisible(
        find.widgetWithText(TextField, 'Why is this sale being recorded?'),
      );
      await pumpFrames(tester, 3);
      expect(
        tester
            .getRect(
              find.widgetWithText(
                TextField,
                'Why is this sale being recorded?',
              ),
            )
            .bottom,
        lessThanOrEqualTo(keyboardTop),
      );
      expect(
        tester.getRect(find.text('Complete Sale')).bottom,
        lessThanOrEqualTo(keyboardTop),
      );

      // The split-tender fields are offered before posting: cash and bank
      // inputs plus the computed loan remainder.
      expect(find.text('Cash received'), findsOneWidget);
      expect(find.text('Bank transfer'), findsOneWidget);
      expect(find.text('Loan'), findsWidgets);
    });

    expect(tester.takeException(), isNull);
  });

  testWidgets('posting is blocked until a reason is entered', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await nextStep(tester);

      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Complete Sale'),
            )
            .onPressed,
        isNull,
      );
      expect(find.text('Enter a reason for this sale.'), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, 'Why is this sale being recorded?'),
        'reason',
      );
      await tester.pump();
      expect(find.text('Enter a reason for this sale.'), findsNothing);
    });

    expect(tester.takeException(), isNull);
  });

  testWidgets('a Bank sale is saved separately and does not increase register cash', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Sale? saved;
    Shift? shift;
    Map<String, int>? snapshot;
    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await tenderAndPost(
        tester,
        bank: '1000',
        reason: 'Bank transfer receipt',
      );

      final rows = await SqfliteSaleRepository(db).getSales();
      saved = rows.isEmpty ? null : rows.single;
      // Real SQLite calls must stay inside runAsync — outside it the test
      // body runs in FakeAsync and the ffi isolate can never answer.
      shift = await SqfliteShiftRepository(db).getActiveShift();
      snapshot = await SqfliteShiftRepository(db)
          .getRegisterSnapshot(DateRange.today());
    });

    expect(saved, isNotNull);
    expect(saved!.paymentMethod, 'BANK');
    expect(saved!.items.single.productId, 'prod-1');
    expect(saved!.items.single.stockStoreId, 'store-1');
    expect(shift, isNotNull);
    expect(snapshot!['today_bank_sales'], saved!.totalMinorUnits);
    expect(snapshot!['balance'], 0); // Bank takings do not become drawer cash.
    expect(tester.takeException(), isNull);
  });

  testWidgets('a Loan sale saves with no change and the reason on the line', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Sale? saved;
    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      // No tenders entered: the whole Br 1,000 becomes customer credit.
      // Walk-in is preselected on step 1 — open the picker and switch to
      // the named debtor before advancing to payment.
      await tester.tap(find.text('Walk-in Customer'));
      await pumpFrames(tester, 10);
      await tester.tap(find.text('Almaz Trading').last);
      await pumpFrames(tester, 5);
      await tenderAndPost(
        tester,
        reason: 'Monthly customer account',
      );

      final rows = await SqfliteSaleRepository(db).getSales();
      saved = rows.isEmpty ? null : rows.single;
    });

    expect(saved, isNotNull);
    expect(saved!.paymentMethod, 'LOAN');
    expect(saved!.customerId, 'cust-1');
    // Loan settles for exactly the total: nothing tendered, nothing given back.
    expect(saved!.amountPaidMinorUnits, saved!.totalMinorUnits);
    expect(saved!.changeMinorUnits, 0);
    expect(saved!.totalMinorUnits, 100000); // 2 x Br 500
    // The reason rides on the first line's notes, which syncs without a
    // schema change.
    expect(saved!.items.single.notes, 'Monthly customer account');

    expect(tester.takeException(), isNull);
  });
}
