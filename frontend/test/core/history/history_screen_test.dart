import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

class _FakeSource implements HistorySource {
  _FakeSource(this.entries);

  final List<HistoryEntry> entries;
  final List<HistoryEntry> opened = [];
  int loads = 0;

  @override
  Future<List<HistoryEntry>> load(DateRange range) async {
    loads++;
    return entries;
  }

  @override
  List<HistoryFilter> get filters => const [
    HistoryFilter('cash', 'Cash'),
    HistoryFilter('credit', 'Credit'),
    HistoryFilter('voided', 'Voided'),
  ];

  @override
  HistorySummary summarize(List<HistoryEntry> visible) => HistorySummary([
    HistorySummaryItem('${visible.length} sales', ''),
    const HistorySummaryItem(
      'Total',
      '9,431,600.00 Br',
      tone: HistorySummaryTone.green,
    ),
  ]);

  @override
  Future<void> open(BuildContext context, HistoryEntry entry) async {
    opened.add(entry);
  }
}

HistoryEntry _entry({
  required String id,
  required String party,
  required String initial,
  required String sub,
  required String docNo,
  required DateTime time,
  required DateTime day,
  required String searchText,
  required Set<String> keys,
  required int total,
  List<HistoryLine> lines = const [],
  List<StatusChipData> chips = const [],
  HistoryTotalTone tone = HistoryTotalTone.green,
  String? voidNote,
}) => HistoryEntry(
  id: id,
  partyName: party,
  partyInitial: initial,
  partySub: sub,
  docNo: docNo,
  time: time,
  day: day,
  searchText: searchText,
  filterKeys: keys,
  totalMinor: total,
  lines: lines,
  chips: chips,
  totalTone: tone,
  voidNote: voidNote,
);

List<HistoryEntry> _fixture() => [
  _entry(
    id: 'sale-1',
    party: 'Aymen Tahir',
    initial: 'A',
    sub: '0911 23 45 67 · C-0012',
    docNo: 'REC-20261217-0007',
    time: DateTime(2026, 12, 17, 16, 5),
    day: DateTime(2026, 12, 17),
    searchText:
        'aymen tahir 0911 23 45 67 c-0012 rec-20261217-0007 duket sugar chew',
    keys: {'cash'},
    total: 45200000,
    lines: const [
      HistoryLine(label: 'duket', qtyText: '20 kuntal', amountMinor: 30000000),
      HistoryLine(label: 'sugar', qtyText: '10 kuntal', amountMinor: 7000000),
      HistoryLine(label: 'chew', qtyText: '30 kuntal', amountMinor: 8200000),
    ],
    chips: const [StatusChipData('Cash', tone: StatusTone.grey)],
  ),
  _entry(
    id: 'sale-2',
    party: 'Walk-in customer',
    initial: 'W',
    sub: 'Cashier Sara',
    docNo: 'REC-20261217-0006',
    time: DateTime(2026, 12, 17, 15, 10),
    day: DateTime(2026, 12, 17),
    searchText: 'walk-in customer cashier sara rec-20261217-0006 zeyt 5 liter',
    keys: {'cash'},
    total: 2800000,
    lines: const [
      HistoryLine(
        label: 'zeyt 5 liter',
        qtyText: '4 carton',
        amountMinor: 2800000,
      ),
    ],
    chips: const [StatusChipData('Cash', tone: StatusTone.grey)],
  ),
  _entry(
    id: 'sale-3',
    party: 'Megazen Shop',
    initial: 'M',
    sub: '0922 11 00 44 · C-0003',
    docNo: 'REC-20261216-0005',
    time: DateTime(2026, 12, 16, 11, 27),
    day: DateTime(2026, 12, 16),
    searchText:
        'megazen shop 0922 11 00 44 c-0003 rec-20261216-0005 chew duket',
    keys: {'credit'},
    total: 56000000,
    lines: const [
      HistoryLine(label: 'chew', qtyText: '50 kuntal', amountMinor: 11000000),
    ],
    chips: const [StatusChipData('Credit', tone: StatusTone.amber)],
  ),
  _entry(
    id: 'sale-4',
    party: 'Berhanu Kebede',
    initial: 'B',
    sub: '0913 55 66 77 · C-0009',
    docNo: 'REC-20261216-0004',
    time: DateTime(2026, 12, 16, 9, 5),
    day: DateTime(2026, 12, 16),
    searchText: 'berhanu kebede 0913 55 66 77 c-0009 rec-20261216-0004 zeyt',
    keys: {'voided'},
    total: 420000,
    lines: const [
      HistoryLine(label: 'zeyt', qtyText: '2 carton', amountMinor: 420000),
    ],
    chips: const [StatusChipData('Voided', tone: StatusTone.red)],
    tone: HistoryTotalTone.greyStruck,
    voidNote: 'Voided by owner: wrong item',
  ),
];

