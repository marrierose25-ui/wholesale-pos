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
    // Each entry is a card of its own: off the sides of the phone, with a gap.
    final first = tester.getRect(find.byType(HistoryCard).first);
    final second = tester.getRect(find.byType(HistoryCard).last);
    expect((first.left, first.right), (14, 386));
    expect(second.top - first.bottom, 14);
    entries.value = [];
    await tester.pumpAndSettle();
    expect(find.byType(HistoryCard), findsNothing);
  });

  testWidgets('phone day shows its money, and no lone All pill', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> openDay(List<HistorySummaryItem> money) async {
      await tester.pumpWidget(
        MaterialApp(
          key: UniqueKey(),
          home: Scaffold(
            body: HistoryDayLayout(
              entries: [_entry('A', newer)],
              summarize: (_) => HistorySummary([
                const HistorySummaryItem('1 sale', ''),
                ...money,
              ]),
              filters: const [],
              onOpen: (_) async {},
            ),
          ),
        ),
      );
      await tester.tap(find.byType(HistoryDayCard));
      await tester.pumpAndSettle();
      expect(find.text('All'), findsNothing);
      expect(tester.takeException(), isNull);
    }

    await openDay(const [HistorySummaryItem('Total', '19,382,446')]);
    expect(find.text('Total for the day'), findsOneWidget);
    expect(tester.getTopRight(find.text('19,382,446')).dx, closeTo(344, 1));

    await openDay(const [
      HistorySummaryItem('Total', '119,382,446'),
      HistorySummaryItem('Cash', '100,382,446'),
      HistorySummaryItem('Bank', '18,000,000'),
      HistorySummaryItem('Loan', '1,000,000'),
    ]);
    for (final label in ['Total', 'Cash', 'Bank', 'Loan']) {
      expect(find.text(label), findsOneWidget);
    }

    // Goods only (Warehouse): no money, no line for it.
    await openDay(const []);
    expect(find.text('Total for the day'), findsNothing);
  });
}
