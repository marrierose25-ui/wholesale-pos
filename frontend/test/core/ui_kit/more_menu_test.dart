import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

void main() {
  setUp(() => AppDesign.setMode(Brightness.light));
  tearDown(() => AppDesign.setMode(Brightness.dark));

  testWidgets('opens anchored under the button, danger is red, tap closes', (
    tester,
  ) async {
    var edited = 0;
    var voided = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: MoreMenu(
                items: [
                  MoreMenuItem(label: 'Edit items', onTap: () => edited++),
                  MoreMenuItem(
                    label: 'Void sale',
                    onTap: () => voided++,
                    danger: true,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.byKey(const ValueKey('more-menu-button')));
    await tester.pumpAndSettle();

    expect(find.text('Edit items'), findsOneWidget);
    expect(find.text('Void sale'), findsOneWidget);

    // Anchored: the panel sits below the ⋮ button, not in a bottom sheet.
    final buttonRect = tester.getRect(
      find.byKey(const ValueKey('more-menu-button')),
    );
    final panelRect = tester.getRect(find.text('Edit items'));
    expect(panelRect.top, greaterThan(buttonRect.bottom));
    expect(find.byType(BottomSheet), findsNothing);

    // Danger items are red.
    final dangerText = tester.widget<Text>(find.text('Void sale'));
    expect(dangerText.style?.color, AppDesign.amountRed);
    final normalText = tester.widget<Text>(find.text('Edit items'));
    expect(normalText.style?.color, isNot(AppDesign.amountRed));

    await tester.tap(find.text('Edit items'));
    await tester.pumpAndSettle();
    expect(edited, 1);
    expect(voided, 0);
    expect(find.text('Edit items'), findsNothing);
    expect(find.text('Void sale'), findsNothing);
  });

  testWidgets('back closes the menu, not the page that asks before it leaves', (
    tester,
  ) async {
    var asked = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: PopScope<void>(
          canPop: false,
          onPopInvokedWithResult: (_, _) => asked++,
          child: Scaffold(
            body: MoreMenu(items: [MoreMenuItem(label: 'Edit', onTap: () {})]),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('more-menu-button')));
    await tester.pumpAndSettle();
    expect(find.text('Edit'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Edit'), findsNothing);
    expect(asked, 0);
  });
}
