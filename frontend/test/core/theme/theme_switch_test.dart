import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

// Card titles kept their dark ink on a dark page after switching to dark mode,
// because a const widget does not rebuild with its parent.
void main() {
  testWidgets('a const title changes colour with the theme', (tester) async {
    AppDesign.setMode(Brightness.light);
    addTearDown(() => AppDesign.setMode(Brightness.light));
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: KitCardTitle('Drawer today'))),
    );
    Color? ink() => tester.widget<Text>(find.text('Drawer today')).style?.color;
    final light = ink();

    AppDesign.setMode(Brightness.dark);
    AppDesign.rebuildAll(tester.element(find.byType(MaterialApp)));
    await tester.pump();

    expect(ink(), isNot(light));
    expect(ink(), AppDesign.textStrong);
  });
}
