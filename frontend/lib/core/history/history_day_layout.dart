import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../shell/refresh.dart';
import '../theme/app_design.dart';
import '../theme/data_kit/empty_state.dart';
import '../theme/ui_kit/ui_kit.dart';
import '../utils/date_formatter.dart';
import '../utils/plural.dart';
import 'history_card.dart';
import 'history_models.dart';

String _dayTitle(DateTime day) {
  const weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  return '${weekdays[day.weekday - 1]} ${formatDayMonthShort(day)}';
}

DateTime _dayOf(HistoryEntry e) => DateTime(e.day.year, e.day.month, e.day.day);

class HistoryDayLayout extends StatefulWidget {
  final List<HistoryEntry> entries;
  final HistorySummary Function(List<HistoryEntry>) summarize;
  final List<HistoryFilter> filters;
  final Future<void> Function(HistoryEntry) onOpen;
  final String emptyText;
  final String searchHint;
  final String? initialFilterKey;
  final bool embedded;
  final Future<void> Function()? onRefresh;

  const HistoryDayLayout({
    super.key,
    required this.entries,
    required this.summarize,
    required this.filters,
    required this.onOpen,
    this.emptyText = 'Nothing here yet',
    this.searchHint = 'Search this day',
    this.initialFilterKey,
    this.embedded = false,
    this.onRefresh,
  });

  @override
  State<HistoryDayLayout> createState() => _HistoryDayLayoutState();
}

class _HistoryDayLayoutState extends State<HistoryDayLayout> {
  late final ValueNotifier<List<HistoryEntry>> _entries = ValueNotifier(
    widget.entries,
  );
  DateTime? _selected;
  String? _filter;
  final _search = TextEditingController();

  @override
  void initState() {
    super.initState();
    _filter = widget.initialFilterKey;
    if (widget.entries.isNotEmpty) {
      _selected = widget.entries
          .map(_dayOf)
          .reduce((a, b) => a.isAfter(b) ? a : b);
    }
  }

  @override
  void didUpdateWidget(covariant HistoryDayLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialFilterKey != oldWidget.initialFilterKey) {
      _filter = widget.initialFilterKey;
    }
    if (!widget.entries.any((e) => _dayOf(e) == _selected)) {
      _selected = widget.entries.isEmpty
          ? null
          : widget.entries.map(_dayOf).reduce((a, b) => a.isAfter(b) ? a : b);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _entries.value = widget.entries;
    });
  }

  @override
  void dispose() {
    _entries.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _openDay(DateTime day) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => _HistoryPhoneDay(
          day: day,
          entries: _entries,
          summarize: widget.summarize,
          filters: widget.filters,
          onOpen: widget.onOpen,
          initialFilterKey: _filter,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final grouped = <DateTime, List<HistoryEntry>>{};
    for (final e in widget.entries) {
      grouped.putIfAbsent(_dayOf(e), () => []).add(e);
    }
    final days = grouped.keys.toList()..sort((a, b) => b.compareTo(a));
    if (days.isEmpty) {
      final empty = SizedBox(height: 160, child: EmptyState(widget.emptyText));
      if (!widget.embedded && widget.onRefresh != null) {
        return RefreshIndicator(
          onRefresh: () => refreshNow(context, widget.onRefresh!),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: [empty],
          ),
        );
      }
      return empty;
    }
    final selected = grouped.containsKey(_selected) ? _selected! : days.first;
    Widget dayCard(DateTime day, bool wide) => Padding(
      padding: EdgeInsets.only(bottom: isPhone(context) ? 0 : 10),
      child: HistoryDayCard(
        day: day,
        summary: widget.summarize(grouped[day]!),
        count: grouped[day]!.length,
        selected: wide && day == selected,
        chevron: !wide,
        onTap: () {
          if (wide) {
            setState(() => _selected = day);
          } else {
            _openDay(day);
          }
        },
      ),
    );
    Widget panel() => _HistoryDayPanel(
      key: ValueKey(selected),
      day: selected,
      entries: grouped[selected]!,
      filters: widget.filters,
      onOpen: widget.onOpen,
      filter: _filter,
      search: _search,
      onFilter: (key) => setState(() => _filter = key),
      onSearch: () => setState(() {}),
      embedded: widget.embedded,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 900;
        Widget scroll(List<Widget> children) {
          Widget list = ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(14),
            children: children,
          );
          if (widget.onRefresh != null) {
            list = RefreshIndicator(
              onRefresh: () => refreshNow(context, widget.onRefresh!),
              child: list,
            );
          }
          return list;
        }

        if (!wide) {
          final cards = [for (final d in days) dayCard(d, false)];
          return widget.embedded ? Column(children: cards) : scroll(cards);
        }
        final cards = [for (final d in days) dayCard(d, true)];
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 330,
              child: widget.embedded ? Column(children: cards) : scroll(cards),
            ),
            Expanded(
              child: widget.embedded
                  ? Padding(
                      padding: const EdgeInsets.only(left: 16),
                      child: panel(),
                    )
                  : SingleChildScrollView(
                      padding: const EdgeInsets.all(16),
                      child: panel(),
                    ),
            ),
          ],
        );
      },
    );
  }
}

