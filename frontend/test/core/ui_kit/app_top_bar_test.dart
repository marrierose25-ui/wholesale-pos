import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

void main() {
  setUp(() => AppDesign.setMode(Brightness.light));
  tearDown(() => AppDesign.setMode(Brightness.dark));

  Widget host(PreferredSizeWidget bar) => MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(appBar: bar, body: const SizedBox.shrink()),
  );

  testWidgets('shows the round back button and calls onBack', (tester) async {
    var tapped = 0;
    await tester.pumpWidget(
      host(AppTopBar(title: 'Sales history', onBack: () => tapped++)),
    );
    expect(find.text('Sales history'), findsOneWidget);
    final back = find.byKey(const ValueKey('app-top-bar-back'));
    expect(back, findsOneWidget);
    await tester.tap(back);
    await tester.pump();
    expect(tapped, 1);
  });

  testWidgets('hides the back button when showBack is false', (tester) async {
    await tester.pumpWidget(
      host(const AppTopBar(title: 'Dashboard', showBack: false)),
    );
    expect(find.text('Dashboard'), findsOneWidget);
    expect(find.byKey(const ValueKey('app-top-bar-back')), findsNothing);
  });

  testWidgets('renders status chips and right-side actions', (tester) async {
    var printed = 0;
    await tester.pumpWidget(
      host(
        AppTopBar(
          title: 'REC-20261217-0007',
          showBack: false,
          chips: const [StatusChip('Voided', tone: StatusTone.red)],
          actions: [
            RoundIconButton(
              icon: CupertinoIcons.printer,
              tooltip: 'Print',
              onTap: () => printed++,
            ),
          ],
        ),
      ),
    );
    expect(find.text('Voided'), findsOneWidget);
    expect(find.byTooltip('Print'), findsOneWidget);
    await tester.tap(find.byTooltip('Print'));
    await tester.pump();
    expect(printed, 1);
  });
}
