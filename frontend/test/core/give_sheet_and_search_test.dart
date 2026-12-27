import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/pickers/item_search_row.dart';
import 'package:wholesale_pos_app/core/take/take_widgets.dart';

void main() {
  testWidgets('search results stay above the keyboard and scroll', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 350);
    addTearDown(tester.view.reset);
    String? picked;
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: Align(alignment: Alignment.topCenter, child: SizedBox(width: 360, child: ItemSearchRow<String>(
        search: (_) async => [
          for (var i = 0; i < 20; i++)
            ItemSearchResult(value: 'Item $i', title: 'Item $i', subtitle: 'Stock'),
        ],
        onPicked: (v) => picked = v,
      ))),
    )));
    await tester.enterText(find.byKey(const Key('item_search_field')), 'Item');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    final panel = find.byType(ListView).last;
    expect(tester.getBottomRight(panel).dy, lessThanOrEqualTo(450));
    await tester.scrollUntilVisible(find.byKey(const ValueKey('item_search_result_19')),
      250, scrollable: find.descendant(of: panel, matching: find.byType(Scrollable)));
    await tester.tap(find.byKey(const ValueKey('item_search_result_19')));
    expect(picked, 'Item 19');
  });

  testWidgets('empty give quantity keeps the sheet open', (tester) async {
    var confirmed = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(
      builder: (context) => TextButton(
        onPressed: () => showTakeQuantitySheet(context, title: 'Give sugar',
          unitLabel: 'carton', maxMilli: 10000,
          onConfirm: (_) async { confirmed = true; return true; }),
        child: const Text('Open'),
      ),
    ))));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('take_confirm')));
    await tester.pumpAndSettle();
    expect(find.text('Type how many.'), findsOneWidget);
    expect(confirmed, isFalse);
  });
}