class HistoryDayCard extends StatelessWidget {
  final DateTime day;
  final HistorySummary summary;
  final int count;
  final bool selected;
  final bool chevron;
  final VoidCallback onTap;
  const HistoryDayCard({
    super.key,
    required this.day,
    required this.summary,
    required this.count,
    required this.onTap,
    this.selected = false,
    this.chevron = false,
  });

  @override
  Widget build(BuildContext context) {
    final now = toAddisAbabaTime(DateTime.now());
    final today = DateTime(now.year, now.month, now.day);
    final yesterday = DateTime(now.year, now.month, now.day - 1);
    final prefix = day == today
        ? 'Today · '
        : day == yesterday
        ? 'Yesterday · '
        : '';
    final items = summary.items;
    final line = items.isEmpty
        ? plural(count, 'entry', 'entries')
        : '${items.first.label}${items.length > 1 && items[1].valueText.isNotEmpty ? ' · ${items[1].valueText}' : ''}';
    final rest = items
        .skip(2)
        .map((i) => '${i.label} ${i.valueText}'.trim())
        .join(' · ');
    if (isPhone(context)) {
      return PhoneBand(
        child: PhoneRow(
          '$prefix${_dayTitle(day)}',
          sub: [
            if (items.isEmpty) line else items.first.label,
            if (rest.isNotEmpty) rest,
          ].join('\n'),
          value: items.length > 1 && items[1].valueText.isNotEmpty
              ? items[1].valueText
              : null,
          onTap: onTap,
        ),
      );
    }
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: BorderRadius.circular(AppDesign.cardRadius),
            border: Border.all(
              color: selected ? AppDesign.primary : AppDesign.cardBorder,
              width: selected ? 1.6 : 1,
            ),
            boxShadow: AppDesign.softCardShadow,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '$prefix${_dayTitle(day)}',
                      style: TextStyle(
                        color: AppDesign.textStrong,
                        fontWeight: FontWeight.w700,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      line,
                      style: TextStyle(
                        color: AppDesign.textSecondary,
                        fontSize: 12.5,
                      ),
                    ),
                    if (rest.isNotEmpty) ...[
                      const SizedBox(height: 3),
                      Text(
                        rest,
                        style: TextStyle(
                          color: AppDesign.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (chevron) const Icon(Icons.chevron_right),
            ],
          ),
        ),
      ),
    );
  }
}

class _HistoryDayPanel extends StatelessWidget {
  final DateTime day;
  final List<HistoryEntry> entries;
  final List<HistoryFilter> filters;
  final Future<void> Function(HistoryEntry) onOpen;
  final String? filter;
  final TextEditingController search;
  final ValueChanged<String?> onFilter;
  final VoidCallback onSearch;
  final bool embedded;
  const _HistoryDayPanel({
    super.key,
    required this.day,
    required this.entries,
    required this.filters,
    required this.onOpen,
    required this.filter,
    required this.search,
    required this.onFilter,
    required this.onSearch,
    required this.embedded,
  });

