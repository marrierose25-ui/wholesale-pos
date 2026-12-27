import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/shell/phone_frame.dart';
import 'package:wholesale_pos_app/core/shell/refresh.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

import '../../helpers/sale_fixtures.dart';

/// A half-chosen sale is gone after leaving the POS; a sale with an item stays
/// until ↻ is pressed.
void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await db.insert('users', {
      'id': 'u-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': DateTime.now().toIso8601String(),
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
  tearDown(() => db.close());

  for (final size in const [Size(390, 844), Size(1280, 800)]) {
    testWidgets('leaving and ↻ at ${size.width.toInt()} wide', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final phone = size.width < 600;
      final navigator = GlobalKey<NavigatorState>();
      final sales = GlobalKey<SalesScreenState>();

      Future<void> frames([int n = 12]) async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await tester.pump(const Duration(milliseconds: 40));
        }
      }

      final storeField = find.byKey(const Key('pos_store_select'));
      Finder inStore(String text) =>
          find.descendant(of: storeField, matching: find.text(text));
      final customer = find.byKey(const Key('customer_search_field'));
      final search = find.byKey(const ValueKey('pos_search_store-1'));

      Future<void> chooseStore() async {
        await tester.tap(storeField);
        await frames();
        await tester.tap(find.text('Main Store').last);
        await frames(5);
      }

      Future<void> chooseCustomer() async {
        await tester.enterText(customer, 'Berari');
        await frames(5);
        await tester.tap(find.text('Berari').last);
        await frames(5);
      }

      Future<void> addSugar() async {
        await tester.enterText(
          find.descendant(of: search, matching: find.byType(TextField)),
          'Sugar',
        );
        await frames();
        await tester.tap(find.text('Super Sugar 1kg').last);
        await frames();
        if (phone) {
          await tester.tap(find.text('Done'));
          await frames();
        }
      }

      void expectEmpty(String after) {
        expect(inStore('Choose store'), findsOneWidget, reason: after);
        expect(customer, findsOneWidget, reason: after);
        expect(find.text('Super Sugar 1kg'), findsNothing, reason: after);
      }

      await tester.runAsync(() async {
        var tab = 1;
        late StateSetter setTab;
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navigator,
            home: StatefulBuilder(
              builder: (context, set) {
                setTab = set;
                final tabs = IndexedStack(
                  index: tab,
                  children: [
                    const SizedBox(),
                    SalesScreen(
                      key: sales,
                      saleRepository: SqfliteSaleRepository(db),
                      shiftRepository: SqfliteShiftRepository(db),
                      inventoryRepository: SqfliteInventoryRepository(db),
                      creditRepository: SqfliteCreditRepository(db),
                      deviceId: 'd-1',
                      currentUser: User(
                        id: 'u-1',
                        username: 'owner',
                        passwordHash: 'x',
                        salt: 'y',
                        role: 'OWNER',
                      ),
                      onSaleCompleted: () {},
                    ),
                  ],
                );
                if (!phone) return Scaffold(body: tabs);
                return PhoneFrame(
                  destinations: [
                    for (final key in ['a', 'pos', 'c', 'd', 'e', 'f'])
                      PhoneDestination(key, Icons.circle, 'tab $key'),
                  ],
                  shortcuts: const [],
                  selectedIndex: tab,
                  onSelect: (i) => set(() => tab = i),
                  username: 'owner',
                  child: tabs,
                );
              },
            ),
          ),
        );
        await frames();

        Future<void> otherTabAndBack() async {
          setTab(() => tab = 0);
          await frames(3);
          setTab(() => tab = 1);
          await frames(3);
        }

        Future<void> otherPageAndBack() async {
          navigator.currentState!.push(
            MaterialPageRoute<void>(builder: (_) => const Scaffold()),
          );
          await frames(20);
          navigator.currentState!.pop();
          await frames(20);
        }

        // A store and a customer, no item: a sync does not touch them.
        await chooseStore();
        await sales.currentState!.refresh();
        await frames(3);
        expect(inStore('Main Store'), findsOneWidget);
        await otherTabAndBack();
        expectEmpty('store only, other tab');

        await chooseStore();
        await chooseCustomer();
        await otherPageAndBack();
        expectEmpty('store and customer, other page');

        if (phone) {
          // The side menu lies over the page: looking into it leaves nothing.
          await chooseStore();
          await tester.tap(find.byKey(const ValueKey('phone_menu')));
          await frames(5);
          await tester.tap(find.byTooltip('Close menu'));
          await frames(5);
          expect(inStore('Main Store'), findsOneWidget);
          await otherTabAndBack();
        }

        // With an item it stays.
        await chooseStore();
        await addSugar();
        await chooseCustomer();
        await otherTabAndBack();
        await otherPageAndBack();
        expect(find.text('Super Sugar 1kg'), findsWidgets);
        expect(find.text('Berari'), findsWidgets);

        // ↻ asks once, and "Cancel" keeps the sale.
        final refresh = find.descendant(
          of: find.byType(RefreshButton),
          matching: find.byType(RoundIconButton),
        );
        await tester.tap(refresh);
        await frames();
        expect(find.text('Start this sale again?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await frames();
        expect(find.text('Super Sugar 1kg'), findsWidgets);
        await tester.tap(refresh);
        await frames();
        await tester.tap(find.widgetWithText(FilledButton, 'Refresh'));
        await frames(20);
        expectEmpty('↻ with an item');

        // Without an item it does not ask.
        await chooseStore();
        await tester.tap(refresh);
        await frames(20);
        expectEmpty('↻ without an item');
      });
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('↻ shows this device first, then what the others sent', (
    tester,
  ) async {
    var loads = 0;
    var asked = 0;
    addTearDown(() => fetchFromOtherDevices = null);
    Future<void> press() async {
      await tester.tap(find.byType(RoundIconButton));
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      MaterialApp(home: RefreshButton(onRefresh: () async => loads++)),
    );
    await press();
    expect(loads, 1);
    fetchFromOtherDevices = () async => ++asked == 1;
    await press();
    expect((asked, loads), (1, 3), reason: 'something came');
    await press();
    expect((asked, loads), (2, 4), reason: 'nothing came');
  });
}
