import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

void main() {
  setUp(() => AppDesign.setMode(Brightness.light));
  tearDown(() => AppDesign.setMode(Brightness.dark));

  Widget host(Widget child) => MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(body: Center(child: child)),
  );

  testWidgets('ignores a second tap while busy and re-enables afterwards', (
    tester,
  ) async {
    var calls = 0;
    final gate = Completer<void>();
    await tester.pumpWidget(
      host(
        BusyButton(
          label: 'Save',
          onPressed: () async {
            calls++;
            await gate.future;
          },
        ),
      ),
    );

    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(calls, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    // Second tap while the future is still running must do nothing.
    await tester.tap(find.text('Save'), warnIfMissed: false);
    await tester.pump();
    expect(calls, 1);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(calls, 2);
    await tester.pumpAndSettle();
  });

  testWidgets('re-enables after the future throws', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      host(
        BusyButton(
          label: 'Save',
          onPressed: () async {
            calls++;
            await Future<void>.delayed(Duration.zero);
            throw StateError('boom');
          },
        ),
      ),
    );

    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    expect(tester.takeException(), isNull);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(calls, 2);
    await tester.pump(const Duration(milliseconds: 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cancel during a slow save leaves the page under the window', (
    tester,
  ) async {
    final saving = Completer<void>();
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: Text('Shop'))));
    showDialog<bool>(
      context: tester.element(find.text('Shop')),
      builder: (ctx) => KitDialog(
        title: 'New city',
        body: const [],
        actions: [
          BusyButton(
            label: 'Cancel',
            onPressed: () async => Navigator.of(ctx).pop(false),
          ),
          BusyButton(
            label: 'Save',
            onPressed: () async {
              await saving.future;
              if (ctx.mounted) closeOnce(ctx, true);
            },
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    saving.complete();
    await tester.pumpAndSettle();
    expect(find.text('New city'), findsNothing);
    expect(find.text('Shop'), findsOneWidget);
  });
}
