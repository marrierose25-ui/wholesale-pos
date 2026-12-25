import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

import '../../helpers/sale_fixtures.dart';

// Small-phone guard for the single-screen New Sale checkout in light and
// dark mode: on a 320x568 device with the soft keyboard open, the post bar
// must stay above the keyboard and no RenderFlex may overflow.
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
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      storeName: 'Main Store',
      productName: 'Super Sugar 1kg Bulk Carton',
      unit: 'kg',
      sellingPriceMinorUnits: 455000,
    );
  });

  tearDown(() async {
    AppDesign.setMode(Brightness.dark);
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
          name: 'Super Sugar 1kg Bulk Carton',
          code: '',
          unit: 'kg',
          sellingPriceMinorUnits: 455000,
          boughtPriceMinorUnits: 0,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
        storeId: 'store-1',
        storeName: 'Main Store',
        onHandMilliunits: 1000000,
      ),
    ];

  Future<void> pumpFrames(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';

    testWidgets('New Sale checkout fits a 320px phone with keyboard ($mode)', (
      tester,
    ) async {
      const height = 568.0;
      const keyboard = 260.0;
      const keyboardTop = height - keyboard;

      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: keyboard);
      addTearDown(tester.view.reset);
      AppDesign.setMode(brightness);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: brightness == Brightness.dark
                ? AppTheme.dark()
                : AppTheme.light(),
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
          ),
        );
        await pumpFrames(tester);

        // Store + product + quantity so the form is fully populated.
        await tester.ensureVisible(find.byKey(const Key('pos_store_select')));
        await pumpFrames(tester, 3);
        await tester.tap(find.byKey(const Key('pos_store_select')));
        await pumpFrames(tester, 10);
        await tester.tap(find.text('Main Store').last);
        await pumpFrames(tester, 5);
        await tester.ensureVisible(
          find.byKey(const ValueKey('pos_search_store-1')),
        );
        await pumpFrames(tester, 3);
        await tester.enterText(
          find.descendant(
            of: find.byKey(const ValueKey('pos_search_store-1')),
            matching: find.byType(TextField),
          ),
          'Sugar',
        );
        await pumpFrames(tester, 12);
        await tester.tap(find.text('Super Sugar 1kg Bulk Carton').last);
        await pumpFrames(tester, 5);
        await tester.enterText(
          find.descendant(
            of: find.byType(QtyStepper),
            matching: find.byType(TextField),
          ),
          '500',
        );
        await tester.pump();
        // Phone redesign (Dec 2026): the picked line is filled in a sheet.
        expect(
          tester.getRect(find.text('Done')).bottom,
          lessThanOrEqualTo(keyboardTop),
          reason: 'Done is behind the keyboard ($mode)',
        );
        await tester.tap(find.text('Done'));
        await pumpFrames(tester, 10);

        // Pick Walk-in customer (Round 4: no default).
        await tester.ensureVisible(
          find.byKey(const Key('customer_search_field')),
        );
        await pumpFrames(tester, 3);
        await tester.enterText(
          find.byKey(const Key('customer_search_field')),
          'Berari',
        );
        await pumpFrames(tester, 5);
        await tester.tap(find.text('Berari').last);
        await pumpFrames(tester, 5);

        // Step 1 -> step 2: payment and note live on the second screen.
        await tester.tap(find.text('Next: payment').last);
        await pumpFrames(tester, 5);

        // The pinned post bar must clear the keyboard.
        expect(
          tester.getRect(find.text('Complete sale').last).bottom,
          lessThanOrEqualTo(keyboardTop),
          reason: 'Complete sale is behind the keyboard ($mode)',
        );

        // Scroll to the note field and type into it.
        await tester.ensureVisible(find.byKey(const Key('pos_note')));
        await pumpFrames(tester, 3);
        await tester.enterText(
          find.byKey(const Key('pos_note')),
          'Monthly customer account',
        );
        await tester.pump();
        expect(
          tester.getRect(find.byKey(const Key('pos_note'))).bottom,
          lessThanOrEqualTo(keyboardTop),
          reason: 'note field is behind the keyboard ($mode)',
        );
      });

      expect(tester.takeException(), isNull, reason: 'overflow ($mode)');
    });
  }
}
