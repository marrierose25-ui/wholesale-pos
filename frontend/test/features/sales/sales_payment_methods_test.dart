import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/pickers/pickers.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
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

  /// Fills the embedded New sale form through store/item/qty, stopping
  /// before the payment step so each test chooses its own split.
  Future<void> openFilledForm(WidgetTester tester) async {
    // Store.
    await tester.tap(find.byKey(const Key('pos_store_select')));
    await pumpFrames(tester, 10);
    await tester.tap(find.text('Main Store').last);
    await pumpFrames(tester, 8);
    // Product: qty 2 at Br 500 -> Br 1,000.00 total.
    await tester.enterText(
      find.descendant(
        of: find.byKey(const ValueKey('pos_search_store-1')),
        matching: find.byType(TextField),
      ),
      'Sugar',
    );
    await pumpFrames(tester, 12);
    await tester.tap(find.text('Sugar').last);
    await pumpFrames(tester, 5);
    await tester.enterText(
      find.descendant(
        of: find.byType(QtyStepper),
        matching: find.byType(TextField),
      ),
      '2',
    );
    await tester.pump();
    // Phone redesign (Dec 2026): the picked line is filled in a sheet.
    if (find.text('Done').evaluate().isNotEmpty) {
      await tester.tap(find.text('Done'));
      await pumpFrames(tester, 10);
    }
    // Pick Walk-in customer so the form is complete (no default).
    await tester.enterText(
      find.byKey(const Key('customer_search_field')),
      'Berari',
    );
    await pumpFrames(tester, 5);
    await tester.tap(find.text('Berari').last);
    await pumpFrames(tester, 5);
  }

  /// Advances from step 1 (store/items/customer) to step 2 (payment).
  Future<void> nextStep(WidgetTester tester) async {
    await tester.tap(find.text('Next: payment').last);
    await pumpFrames(tester, 5);
  }

  /// Enters cash/bank tender amounts (major units, e.g. '400' = Br 400),
  /// fills the note and taps Complete sale, polling until the sale lands.
  Future<void> tenderAndPost(
    WidgetTester tester, {
    String? cash,
    String? bank,
    required String reason,
  }) async {
    await nextStep(tester);
    if (cash != null) {
      await tester.enterText(find.byKey(const Key('pos_cash')), cash);
    }
    if (bank != null) {
      await tester.enterText(find.byKey(const Key('pos_bank')), bank);
    }
    await tester.pump();
    await tester.enterText(find.byKey(const Key('pos_note')), reason);
    await tester.pump();
    await tester.tap(find.text('Complete sale').last);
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

      // The post bar is pinned above the keyboard; scroll the note field
      // into view and confirm it is not buried either.
      await tester.ensureVisible(find.byKey(const Key('pos_note')));
      await pumpFrames(tester, 3);
      expect(
        tester.getRect(find.byKey(const Key('pos_note'))).bottom,
        lessThanOrEqualTo(keyboardTop),
      );
      expect(
        tester.getRect(find.text('Complete sale').last).bottom,
        lessThanOrEqualTo(keyboardTop),
      );

      // The split-tender fields are offered before posting: cash and bank
      // inputs plus the computed credit remainder.
      expect(find.byKey(const Key('pos_cash')), findsOneWidget);
      expect(find.byKey(const Key('pos_bank')), findsOneWidget);
      expect(find.text('On loan'), findsWidgets);
    });

    expect(tester.takeException(), isNull);
  });

  testWidgets('posting is blocked until a reason is entered', (
    tester,
  ) async {
    // Wide layout renders the summary side card containing the blocker hint
    // alongside Complete sale (on phone only bottomBar is rendered).
    tester.view.physicalSize = const Size(960, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await nextStep(tester);

      // Note is optional, so posting is blocked when leaving money
      // on credit for a walk-in customer (no saved customer selected).
      await tester.enterText(find.byKey(const Key('pos_cash')), '0');
      await tester.pump();

      expect(
        tester
            .widget<BusyButton>(
              find.widgetWithText(BusyButton, 'Complete sale').last,
            )
            .onPressed,
        isNull,
      );
      final blocker = find.textContaining('Berari pays in full');
      // The fixed caption under "On credit" plus the blocker itself.
      expect(blocker, findsNWidgets(2));

      // Cover the bill with cash to clear the blocker; the caption stays.
      await tester.enterText(find.byKey(const Key('pos_cash')), '1000');
      await tester.pump();
      expect(blocker, findsOneWidget);
      expect(find.byKey(const Key('pos_berari_caption')), findsOneWidget);
      expect(
        tester
            .widget<BusyButton>(
              find.widgetWithText(BusyButton, 'Complete sale').last,
            )
            .onPressed,
        isNotNull,
      );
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
        cash: '0',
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

  testWidgets('a Bank sale waits for its bank and an edit keeps it', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    bankListLoader = () async => ['CBE', 'Awash'];
    addTearDown(() => bankListLoader = null);
    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await nextStep(tester);
      await tester.enterText(find.byKey(const Key('pos_bank')), '1000');
      await pumpFrames(tester, 3);
      await tester.tap(find.text('Complete sale').last);
      await pumpFrames(tester, 10);
      final repo = SqfliteSaleRepository(db);
      expect(await repo.getSales(), isEmpty);
      await tester.ensureVisible(find.byKey(const Key('bank_picker')));
      await tester.tap(find.byKey(const Key('bank_picker')));
      await pumpFrames(tester);
      await tester.tap(find.text('Awash').last);
      await pumpFrames(tester);
      await tester.tap(find.text('Complete sale').last);
      for (var i = 0; i < 60 && (await repo.getSales()).isEmpty; i++) {
        await pumpFrames(tester, 1);
      }
      final sale = (await repo.getSales()).single;
      expect(sale.payments.single.bankName, 'Awash');

      Future<String?> edited(String? bank) async {
        final now = (await repo.getSales()).single;
        await repo.editSale(
          SaleEdit(
            saleId: now.id,
            expectedRevision: now.editCount,
            newLines: const [
              SaleEditLine(
                productId: 'prod-1',
                unitIndex: 0,
                quantityMilliunits: 2000,
                unitPriceMinorUnits: 50000,
              ),
            ],
            newPayments: SalePaymentSplit(
              cash: 40000,
              bank: 60000,
              loan: 0,
              bankName: bank,
            ),
            kind: 'PAYMENTS',
          ),
          userId: 'u-1',
        );
        final after = (await repo.getSales()).single;
        return after.payments.singleWhere((p) => p.method == 'BANK').bankName;
      }

      expect(await edited(null), 'Awash');
      expect(await edited('CBE'), 'CBE');
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('a sale goes into two banks and an edit keeps both', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    bankListLoader = () async => ['CBE', 'Awash'];
    addTearDown(() => bankListLoader = null);
    await tester.runAsync(() async {
      Future<void> choose(String field, String bank) async {
        await tester.ensureVisible(find.byKey(Key(field)));
        await tester.tap(find.byKey(Key(field)));
        await pumpFrames(tester);
        await tester.tap(find.text(bank).last);
        await pumpFrames(tester);
      }

      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await nextStep(tester);
      await tester.enterText(find.byKey(const Key('pos_bank')), '600');
      await pumpFrames(tester, 3);
      await choose('bank_picker', 'Awash');
      await tester.ensureVisible(find.byKey(const Key('bank_add')));
      await tester.tap(find.byKey(const Key('bank_add')));
      await pumpFrames(tester);
      await tester.enterText(find.byKey(const Key('bank_amount_1')), '400');
      await pumpFrames(tester, 3);
      // Without its bank the second part cannot be saved.
      final repo = SqfliteSaleRepository(db);
      await tester.tap(find.text('Complete sale').last);
      await pumpFrames(tester, 10);
      expect(await repo.getSales(), isEmpty);
      await choose('bank_picker_1', 'CBE');
      await tester.tap(find.text('Complete sale').last);
      for (var i = 0; i < 60 && (await repo.getSales()).isEmpty; i++) {
        await pumpFrames(tester, 1);
      }
      Future<Map<String?, int>> banks() async => {
        for (final p in (await repo.getSales()).single.payments)
          if (p.method == 'BANK') p.bankName: p.amountMinorUnits,
      };
      expect(await banks(), {'Awash': 60000, 'CBE': 40000});

      final sale = (await repo.getSales()).single;
      await repo.editSale(
        SaleEdit(
          saleId: sale.id,
          expectedRevision: sale.editCount,
          newLines: const [
            SaleEditLine(
              productId: 'prod-1',
              unitIndex: 0,
              quantityMilliunits: 1000,
              unitPriceMinorUnits: 90000,
            ),
          ],
          newPayments: const SalePaymentSplit(cash: 0, bank: 90000, loan: 0),
          kind: 'ITEMS',
        ),
        userId: 'u-1',
      );
      expect(await banks(), {'Awash': 60000, 'CBE': 30000});
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('the second bank box stays while its amount is typed', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    bankListLoader = () async => ['CBE', 'Awash'];
    addTearDown(() => bankListLoader = null);

    await tester.runAsync(() async {
      await tester.pumpWidget(host());
      await pumpFrames(tester);
      await openFilledForm(tester);
      await nextStep(tester);
      await tester.enterText(find.byKey(const Key('pos_bank')), '600');
      await pumpFrames(tester, 3);
      await tester.ensureVisible(find.byKey(const Key('bank_add')));
      await tester.tap(find.byKey(const Key('bank_add')));
      await pumpFrames(tester);
      final box = find.byKey(const Key('bank_amount_1'));
      for (final typed in ['4', '400.', '.', '1.2.3', '4,00', '400 ']) {
        await tester.enterText(box, typed);
        await pumpFrames(tester, 2);
        expect(box, findsOneWidget, reason: 'typed "$typed"');
      }
    });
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
      // Tap Change on CustomerTypeAhead to switch to the named debtor.
      // Phone redesign (Dec 2026): customer and store are one line first.
      await tester.tap(find.text('Change'));
      await pumpFrames(tester, 3);
      await tester.tap(find.byKey(const Key('customer_change')));
      await pumpFrames(tester, 3);
      await tester.enterText(
        find.descendant(
          of: find.byType(CustomerTypeAhead),
          matching: find.byType(TextField),
        ),
        'Almaz',
      );
      await pumpFrames(tester, 10);
      // "+ New customer" starts with the name already typed.
      await tester.tap(find.text('+ New customer').last);
      await pumpFrames(tester, 5);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Almaz'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel').last);
      await pumpFrames(tester, 5);
      await tester.enterText(
        find.descendant(
          of: find.byType(CustomerTypeAhead),
          matching: find.byType(TextField),
        ),
        'Almaz',
      );
      await pumpFrames(tester, 10);
      await tester.tap(find.text('Almaz Trading').last);
      await pumpFrames(tester, 5);
      await tenderAndPost(
        tester,
        cash: '0',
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
