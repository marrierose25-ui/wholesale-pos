import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/shell/typing_room.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';

void main() {
  testWidgets('a sideways phone keeps the page whole while somebody types', (
    tester,
  ) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(640, 320);
    addTearDown(tester.view.reset);
    var starts = 0;
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => TypingRoom(child: child),
        home: _Page(() => starts++),
      ),
    );
    await tester.showKeyboard(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '1500');
    tester.view.viewInsets = const FakeViewPadding(bottom: 200);
    await tester.pumpAndSettle();
    // No overflow, the field is above the keyboard, and what was typed stays.
    expect(tester.takeException(), isNull);
    final field = tester.getRect(find.byType(TextField));
    expect(field.bottom, lessThanOrEqualTo(120));
    expect(tester.testTextInput.isVisible, isTrue);

    FocusManager.instance.primaryFocus!.unfocus();
    await tester.pump();
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(find.text('1500'), findsOneWidget);
    expect(starts, 1);
  });

  testWidgets('a window stays whole while the phone is turned', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 640);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => TypingRoom(child: child),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => AlertDialog(
                scrollable: true,
                title: const Text('New store'),
                content: const TextField(autofocus: true),
                actions: [
                  TextButton(onPressed: () {}, child: const Text('Save')),
                ],
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    tester.view.viewInsets = const FakeViewPadding(bottom: 240);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(640, 320);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    // The turn may close the keyboard as well.
    tester.view.physicalSize = const Size(320, 640);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(640, 340);
    tester.view.viewInsets = FakeViewPadding.zero;
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 10));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('a copy and paste menu survives turning the phone', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => TypingRoom(child: child),
        home: const Scaffold(body: Center(child: TextField())),
      ),
    );
    await tester.enterText(find.byType(TextField), 'rice');
    tester.view.viewInsets = const FakeViewPadding(bottom: 400);
    await tester.pumpAndSettle();
    await tester.longPressAt(
      tester.getTopLeft(find.byType(EditableText)) + const Offset(10, 8),
    );
    await tester.pumpAndSettle();
    expect(find.text('Cut'), findsOneWidget);
    for (final size in const [Size(915, 412), Size(412, 915)]) {
      tester.view.physicalSize = size;
      tester.view.viewInsets = FakeViewPadding(bottom: size.height / 2);
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('rice'), findsOneWidget);
    }
  });

  testWidgets('Back closes an open list and not the page', (tester) async {
    var pageBacks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PopScope(
          canPop: false,
          onPopInvokedWithResult: (_, _) => pageBacks++,
          child: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showAnchoredPanel<void>(
                  context: context,
                  panelBuilder: (_, close) => const Text('Yesterday'),
                ),
                child: const Text('Today'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Today'));
    await tester.pumpAndSettle();
    expect(find.text('Yesterday'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Yesterday'), findsNothing);
    expect(pageBacks, 0);
  });
}

class _Page extends StatefulWidget {
  final VoidCallback onStart;
  const _Page(this.onStart);

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  @override
  void initState() {
    super.initState();
    widget.onStart();
  }

  @override
  Widget build(BuildContext context) => const Scaffold(
    body: Column(
      children: [
        SizedBox(height: 140),
        TextField(),
        Expanded(child: SizedBox()),
        SizedBox(height: 60),
      ],
    ),
  );
}
