import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/data_kit/data_kit.dart';

void main() {
  tearDown(() => AppDesign.setMode(Brightness.dark));

  Widget host(Widget child) => MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(body: child),
  );

  group('PeriodController business-day ranges', () {
    DateRange rangeFor(
      DataPeriodPreset preset,
      DateTime now, {
      DateTime? customStart,
      DateTime? customEnd,
    }) {
      final controller = PeriodController(
        preset: preset,
        clock: () => now,
      );
      if (customStart != null && customEnd != null) {
        controller.selectCustom(customStart, customEnd);
      }
      addTearDown(controller.dispose);
      return controller.range;
    }

    test('today and yesterday at the start of a month', () {
      final now = DateTime(2026, 3, 1, 0, 5);
      final today = rangeFor(DataPeriodPreset.today, now);
      expect(today.start, DateTime(2026, 3, 1));
      expect(today.end, DateTime(2026, 3, 2));

      final yesterday = rangeFor(DataPeriodPreset.yesterday, now);
      expect(yesterday.start, DateTime(2026, 2, 28));
      expect(yesterday.end, DateTime(2026, 3, 1));
    });

    test('yesterday crosses a leap day', () {
      final yesterday = rangeFor(
        DataPeriodPreset.yesterday,
        DateTime(2028, 3, 1, 9),
      );
      expect(yesterday.start, DateTime(2028, 2, 29));
      expect(yesterday.end, DateTime(2028, 3, 1));
    });

    test('this week is Monday-based and crosses a month edge', () {
      // 2026-03-01 is a Sunday; its week starts Monday 2026-02-23.
      final week = rangeFor(
        DataPeriodPreset.thisWeek,
        DateTime(2026, 3, 1, 18),
      );
      expect(week.start, DateTime(2026, 2, 23));
      expect(week.end, DateTime(2026, 3, 2));
    });

    test('this month crosses a year edge', () {
      final month = rangeFor(
        DataPeriodPreset.thisMonth,
        DateTime(2026, 12, 15),
      );
      expect(month.start, DateTime(2026, 12, 1));
      expect(month.end, DateTime(2027, 1, 1));
    });

    test('last month crosses a year edge', () {
      final month = rangeFor(
        DataPeriodPreset.lastMonth,
        DateTime(2026, 1, 15),
      );
      expect(month.start, DateTime(2025, 12, 1));
      expect(month.end, DateTime(2026, 1, 1));
    });

    test('last month ends on a short February and a leap February', () {
      final normal = rangeFor(
        DataPeriodPreset.lastMonth,
        DateTime(2026, 3, 31),
      );
      expect(normal.start, DateTime(2026, 2, 1));
      expect(normal.end, DateTime(2026, 3, 1));

      final leap = rangeFor(
        DataPeriodPreset.lastMonth,
        DateTime(2028, 3, 31),
      );
      expect(leap.start, DateTime(2028, 2, 1));
      expect(leap.end, DateTime(2028, 3, 1));
    });

    test('custom range is inclusive of both picked calendar days', () {
      final custom = rangeFor(
        DataPeriodPreset.custom,
        DateTime(2026, 5, 10),
        customStart: DateTime(2026, 1, 30, 15, 30),
        customEnd: DateTime(2026, 2, 2, 8),
      );
      expect(custom.start, DateTime(2026, 1, 30));
      expect(custom.end, DateTime(2026, 2, 3));
    });

    test('custom range with the end before the start collapses to one day', () {
      final custom = rangeFor(
        DataPeriodPreset.custom,
        DateTime(2026, 5, 10),
        customStart: DateTime(2026, 2, 10),
        customEnd: DateTime(2026, 2, 1),
      );
      expect(custom.start, DateTime(2026, 2, 10));
      expect(custom.end, DateTime(2026, 2, 11));
    });

    test('selecting a period notifies listeners and updates the label', () {
      final controller = PeriodController(
        clock: () => DateTime(2026, 3, 1),
      );
      addTearDown(controller.dispose);
      var notifications = 0;
      controller.addListener(() => notifications += 1);
      expect(controller.label, 'Today');
      controller.selectPreset(DataPeriodPreset.lastMonth);
      expect(notifications, 1);
      expect(controller.preset, DataPeriodPreset.lastMonth);
      expect(controller.label, 'Last month');
      controller.selectCustom(DateTime(2026, 1, 30), DateTime(2026, 2, 2));
      expect(notifications, 2);
      expect(controller.isCustom, isTrue);
      expect(controller.label, contains('30/01'));
    });
  });

  group('PeriodButton', () {
    testWidgets('sheet lists the six presets and emits a preset range', (
      tester,
    ) async {
      final now = DateTime(2026, 3, 1, 10);
      final controller = PeriodController(clock: () => now);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        host(
          Center(
            child: PeriodButton(controller: controller),
          ),
        ),
      );
      await tester.tap(find.byType(PeriodButton));
      await tester.pumpAndSettle();

      expect(find.text('Today'), findsWidgets);
      expect(find.text('Yesterday'), findsOneWidget);
      expect(find.text('This week'), findsOneWidget);
      expect(find.text('This month'), findsOneWidget);
      expect(find.text('Last month'), findsOneWidget);
      expect(find.text('Custom range'), findsOneWidget);

      await tester.tap(find.text('Yesterday'));
      await tester.pumpAndSettle();
      expect(controller.preset, DataPeriodPreset.yesterday);
      expect(controller.range.start, DateTime(2026, 2, 28));
      expect(controller.range.end, DateTime(2026, 3, 1));
    });

    testWidgets('custom range emits the picked business days', (tester) async {
      final now = DateTime(2026, 3, 1, 10);
      final controller = PeriodController(clock: () => now);
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        host(
          Center(
            child: PeriodButton(
              controller: controller,
              pickCustomRange: (context, initial, firstDate, lastDate) async =>
                  DateTimeRange(
                    start: DateTime(2026, 1, 30),
                    end: DateTime(2026, 2, 2),
                  ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(PeriodButton));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Custom range'));
      await tester.pumpAndSettle();

      expect(controller.isCustom, isTrue);
      expect(controller.range.start, DateTime(2026, 1, 30));
      expect(controller.range.end, DateTime(2026, 2, 3));
    });
  });

  group('PillTabBar', () {
    testWidgets('selected pill uses the primary fill and taps report', (
      tester,
    ) async {
      var selected = 0;
      await tester.pumpWidget(
        host(
          StatefulBuilder(
            builder: (context, setState) => PillTabBar(
              tabs: const ['Sales', 'Purchases', 'Inventory'],
              selectedIndex: selected,
              onSelected: (i) => setState(() => selected = i),
            ),
          ),
        ),
      );

      Container pill(int index) => tester.widget<Container>(
        find.byKey(ValueKey('data-kit-pill-$index')),
      );
      final first = pill(0).decoration! as BoxDecoration;
      final second = pill(1).decoration! as BoxDecoration;
      expect(first.color, AppDesign.primary);
      expect(second.color, isNot(AppDesign.primary));

      await tester.tap(find.text('Purchases'));
      await tester.pumpAndSettle();
      expect(selected, 1);
      expect((pill(1).decoration! as BoxDecoration).color, AppDesign.primary);
      expect((pill(0).decoration! as BoxDecoration).color, isNot(AppDesign.primary));
    });

    testWidgets('exposes button + selected semantics', (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(
        host(
          PillTabBar(
            tabs: const ['Sales', 'Purchases'],
            selectedIndex: 0,
            onSelected: (_) {},
          ),
        ),
      );
      expect(
        tester.getSemantics(find.byKey(const ValueKey('data-kit-pill-sem-0'))),
        isSemantics(
          label: 'Sales',
          isButton: true,
          isSelected: true,
          hasTapAction: true,
        ),
      );
      expect(
        tester.getSemantics(find.byKey(const ValueKey('data-kit-pill-sem-1'))),
        isSemantics(
          label: 'Purchases',
          isButton: true,
          isSelected: false,
          hasTapAction: true,
        ),
      );
      handle.dispose();
    });

    testWidgets('keeps its horizontal scroll position across rebuilds', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var selected = 0;
      late StateSetter rebuild;
      await tester.pumpWidget(
        host(
          StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return PillTabBar(
                tabs: const [
                  'Sales',
                  'Purchases',
                  'Inventory',
                  'Profit & Loss',
                  'Credit',
                  'Bulk orders',
                  'Stock losses',
                ],
                selectedIndex: selected,
                onSelected: (i) => setState(() => selected = i),
              );
            },
          ),
        ),
      );

      final scrollable = find.descendant(
        of: find.byType(PillTabBar),
        matching: find.byType(Scrollable),
      );
      await tester.drag(scrollable, const Offset(-220, 0));
      await tester.pumpAndSettle();
      final before = tester.state<ScrollableState>(scrollable).position.pixels;
      expect(before, greaterThan(0));

      rebuild(() => selected = 2);
      await tester.pump();
      final after = tester.state<ScrollableState>(scrollable).position.pixels;
      expect(after, before);
    });

    testWidgets('keyboard activation selects a focused pill', (tester) async {
      var selected = -1;
      await tester.pumpWidget(
        host(
          StatefulBuilder(
            builder: (context, setState) => PillTabBar(
              tabs: const ['Sales', 'Purchases'],
              selectedIndex: selected,
              onSelected: (i) => setState(() => selected = i),
            ),
          ),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 0);
    });
  });

  group('KpiTile and KpiGrid', () {
    testWidgets('2 columns at 360 px and 4 columns at 1280 px, no overflow', (
      tester,
    ) async {
      for (final size in const [Size(360, 800), Size(1280, 800)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        await tester.pumpWidget(
          host(
            Padding(
              padding: const EdgeInsets.all(16),
              child: KpiGrid(
                children: [
                  for (var i = 0; i < 8; i++)
                    KpiTile(
                      key: ValueKey('kpi-$i'),
                      icon: CupertinoIcons.money_dollar_circle,
                      label: 'Revenue $i',
                      value: '1,234,567.89 Br',
                      caption: '+12% vs yesterday',
                    ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final y0 = tester.getTopLeft(find.byKey(const ValueKey('kpi-0'))).dy;
        final y1 = tester.getTopLeft(find.byKey(const ValueKey('kpi-1'))).dy;
        final y2 = tester.getTopLeft(find.byKey(const ValueKey('kpi-2'))).dy;
        final y3 = tester.getTopLeft(find.byKey(const ValueKey('kpi-3'))).dy;
        expect(y1, y0);
        if (size.width < 600) {
          expect(y2, greaterThan(y0));
        } else {
          expect(y2, y0);
          expect(y3, y0);
        }
      }
      tester.view.reset();
    });

    testWidgets('caption is optional and value uses tabular figures', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          const SizedBox(
            width: 200,
            child: KpiTile(
              icon: CupertinoIcons.chart_bar,
              label: 'Revenue',
              value: '12.00 Br',
            ),
          ),
        ),
      );
      final value = tester.widget<Text>(find.text('12.00 Br'));
      expect(value.style?.fontSize, inInclusiveRange(21, 23));
      expect(value.style?.fontWeight, FontWeight.w700);
      expect(
        value.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
      expect(find.text('+12% vs yesterday'), findsNothing);
    });
  });

  group('DataList, AmountText, EmptyState, SectionCard', () {
    testWidgets('renders header, rows, secondary line and handles taps', (
      tester,
    ) async {
      var tapped = '';
      await tester.pumpWidget(
        host(
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              height: 260,
              child: DataList(
                columns: const ['Qty', 'Amount'],
                rows: [
                  DataListRow(
                    primary: 'Coca-Cola 330ml',
                    secondary: 'SKU-001',
                    values: const ['12', '240.00 Br'],
                    onTap: () => tapped = 'coca',
                  ),
                  DataListRow(
                    primary: 'Pepsi 330ml',
                    secondary: 'SKU-002',
                    values: const ['4', '80.00 Br'],
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Qty'), findsOneWidget);
      expect(find.text('Amount'), findsOneWidget);
      expect(find.text('Coca-Cola 330ml'), findsOneWidget);
      expect(find.text('SKU-001'), findsOneWidget);
      expect(find.text('240.00 Br'), findsOneWidget);
      await tester.tap(find.text('Coca-Cola 330ml'));
      expect(tapped, 'coca');
      expect(tester.takeException(), isNull);
    });

    testWidgets('lazy list scrolls and empty state is one short line', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          Padding(
            padding: const EdgeInsets.all(16),
            child: SizedBox(
              height: 240,
              child: DataList(
                columns: const ['Value'],
                rows: [
                  for (var i = 0; i < 40; i++)
                    DataListRow(
                      primary: 'Row $i',
                      values: ['$i'],
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Row 0'), findsOneWidget);
      expect(find.text('Row 39'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('Row 39'),
        200,
        scrollable: find.descendant(
          of: find.byType(DataList),
          matching: find.byType(Scrollable),
        ),
      );
      expect(find.text('Row 39'), findsOneWidget);

      await tester.pumpWidget(
        host(const EmptyState('No sales yet')),
      );
      expect(find.text('No sales yet'), findsOneWidget);
      expect(find.byType(Icon), findsNothing);
    });

    testWidgets('AmountText formats with MoneyUtils and flags negatives', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          const Column(
            children: [
              AmountText(123456),
              AmountText(-500),
            ],
          ),
        ),
      );
      final positive = tester.widget<Text>(find.text('1,234.56 Br'));
      expect(positive.style?.color, isNot(AppDesign.danger));
      expect(
        positive.style?.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
      final negative = tester.widget<Text>(find.text('-5.00 Br'));
      expect(negative.style?.color, AppDesign.danger);
    });

    testWidgets('SectionCard has a title and no subtitle parameter', (
      tester,
    ) async {
      await tester.pumpWidget(
        host(
          const SectionCard(
            title: 'Top items',
            child: Text('Body'),
          ),
        ),
      );
      expect(find.text('Top items'), findsOneWidget);
      expect(find.text('Body'), findsOneWidget);
      final title = tester.widget<Text>(find.text('Top items'));
      expect(title.style?.fontSize, 15);
      expect(title.style?.fontWeight, FontWeight.w600);
    });
  });

  group('data screens layout at phone and desktop, light and dark', () {
    for (final brightness in Brightness.values) {
      for (final size in const [Size(360, 800), Size(1280, 800)]) {
        testWidgets('kit screen ${brightness.name} ${size.width.toInt()}', (
          tester,
        ) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);
          AppDesign.setMode(brightness);
          final controller = PeriodController(
            clock: () => DateTime(2026, 3, 31),
          );
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            MaterialApp(
              theme: brightness == Brightness.dark
                  ? AppTheme.dark()
                  : AppTheme.light(),
              home: Scaffold(
                backgroundColor: AppDesign.bg,
                appBar: AppBar(
                  title: const Text('Reports'),
                  actions: [PeriodButton(controller: controller)],
                ),
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      PillTabBar(
                        tabs: const [
                          'Sales',
                          'Purchases',
                          'Inventory',
                          'Profit & Loss',
                          'Credit',
                        ],
                        selectedIndex: 0,
                        onSelected: (_) {},
                      ),
                      const SizedBox(height: 12),
                      KpiGrid(
                        children: [
                          for (var i = 0; i < 8; i++)
                            KpiTile(
                              icon: CupertinoIcons.money_dollar_circle,
                              label: 'Credit collected',
                              value: '123,456.78 Br',
                              caption: '+12% vs yesterday',
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SectionCard(
                        title: 'Top items',
                        child: SizedBox(
                          height: 200,
                          child: DataList(
                            columns: const ['Qty', 'Amount'],
                            rows: [
                              for (var i = 0; i < 12; i++)
                                DataListRow(
                                  primary:
                                      'Super Sugar 1kg bulk carton pack $i',
                                  secondary: 'SKU-SUGAR-1KG-$i',
                                  values: const ['12', '1,234.56 Br'],
                                  onTap: () {},
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      const SectionCard(
                        title: 'Amounts',
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            AmountText(123456),
                            AmountText(-250),
                            SizedBox(height: 8),
                            EmptyState('No sales yet'),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(
            tester.widget<Text>(find.text('1,234.56 Br').first).style?.color,
            AppDesign.textHi,
          );
        });
      }
    }
  });
}
