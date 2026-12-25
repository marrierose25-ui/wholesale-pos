import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

import '../../helpers/sale_fixtures.dart';

// Renders the POS at a real phone width so any RenderFlex overflow fails the
// test, and drives the single-screen "New Sale" checkout end to end against
// the real local repositories: store pick -> stocked product -> quantity ->
// payment -> reason -> Complete Sale. The recorded sale must land, deduct
// stock, and the shell's onSaleCompleted hand-off must fire.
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
    // The sale row has a FOREIGN KEY(device_id) REFERENCES devices(id), so the
    // device the POS posts against must exist or saveSale throws.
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
      productName: 'Super Sugar 1kg',
      unit: 'kg',
      sellingPriceMinorUnits: 50000,
    );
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

  testWidgets('POS lays out at phone width and completes a stocked sale', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    var completed = 0;
    var saleCount = 0;
    var totalMinorUnits = 0;
    var quantityText = '';
    var stockAfter = -1;

    // Pump real-time frames so async DB work + route animations advance
    // without pumpAndSettle (which hangs inside tester.runAsync).
    Future<void> pumpFrames([int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SalesScreen(
              saleRepository: SqfliteSaleRepository(db),
              shiftRepository: SqfliteShiftRepository(db),
              inventoryRepository: SqfliteInventoryRepository(db),
              creditRepository: SqfliteCreditRepository(db),
              deviceId: 'test-device',
              currentUser: owner,
              onSaleCompleted: () => completed++,
            ),
          ),
        ),
      );

      // The screen kicks off an async DB load (ensureActiveShift) in initState.
      await pumpFrames();

      // Round 3: the POS tab IS the single-screen New sale cart directly.
      expect(find.text('New sale'), findsOneWidget);
      expect(tester.takeException(), isNull); // main screen alone must fit

      // Step 1 — the selling store is mandatory.
      await tester.tap(find.byKey(const Key('pos_store_select')));
      await pumpFrames(10);
      await tester.tap(find.text('Main Store').last);
      await pumpFrames(5);

      // Step 2 — search and pick the stocked product; the catalogue price prefills.
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('pos_search_store-1')),
          matching: find.byType(TextField),
        ),
        'Sugar',
      );
      await pumpFrames(12);
      await tester.tap(find.text('Super Sugar 1kg').last);
      await pumpFrames(5);
      expect(find.textContaining('Main Store'), findsWidgets);

      // Quantity 2 at the prefilled 500.00 Br -> 1,000.00 Br total.
      await tester.enterText(
        find.descendant(
          of: find.byType(QtyStepper),
          matching: find.byType(TextField),
        ),
        '2',
      );
      await tester.pump();
      expect(find.text('1,000 Br'), findsWidgets);
      // Phone redesign (Dec 2026): the picked line is filled in a sheet.
      await tester.tap(find.text('Done'));
      await pumpFrames(10);

      // Pick Walk-in customer (Round 4: no default).
      await tester.enterText(
        find.byKey(const Key('customer_search_field')),
        'Berari',
      );
      await pumpFrames(5);
      await tester.tap(find.text('Berari').last);
      await pumpFrames(5);

      // Step 1 -> step 2.
      await tester.tap(find.text('Next: payment').last);
      await pumpFrames(5);

      // Tender + note before Complete sale.
      await tester.enterText(find.byKey(const Key('pos_cash')), '1000');
      await tester.pump();
      await tester.enterText(
        find.byKey(const Key('pos_note')),
        'Walk-in customer',
      );
      await tester.pump();
      await tester.tap(find.text('Complete sale').last);

      // The save runs as a real-time future on the screen. Poll for its row
      // INSIDE runAsync: awaiting sqflite only resolves on the real event
      // loop, and it must fully land (firing the shell hand-off) before we
      // leave runAsync - a real DB await afterwards hangs the fake zone.
      for (var i = 0; i < 60; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 20));
        final rows = await SqfliteSaleRepository(db).getSales();
        if (rows.isNotEmpty) {
          saleCount = rows.length;
          totalMinorUnits = rows.single.totalMinorUnits;
          quantityText = rows.single.items.single.quantityText;
          final stock = await db.query(
            'store_inventory',
            columns: ['on_hand_milliunits'],
            where: 'store_id = ? AND product_id = ?',
            whereArgs: ['store-1', 'prod-1'],
          );
          stockAfter = stock.single['on_hand_milliunits'] as int;
          break;
        }
      }
    });

    // The sale was recorded, stock deducted (100 units - 2 = 98), and the
    // hand-off to the register tab fired.
    expect(completed, 1);
    expect(saleCount, 1);
    expect(totalMinorUnits, 100000); // 2 x Br 500 in minor units
    expect(quantityText, '2 kg');
    expect(stockAfter, 98000);

    // No layout/paint exception was recorded.
    expect(tester.takeException(), isNull);
  });
}
