import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/history/history.dart';

HistoryEntry _entry(String id, DateTime day) => HistoryEntry(
  id: id,
  partyName: id,
  partyInitial: id[0],
  partySub: '',
  docNo: '',
  time: day,
  day: day,
  searchText: id.toLowerCase(),
);

HistorySummary _summary(List<HistoryEntry> entries) =>
    HistorySummary([HistorySummaryItem('${entries.length} entries', '')]);

void main() {
  final newer = DateTime(2026, 12, 21);
  final older = DateTime(2026, 12, 20);
  testWidgets('wide layout keeps the selected day on reload', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final entries = ValueNotifier([
      _entry('A', newer),
      _entry('B', newer),
      _entry('C', older),
    ]);
    addTearDown(entries.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<List<HistoryEntry>>(
            valueListenable: entries,
            builder: (_, value, _) => HistoryDayLayout(
              entries: value,
              summarize: _summary,
              filters: const [],
              onOpen: (_) async {},
            ),
          ),
        ),
      ),
    );
    expect(find.byType(HistoryDayCard), findsNWidgets(2));
    expect(find.byType(HistoryCard), findsNWidgets(2));
    await tester.tap(find.byType(HistoryDayCard).last);
    await tester.pump();
    entries.value = [...entries.value, _entry('D', newer)];
    await tester.pump();
    await tester.pump();
    expect(
      find.descendant(of: find.byType(HistoryCard), matching: find.text('C')),
      findsWidgets,
    );
    expect(find.byType(HistoryCard), findsOneWidget);
  });

  testWidgets('phone day updates after reload with a single summary item', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final entries = ValueNotifier([_entry('A', newer)]);
    addTearDown(entries.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<List<HistoryEntry>>(
            valueListenable: entries,
            builder: (_, value, _) => HistoryDayLayout(
              entries: value,
              summarize: _summary,
              filters: const [],
              onOpen: (_) async {},
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(HistoryDayCard));
    await tester.pumpAndSettle();
    expect(find.byType(HistoryCard), findsOneWidget);
    entries.value = [...entries.value, _entry('B', newer)];
    await tester.pumpAndSettle();
    expect(find.byType(HistoryCard), findsNWidgets(2));
    entries.value = [];
    await tester.pumpAndSettle();
    expect(find.byType(HistoryCard), findsNothing);
  });
}
