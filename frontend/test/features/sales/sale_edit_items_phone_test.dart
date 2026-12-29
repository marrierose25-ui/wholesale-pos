import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_edit_items_screen.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';

import '../../helpers/sale_fixtures.dart';

class _Sales implements SaleRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The test font's letters are twice as wide as the app's.
  setUpAll(
    () =>
        (FontLoader('Outfit')
              ..addFont(rootBundle.load('assets/fonts/Outfit-Medium.ttf')))
            .load(),
  );
  final now = DateTime(2026, 12, 29);

  PosInventoryProductMatch match(String id, String name, {bool packs = false}) =>
      PosInventoryProductMatch(
        product: Product(
          id: id,
          name: name,
          code: '',
          unit: 'carton',
          sellingPriceMinorUnits: 120000,
          packUnits: packs
              ? const [ProductPackUnit(unit: 'piece', factorMilliunits: 12000)]
              : const [],
          createdAt: now,
          updatedAt: now,
        ),
        storeId: 'store-1',
        storeName: 'Store',
        onHandMilliunits: 90000,
      );

  testWidgets('phone: items are changed in the table, above the keyboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final inventory = FakePosInventoryRepository()
      ..results['store-1'] = [match('sugar', 'Sugar')];
    await tester.pumpWidget(
      MaterialApp(
        home: SaleEditItemsScreen(
          sale: Sale(
            id: 's',
            receiptNumber: 'R-1',
            cashierId: 'u',
            deviceId: 'd',
            shiftId: 'sh',
            subtotalMinorUnits: 240000,
            discountMinorUnits: 0,
            totalMinorUnits: 240000,
            amountPaidMinorUnits: 240000,
            changeMinorUnits: 0,
            createdAt: now,
            items: [
              SaleItem(
                id: 'i',
                saleId: 's',
                productId: 'sugar',
                stockStoreId: 'store-1',
                productNameSnapshot: 'Sugar',
                unitPriceSnapshotMinorUnits: 120000,
                quantityText: '2 carton',
                billingQuantityMilliunits: 2000,
                unitFactorMilliunits: 1000,
                lineDiscountMinorUnits: 0,
                lineTotalMinorUnits: 240000,
              ),
            ],
          ),
          deps: SaleScreensDeps(
            sales: _Sales(),
            currentUser: User(
              id: 'u',
              username: 'owner',
              passwordHash: 'x',
              salt: 'y',
              role: 'OWNER',
            ),
            inventory: inventory,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Finder boxes(int line) => find.descendant(
      of: find.byType(PhoneLine).at(line),
      matching: find.byType(TextField),
    );
    FocusNode focus(Finder field) => tester.widget<TextField>(field).focusNode!;
    final search = find.byKey(const Key('item_search_field'));

    await tester.enterText(boxes(0).first, '3');
    await tester.pumpAndSettle();
    expect(find.text('was 2,400'), findsOneWidget);
    // The bar is for typing: without a keyboard it is not there.
    expect(find.text('Next item'), findsNothing);

    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pumpAndSettle();
    final next = find.text('Next item');
    expect(tester.getRect(next).bottom, lessThanOrEqualTo(740 - 280));
    expect(find.text('1 item\n3,600'), findsOneWidget);

    await tester.tap(next);
    await tester.pumpAndSettle();
    expect(focus(search).hasFocus, isTrue);
    expect(next, findsNothing);

    // An item with more units asks for its unit in the row, then the cursor
    // is in its quantity.
    inventory.results['store-1'] = [match('oil', 'Oil', packs: true)];
    await tester.enterText(search, 'Oil');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('item_search_result_0')));
    await tester.pumpAndSettle();
    expect(find.text('Pick the unit of Oil to go on.'), findsWidgets);
    expect(boxes(1), findsNothing);
    await tester.tap(find.text('piece'));
    await tester.pumpAndSettle();
    expect(focus(boxes(1).first).hasFocus, isTrue);
    expect(find.byType(KitDialog), findsNothing);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(focus(boxes(1).first).hasFocus, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone: a long price fits its box on the smallest phone', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final price = TextEditingController(text: '8500');
    addTearDown(price.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PhoneLines(
            lines: [
              PhoneLine(
                number: 1,
                name: 'Oil',
                unit: const SizedBox(),
                qty: const SizedBox(),
                price: KitTextField(controller: price, numeric: true),
                total: '1',
                trailing: const SizedBox(),
              ),
            ],
          ),
        ),
      ),
    );
    final field = tester.state<EditableTextState>(find.byType(EditableText));
    double size() => field.widget.style.fontSize!;
    expect(size(), 14);

    for (final text in ['103806.5', '1245678.55']) {
      await tester.enterText(find.byType(TextField), text);
      await tester.pumpAndSettle();
      expect(size(), inInclusiveRange(8.4, 13.99));
      expect(field.renderEditable.maxScrollExtent, 0, reason: text);
    }
  });
}
