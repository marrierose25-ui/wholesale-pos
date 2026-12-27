import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/feedback/feedback.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

void main() {
  Future<void> open(WidgetTester tester, Widget Function(BuildContext) page) =>
      tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [TapGuard.observer()],
          builder: (_, child) => TapGuard(child: child),
          home: Scaffold(body: Center(child: Builder(builder: page))),
        ),
      );

  testWidgets('three quick taps open one page', (tester) async {
    var opened = 0;
    await open(
      tester,
      (context) => TextButton(
        onPressed: () {
          opened++;
          Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const Text('second')),
          );
        },
        child: const Text('open'),
      ),
    );
    final at = tester.getCenter(find.text('open'));
    for (var i = 0; i < 3; i++) {
      await tester.tapAt(at);
    }
    await tester.pumpAndSettle();
    expect(opened, 1);
    expect(find.text('second'), findsOneWidget);
  });

  testWidgets('a tap while the first still loads does nothing', (tester) async {
    var runs = 0;
    final loading = Completer<void>();
    Future<void> tap() => once('it', () async {
      runs++;
      await loading.future;
    });
    unawaited(tap());
    await tap();
    expect(runs, 1);
    loading.complete();
    await tester.pump();
    await tap();
    expect(runs, 2, reason: 'afterwards it works again');
  });

  testWidgets('Back closes the open menu and stays on the page', (
    tester,
  ) async {
    // The guard counts real time since the page of the test above.
    await tester.runAsync(() => Future<void>.delayed(TapGuard.window));
    await open(
      tester,
      (_) => MoreMenu(items: [MoreMenuItem(label: 'Refresh', onTap: () {})]),
    );
    await tester.tap(find.byType(MoreMenu));
    await tester.pumpAndSettle();
    expect(find.text('Refresh'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Refresh'), findsNothing);
    expect(find.byType(MoreMenu), findsOneWidget);
  });
}
