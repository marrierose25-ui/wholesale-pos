import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/form_kit.dart';
import 'package:wholesale_pos_app/features/dashboard/dashboard_screen.dart';

void main() {
  testWidgets('every day shows its amount, on a phone too', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BestDayBars(
            bars: [
              for (var d = 1; d <= 31; d++)
                DataBarPoint(day: DateTime(2027, 1, d), valueMinor: d * 100),
            ],
          ),
        ),
      ),
    );

    for (var d = 1; d <= 31; d++) {
      expect(find.text(formatMoney(d * 100)), findsOneWidget, reason: 'day $d');
    }
    // The newest day is the one in view.
    expect(tester.getRect(find.text(formatMoney(3100))).right, lessThanOrEqualTo(360));
    expect(tester.takeException(), isNull);
  });
}
