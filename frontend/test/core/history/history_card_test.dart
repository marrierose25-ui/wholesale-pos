import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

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
    expect(tester.getTopRight(find.text('456 Br')).dx, closeTo(edge, 1));
    expect(tester.getTopRight(find.text('123 Br')).dx, closeTo(edge, 1));
    expect(
      tester.getTopRight(find.text('2 kg')).dx,
      closeTo(edge - 96 - 14, 1),
    );
  });

  testWidgets('phone card gives each item its line with its amount', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final day = DateTime(2026, 12, 21, 11, 8);
    var opened = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HistoryCard(
            now: day,
            onTap: () => opened++,
            entry: HistoryEntry(
              id: 'A',
              partyName: 'Into Megazen',
              partyInitial: 'I',
              partySub: '0911000000',
              docNo: 'DP-1',
              time: day,
              day: day,
              searchText: '',
              lines: const [
                HistoryLine(
                  label: 'ባለ 5 ሊትር የተጣራ የሱፍ ዘይት (ትልቁ ካርቶን፣ 4 ፍሬ)',
                  qtyText: '250 ካርቶን',
                  amountMinor: 300000000,
                ),
                HistoryLine(label: 'Sukar', qtyText: '400 ኩንታል'),
                HistoryLine(label: 'Suf', qtyText: '3', amountMinor: 100),
                HistoryLine(label: 'Largo', qtyText: '1', amountMinor: 100),
                HistoryLine(label: 'Mango', qtyText: '1', amountMinor: 100),
              ],
              chips: const [StatusChipData('Edited'), StatusChipData('Note')],
              totalMinor: 1501932600,
              voidNote: 'Voided by owner: wrong item',
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('11:08'), findsOneWidget);
    expect(find.text('DP-1 · 0911000000'), findsOneWidget);
    expect(find.text('Largo'), findsNothing);
    expect(find.text('+2 more'), findsOneWidget);
    expect(find.text('Voided by owner: wrong item'), findsOneWidget);
    // Every number ends on the same edge, 16 from the side of the phone.
    for (final amount in ['3,000,000', '—', '1', '15,019,326']) {
      expect(tester.getTopRight(find.text(amount)).dx, closeTo(344, 1));
    }
    await tester.tap(find.text('Into Megazen'));
    expect(opened, 1);
  });

  test('the text on the blue strip is easy to read, light and dark', () {
    addTearDown(() => AppDesign.setMode(Brightness.dark));
    for (final b in Brightness.values) {
      AppDesign.setMode(b);
      final strip = AppDesign.historyStrip.computeLuminance();
      for (final text in [AppDesign.textStrong, AppDesign.textSecondary]) {
        final t = text.computeLuminance();
        final (hi, lo) = t > strip ? (t, strip) : (strip, t);
        expect((hi + 0.05) / (lo + 0.05), greaterThan(4.5));
      }
    }
  });
}
