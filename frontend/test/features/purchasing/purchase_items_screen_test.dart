import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/catalog.dart';

import 'package:wholesale_pos_app/features/purchasing/purchase_items_screen.dart';

final _now = DateTime(2026, 1, 1);

Product _product(
  String id,
  String name, {
  String unit = 'Pc',
  String code = '',
}) =>
    Product(
      id: id,
      name: name,
      code: code,
      unit: unit,
      sellingPriceMinorUnits: 1000,
      boughtPriceMinorUnits: 600,
      createdAt: _now,
      updatedAt: _now,
    );

List<Product> _catalogue() => [
      _product('p1', 'Flour 25kg', unit: 'Bag', code: 'FLR-25'),
      _product('p2', 'Sugar 1kg', unit: 'Kg', code: 'SUG-1'),
      _product('p3', 'Cooking Oil 5L', unit: 'Bottle', code: 'OIL-5'),
    ];

Widget _wrap(List<Product> products) => MaterialApp(
      home: PurchaseItemsScreen(products: products),
    );

final _searchField = find.byKey(const Key('product_picker_search'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void phoneScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  Future<void> pump(WidgetTester tester, [List<Product>? products]) async {
    await tester.pumpWidget(_wrap(products ?? _catalogue()));
    await tester.pumpAndSettle();
  }

  PurchaseItemsScreenState state(WidgetTester tester) =>
      tester.state<PurchaseItemsScreenState>(
        find.byType(PurchaseItemsScreen),
      );

  int rowCount(WidgetTester tester) => state(tester).rows.length;

  testWidgets('starts with exactly one empty row', (tester) async {
    phoneScreen(tester);
    await pump(tester);

    expect(find.text('Purchase Items'), findsOneWidget);
    expect(find.text('Select Item'), findsOneWidget);
    expect(find.text('0.0'), findsOneWidget);
    expect(find.text('Price'), findsOneWidget);
    expect(find.text('Add Item'), findsOneWidget);
    // No row total on an empty row.
    expect(find.textContaining('Br'), findsNothing);
    expect(rowCount(tester), 1);
  });

  testWidgets('Add Item appends exactly one blank row per tap', (
    tester,
  ) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Add Item'));
    await tester.pumpAndSettle();
    expect(rowCount(tester), 2);
    expect(find.text('Select Item'), findsNWidgets(2));

    await tester.tap(find.text('Add Item'));
    await tester.pumpAndSettle();
    expect(rowCount(tester), 3);
    expect(find.text('Select Item'), findsNWidgets(3));
  });

  testWidgets('rows keep independent quantity and price values', (
    tester,
  ) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Add Item'));
    await tester.pumpAndSettle();

    final qtyFields = find.byType(TextField);
    // Row 1 = fields 0 (qty) and 1 (price); row 2 = fields 2 and 3.
    await tester.enterText(qtyFields.at(0), '2');
    await tester.enterText(qtyFields.at(1), '10.50');
    await tester.enterText(qtyFields.at(2), '1.5');
    await tester.enterText(qtyFields.at(3), '20');
    await tester.pumpAndSettle();

    final rows = state(tester).rows;
    expect(rows[0].quantity.text, '2');
    expect(rows[0].price.text, '10.50');
    expect(rows[1].quantity.text, '1.5');
    expect(rows[1].price.text, '20');
  });

  testWidgets('search filters real products and selection keeps id and unit', (
    tester,
  ) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();

    // All catalogue products are listed before typing.
    expect(find.text('Flour 25kg'), findsOneWidget);
    expect(find.text('Sugar 1kg'), findsOneWidget);
    expect(find.text('Cooking Oil 5L'), findsOneWidget);

    await tester.enterText(_searchField, 'sugar');
    await tester.pumpAndSettle();
    expect(find.text('Sugar 1kg'), findsOneWidget);
    expect(find.text('Flour 25kg'), findsNothing);
    expect(find.text('Cooking Oil 5L'), findsNothing);

    await tester.tap(find.text('Sugar 1kg'));
    await tester.pumpAndSettle();

    // Sheet closed; the row shows the product name.
    expect(find.text('Sugar 1kg'), findsOneWidget);
    final row = state(tester).rows.single;
    expect(row.productId, 'p2');
    expect(row.unit, 'Kg');
  });

  testWidgets('empty search shows a no-results state', (tester) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.enterText(_searchField, 'zzzz');
    await tester.pumpAndSettle();

    expect(find.text('No matching products'), findsOneWidget);
  });

  testWidgets('quantity and price drive the row total with exact math', (
    tester,
  ) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.enterText(_searchField, 'oil');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cooking Oil 5L'));
    await tester.pumpAndSettle();

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '2'); // quantity
    await tester.enterText(fields.at(1), '10.50'); // price
    await tester.pumpAndSettle();

    // 2 x 10.50 = 21.00 Br — MoneyUtils.formatBr output.
    expect(find.text('21.00 Br'), findsOneWidget);
  });

  testWidgets('incomplete rows show no total', (tester) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour 25kg'));
    await tester.pumpAndSettle();

    // Product picked but quantity/price still empty.
    expect(find.textContaining('Br'), findsNothing);

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '2');
    await tester.pumpAndSettle();
    // Quantity alone is not enough — price still missing.
    expect(find.textContaining('Br'), findsNothing);

    await tester.enterText(fields.at(1), 'abc');
    await tester.pumpAndSettle();
    expect(find.textContaining('Br'), findsNothing);
  });

  testWidgets('many rows scroll vertically without overflow at 393x852', (
    tester,
  ) async {
    phoneScreen(tester);
    await pump(tester);

    for (var i = 0; i < 8; i++) {
      await tester.tap(find.text('Add Item'));
      await tester.pumpAndSettle();
    }
    expect(rowCount(tester), 9);

    // The Add Item button sits below the last row inside the scroll view.
    await tester.scrollUntilVisible(
      find.text('Add Item'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('row fields scroll horizontally to reveal totals', (
    tester,
  ) async {
    phoneScreen(tester);
    await pump(tester);

    await tester.tap(find.text('Select Item'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Flour 25kg'));
    await tester.pumpAndSettle();

    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), '3');
    await tester.enterText(fields.at(1), '5');
    await tester.pumpAndSettle();

    // 3 x 5.00 = 15.00 Br; the total column starts partially off-screen.
    final total = find.text('15.00 Br');
    expect(total, findsOneWidget);

    // Drag the horizontal row strip to reveal the total column.
    await tester.drag(
      find.byType(SingleChildScrollView).at(1),
      const Offset(-160, 0),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
