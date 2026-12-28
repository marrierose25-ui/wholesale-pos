import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

/// Also runs in a real browser (.github/workflows/ci.yml): whole numbers work
/// differently there, and the box once cut every number to 0.
void main() {
  testWidgets('a typed quantity stays, whatever its size', (tester) async {
    final controller = TextEditingController(text: '1');
    addTearDown(controller.dispose);
    final seen = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: QtyStepper(controller: controller, onChanged: seen.add),
        ),
      ),
    );
    for (final (typed, milli) in [
      ('8', 8000),
      ('2.5', 2500),
      ('9000000', 9000000000),
    ]) {
      await tester.enterText(find.byType(TextField), typed);
      await tester.pump();
      expect(controller.text, typed);
      expect(seen.last, milli);
    }
  });
}