void main() {
  setUp(() => AppDesign.setMode(Brightness.light));
  tearDown(() => AppDesign.setMode(Brightness.dark));

  Future<_FakeSource> pumpScreen(
    WidgetTester tester, {
    Size size = const Size(1200, 900),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final source = _FakeSource(_fixture());
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: HistoryScreen(title: 'Sales history', source: source),
      ),
    );
    await tester.pumpAndSettle();
    return source;
  }

  // Round 5: G0
  Future<void> selectDay(WidgetTester tester, String day) async {
    await tester.tap(find.textContaining(day).first);
    await tester.pumpAndSettle();
  }

  testWidgets('groups by day newest first and sorts entries newest first', (
    tester,
  ) async {
    await pumpScreen(tester);

    final dec17 = find.textContaining('Thu 17 Dec');
    final dec16 = find.textContaining('Wed 16 Dec');
    expect(dec17, findsOneWidget);
    expect(dec16, findsOneWidget);
    expect(tester.getTopLeft(dec17).dy, lessThan(tester.getTopLeft(dec16).dy));

    // Round 5: G0
    final aymen = tester.getTopLeft(find.text('Aymen Tahir'));
    final walkIn = tester.getTopLeft(find.text('Walk-in customer'));
    expect(aymen.dy, lessThan(walkIn.dy));
    expect(aymen.dx, walkIn.dx);
  });

  testWidgets('search filters locally by item and by phone without reload', (
    tester,
  ) async {
    final source = await pumpScreen(tester);
    expect(source.loads, 1);

    await tester.enterText(find.byType(TextField), 'sugar');
    await tester.pump();
    expect(find.text('Aymen Tahir'), findsOneWidget);
    expect(find.text('Walk-in customer'), findsNothing);
    expect(find.text('Megazen Shop'), findsNothing);
    expect(source.loads, 1);

    await selectDay(tester, 'Wed 16 Dec'); // Round 5: G0
    await tester.enterText(find.byType(TextField), '0913');
    await tester.pump();
    expect(find.text('Berhanu Kebede'), findsOneWidget);
    expect(find.text('Aymen Tahir'), findsNothing);

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    await selectDay(tester, 'Thu 17 Dec'); // Round 5: G0
    expect(find.text('Aymen Tahir'), findsOneWidget);
    expect(find.text('Walk-in customer'), findsOneWidget);
    expect(source.loads, 1);
  });

  testWidgets('pills show counts and filter the list', (tester) async {
    await pumpScreen(tester);
    await selectDay(tester, 'Wed 16 Dec'); // Round 5: G0

    Finder badge(int pillIndex, String count) => find.descendant(
      of: find.byKey(ValueKey('data-kit-pill-$pillIndex')),
      matching: find.text(count),
    );
    expect(badge(0, '2'), findsOneWidget); // All
    expect(badge(1, '0'), findsOneWidget); // Cash
    expect(badge(2, '1'), findsOneWidget); // Credit
    expect(badge(3, '1'), findsOneWidget); // Voided

    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('data-kit-pill-2')),
        matching: find.text('Credit'),
      ),
    );
    await tester.pump();
    expect(find.text('Megazen Shop'), findsOneWidget);
    expect(find.text('Aymen Tahir'), findsNothing);
    expect(badge(2, '1'), findsOneWidget); // Round 5: G0

    await tester.tap(find.text('All'));
    await tester.pump();
    expect(badge(0, '2'), findsOneWidget);
  });

  testWidgets('1 column at 400 px and 2 columns at 1200 px', (tester) async {
    await pumpScreen(tester, size: const Size(400, 900));
    await selectDay(tester, 'Thu 17 Dec'); // Round 5: G0
    final narrowAymen = tester.getTopLeft(find.text('Aymen Tahir'));
    final narrowWalkIn = tester.getTopLeft(find.text('Walk-in customer'));
    expect(narrowWalkIn.dy, greaterThan(narrowAymen.dy));

    await tester.pumpWidget(const SizedBox.shrink());
    await pumpScreen(tester, size: const Size(1200, 900));
    final wideAymen = tester.getTopLeft(find.text('Aymen Tahir'));
    final wideWalkIn = tester.getTopLeft(find.text('Walk-in customer'));
    expect(wideAymen.dy, lessThan(wideWalkIn.dy)); // Round 5: G0
    expect(wideWalkIn.dx, wideAymen.dx);
  });

  testWidgets('voided card shows a struck grey total and the red note', (
    tester,
  ) async {
    await pumpScreen(tester);
    await selectDay(tester, 'Wed 16 Dec'); // Round 5: G0

    final totals = tester
        .widgetList<Text>(find.text('4,200.00 Br'))
        .where((t) => t.style?.decoration == TextDecoration.lineThrough)
        .toList();
    expect(totals, hasLength(1));
    expect(totals.single.style?.color, AppDesign.textMuted);

    final note = tester.widget<Text>(find.text('Voided by owner: wrong item'));
    expect(note.style?.color, AppDesign.amountRed);
  });

  testWidgets('card shows the first two lines and "+N more"', (tester) async {
    await pumpScreen(tester);
    expect(find.text('+1 more'), findsOneWidget);
    await selectDay(tester, 'Wed 16 Dec'); // Round 5: G0
    expect(
      find.descendant(
        of: find.byType(HistoryCard),
        matching: find.text('chew'),
      ),
      findsOneWidget, // only Megazen's one-line card shows "chew"
    );
  });

  testWidgets('tapping a card opens the preview through the source', (
    tester,
  ) async {
    final source = await pumpScreen(tester);
    await tester.tap(find.text('Aymen Tahir'));
    await tester.pumpAndSettle();
    expect(source.opened.map((e) => e.id), ['sale-1']);
  });
}