  @override
  Widget build(BuildContext context) {
    final q = search.text.trim().toLowerCase();
    final index = filters.indexWhere((f) => f.key == filter);
    final visible =
        entries
            .where(
              (e) =>
                  (index < 0 || e.filterKeys.contains(filter)) &&
                  (q.isEmpty || e.searchText.contains(q)),
            )
            .toList()
          ..sort((a, b) => b.time.compareTo(a.time));
    final phone = isPhone(context);
    final searchBox = SearchBox(
      controller: search,
      hint: 'Search this day',
      onChanged: (_) => onSearch(),
      onClear: () {
        search.clear();
        onSearch();
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The phone page already carries the day in its header.
        if (!phone || embedded)
          Text(
            formatHistoryDay(day),
            style: TextStyle(
              color: AppDesign.textStrong,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
        const SizedBox(height: 10),
        if (phone) ...[searchBox, const SizedBox(height: 10)],
        if (!phone || filters.isNotEmpty) ...[
          AppPillBar(
            items: [
              AppPillItem('All', count: entries.length),
              for (final f in filters)
                AppPillItem(
                  f.label,
                  count: entries
                      .where((e) => e.filterKeys.contains(f.key))
                      .length,
                ),
            ],
            selectedIndex: index + 1,
            onSelect: (i) => onFilter(i == 0 ? null : filters[i - 1].key),
            padding: EdgeInsets.zero,
          ),
          const SizedBox(height: 10),
        ],
        if (!phone) ...[searchBox, const SizedBox(height: 12)],
        if (visible.isEmpty)
          const SizedBox(height: 120, child: EmptyState('No matching entries')),
        for (final e in visible)
          Padding(
            padding: EdgeInsets.only(bottom: phone ? 10 : 12),
            child: HistoryCard(
              entry: e,
              onTap: () => onOpen(e),
              // The phone page is one day: the card needs only the time.
              now: phone ? day : null,
            ),
          ),
      ],
    );
  }
}

class _HistoryPhoneDay extends StatefulWidget {
  final DateTime day;
  final ValueListenable<List<HistoryEntry>> entries;
  final HistorySummary Function(List<HistoryEntry>) summarize;
  final List<HistoryFilter> filters;
  final Future<void> Function(HistoryEntry) onOpen;
  final String? initialFilterKey;
  const _HistoryPhoneDay({
    required this.day,
    required this.entries,
    required this.summarize,
    required this.filters,
    required this.onOpen,
    this.initialFilterKey,
  });
  @override
  State<_HistoryPhoneDay> createState() => _HistoryPhoneDayState();
}

class _HistoryPhoneDayState extends State<_HistoryPhoneDay> {
  final search = TextEditingController();
  String? filter;
  @override
  void initState() {
    super.initState();
    filter = widget.initialFilterKey;
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<List<HistoryEntry>>(
        valueListenable: widget.entries,
        builder: (context, all, _) {
          final entries = all.where((e) => _dayOf(e) == widget.day).toList();
          if (entries.isEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && ModalRoute.of(context)?.isCurrent == true) {
                Navigator.of(context).pop();
              }
            });
          }
          final summary = widget.summarize(entries).items;
          final money = [
            for (final i in summary.skip(1))
              if (i.valueText.isNotEmpty) i,
          ];
          return Scaffold(
            backgroundColor: AppDesign.screenBg,
            appBar: AppTopBar(
              title: _dayTitle(widget.day),
              chips: [
                if (summary.isNotEmpty)
                  StatusChip(
                    '${summary.first.valueText} ${summary.first.label}'.trim(),
                  ),
              ],
            ),
            body: AppBackground(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                children: [
                  if (money.isNotEmpty) _DayMoney(money),
                  _HistoryDayPanel(
                    day: widget.day,
                    entries: entries,
                    filters: widget.filters,
                    onOpen: widget.onOpen,
                    filter: filter,
                    search: search,
                    onFilter: (v) => setState(() => filter = v),
                    onSearch: () => setState(() {}),
                    embedded: false,
                  ),
                ],
              ),
            ),
          );
        },
      );
}

/// The day's money on top of the phone page: one total on one line, or Total,
/// Cash, Bank and Loan side by side.
class _DayMoney extends StatelessWidget {
  final List<HistorySummaryItem> items;
  const _DayMoney(this.items);

  @override
  Widget build(BuildContext context) {
    Widget label(String text) => Text(
      text,
      style: AppDesign.body(color: AppDesign.textSecondary, fontSize: 12.5),
    );
    Widget value(HistorySummaryItem i, double size) => FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        i.valueText,
        style: AppDesign.data(
          fontSize: size,
          weight: FontWeight.w700,
          color: switch (i.tone) {
            HistorySummaryTone.normal => AppDesign.textStrong,
            HistorySummaryTone.green => AppDesign.amountGreen,
            HistorySummaryTone.amber => AppDesign.amountAmber,
            HistorySummaryTone.red => AppDesign.amountRed,
          },
        ),
      ),
    );
    return PhoneBand(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: items.length == 1
            ? Row(
                children: [
                  Expanded(child: label('${items.single.label} for the day')),
                  value(items.single, 17),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final (n, i) in items.indexed) ...[
                    if (n > 0) const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [label(i.label), value(i, 15)],
                      ),
                    ),
                  ],
                ],
              ),
      ),
    );
  }
}
