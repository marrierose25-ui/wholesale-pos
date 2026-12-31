import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/features/users/user_rights_view.dart';

User person(String name, List<String> permissions) => User(
  id: name,
  username: name,
  passwordHash: '',
  salt: '',
  role: 'CASHIER',
  permissions: permissions,
);

void main() {
  late List<String> saved;

  Future<void> open(
    WidgetTester tester,
    User user, {
    bool canEdit = true,
    Size size = const Size(1400, 900),
    Brightness brightness = Brightness.light,
    double textScale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(brightness: brightness),
        home: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: Scaffold(
            body: UserRightsView(
              user: user,
              canEdit: canEdit,
              onSave: (p) async => saved = p,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> press(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Finder choice(String key, String label) => find.descendant(
    of: find.byKey(ValueKey('line_$key')),
    matching: find.text(label),
  );

  final dawit = person('Dawit', ['pos', 'history', 'sale_return:ask', 'rights:2']);

  testWidgets('a line: one change, a dot, save; back again is no change', (
    tester,
  ) async {
    saved = [];
    await open(tester, dawit);
    await press(tester, find.byKey(const ValueKey('open_history')));
    await press(tester, choice('sale_return', 'Yes'));
    expect(find.text('1 change'), findsOneWidget);
    expect(find.byKey(const ValueKey('dot_sale_return')), findsOneWidget);
    await press(tester, choice('sale_return', 'Ask'));
    expect(find.text('Save'), findsNothing);
    await press(tester, choice('sale_return', 'Yes'));
    await press(tester, find.text('Undo'));
    expect(find.byKey(const ValueKey('dot_sale_return')), findsNothing);
    await press(tester, choice('sale_return', 'Yes'));
    await press(tester, find.text('Save'));
    expect(saved.toSet(), {'pos', 'history', 'sale_return:yes', 'rights:2'});
    expect(
      rightsChanges(dawit, person('Dawit', saved)),
      ['Return items Ask to Yes'],
    );
  });

  testWidgets('the Customers switch writes customers:no and keeps the till', (
    tester,
  ) async {
    await open(tester, dawit);
    await press(tester, find.byKey(const ValueKey('switch_customers')));
    expect(
      find.text(
        'Hidden from Dawit. Can still choose and add a customer while selling.',
      ),
      findsOneWidget,
    );
    await press(tester, find.text('Save'));
    expect(saved, containsAll(['pos', 'customers:no']));
    final after = person('Dawit', saved);
    expect(may(after, 'customers'), Right.no);
    expect(rightsChanges(dawit, after), ['Customers page on to off']);
  });

  testWidgets('one line changes only that line', (tester) async {
    const ticks = ['warehouse', 'warehouse_fill', 'bulk_orders_take'];
    final abel = person('Abel', ticks);
    await open(tester, abel);
    await press(tester, find.byKey(const ValueKey('open_warehouse')));
    await press(tester, choice('give_undo', 'Yes'));
    await press(tester, find.text('Save'));
    expect(saved.toSet(), {...ticks, 'give_undo:yes', 'rights:2'});
    expect(rightsChanges(abel, person('Abel', saved)), [
      'Undo a Give No to Yes',
    ]);
  });

  testWidgets('a hidden page says what can still be done', (tester) async {
    await open(tester, person('Dawit', ['pos']));
    expect(
      find.textContaining('Hidden, but can still: Edit a finished sale'),
      findsOneWidget,
    );
  });

  testWidgets('someone who may only look can press nothing', (tester) async {
    saved = [];
    await open(tester, dawit, canEdit: false);
    await press(tester, find.byKey(const ValueKey('open_history')));
    await tester.tap(choice('sale_return', 'Yes'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('Save'), findsNothing);
    for (final s in tester.widgetList<Switch>(find.byType(Switch))) {
      expect(s.onChanged, isNull);
    }
  });

  for (final width in [400.0, 1400.0]) {
    for (final brightness in Brightness.values) {
      testWidgets('no overflow at $width, ${brightness.name}, large text', (
        tester,
      ) async {
        await open(
          tester,
          dawit,
          size: Size(width, 900),
          brightness: brightness,
          textScale: 1.6,
        );
        await press(tester, find.byKey(const ValueKey('open_history')));
        await press(tester, choice('sale_return', 'Yes'));
        expect(tester.takeException(), isNull);
        for (final kind in ['Cashier', 'Manager', 'Co-owner', 'Store keeper']) {
          expect(find.textContaining(kind), findsNothing);
        }
      });
    }
  }
}
