import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/history/history.dart';

void main() {
  testWidgets('quantities and amounts sit on the right edge', (tester) async {
    tester.view.physicalSize = const Size(700, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final day = DateTime(2026, 12, 21);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topCenter,
            child: HistoryCard(
              entry: HistoryEntry(
                id: 'A',
                partyName: 'ሰሚር',
                partyInitial: 'ሰ',
                partySub: '',
                docNo: 'S-01',
                time: day,
                day: day,
                searchText: '',
                lines: const [
                  HistoryLine(
                    label: 'sugar',
                    qtyText: '2 kg',
                    amountMinor: 12300,
                  ),
                ],
                totalMinor: 45600,
              ),
            ),
          ),
        ),
      ),
    );
    // Card padding is 14 and its border 1.
    final edge = tester.getTopRight(find.byType(HistoryCard)).dx - 15;
    expect(tester.getTopRight(find.text('456.00 Br')).dx, closeTo(edge, 1));
    expect(tester.getTopRight(find.text('123.00 Br')).dx, closeTo(edge, 1));
    expect(
      tester.getTopRight(find.text('2 kg')).dx,
      closeTo(edge - 96 - 14, 1),
    );
  });
}
