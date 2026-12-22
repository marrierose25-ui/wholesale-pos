import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/feedback/result_overlay.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';

void main() {
  setUp(() => AppDesign.setMode(Brightness.light));
  tearDown(() => AppDesign.setMode(Brightness.dark));

  Future<void> openResult(
    WidgetTester tester, {
    required bool ok,
    required String title,
    String? detail,
    bool disableAnimations = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        builder: (context, child) {
          final mq = MediaQuery.of(context);
          return MediaQuery(
            data: mq.copyWith(disableAnimations: disableAnimations),
            child: child!,
          );
        },
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () =>
                    showResult(context, ok: ok, title: title, detail: detail),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  testWidgets('✓ shows the check and closes itself after 1.6 s', (
    tester,
  ) async {
    await openResult(
      tester,
      ok: true,
      title: 'Sale completed',
      detail: 'REC-20261217-0041 · 37,000.00 Br',
    );
    expect(find.text('Sale completed'), findsOneWidget);
    expect(find.text('REC-20261217-0041 · 37,000.00 Br'), findsOneWidget);
    expect(find.byKey(const ValueKey('result-icon-ok')), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 1000));
    expect(find.text('Sale completed'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.text('Sale completed'), findsNothing);
  });

  testWidgets('✗ stays until OK is tapped', (tester) async {
    await openResult(
      tester,
      ok: false,
      title: 'Sale not completed',
      detail: 'Not enough sugar in megazen. You asked for 12 kuntal, only 8 kuntal are left.',
    );
    expect(find.text('Sale not completed'), findsOneWidget);
    expect(find.byKey(const ValueKey('result-icon-fail')), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Sale not completed'), findsOneWidget);

    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    expect(find.text('Sale not completed'), findsNothing);
  });

  testWidgets('disableAnimations shows the end state at once', (tester) async {
    await openResult(
      tester,
      ok: true,
      title: 'Sale completed',
      disableAnimations: true,
    );
    final paint = tester.widget<CustomPaint>(
      find.byKey(const ValueKey('result-icon-ok')),
    );
    final painter = paint.painter! as ResultMarkPainter;
    expect(painter.progress, 1.0);
  });

  testWidgets('animated check starts below 1 and finishes at 1', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () =>
                    showResult(context, ok: true, title: 'Sale completed'),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final early =
        tester
                .widget<CustomPaint>(
                  find.byKey(const ValueKey('result-icon-ok')),
                )
                .painter!
            as ResultMarkPainter;
    expect(early.progress, lessThan(1.0));

    await tester.pump(const Duration(milliseconds: 500));
    final done =
        tester
                .widget<CustomPaint>(
                  find.byKey(const ValueKey('result-icon-ok')),
                )
                .painter!
            as ResultMarkPainter;
    expect(done.progress, 1.0);

    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Sale completed'), findsNothing);
  });
}
