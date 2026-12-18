import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

import '../feedback/friendly_error.dart';
import '../theme/app_design.dart';
import '../theme/data_kit/empty_state.dart';
import '../theme/data_kit/period.dart';
import '../theme/data_kit/period_button.dart';
import 'history_card.dart';
import 'history_models.dart';

/// Shared history screen (mockups 01/02): top bar with the period button and
/// ⋮ menu, search box + filter pills with counts, summary line, entries
/// grouped by day newest first in a 2-column grid on wide screens and 1
/// column below 900 px. Search and pill filters work locally with no reload.
class HistoryScreen extends StatefulWidget {
  final String title;
  final HistorySource source;
  final DataPeriodPreset? initialPeriod;
  final PeriodController? controller;
  final List<Widget> actions;
  final List<MoreMenuItem> moreItems;
  final bool showBack;
  final String emptyText;
  final String searchHint;

  /// Selects a filter pill by key from outside (dashboard tiles).
  final ValueListenable<String?>? filterRequest;
  final String? initialFilterKey;

  /// Fires a reload when it notifies (shell data refresh).
  final Listenable? reloadSignal;

  const HistoryScreen({
    super.key,
    required this.title,
    required this.source,
    this.initialPeriod,
    this.controller,
    this.actions = const [],
    this.moreItems = const [],
    this.showBack = true,
    this.emptyText = 'Nothing here yet',
    this.searchHint = 'Search customer, phone, item or receipt',
    this.filterRequest,
    this.initialFilterKey,
    this.reloadSignal,
  });

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  late final PeriodController _period;
  late final bool _ownsPeriod;
  final TextEditingController _search = TextEditingController();

  List<HistoryEntry> _entries = const [];
  bool _loading = true;
  String? _error;
  String _query = '';
  int _selectedFilter = -1;
  int _loadToken = 0;

  @override
  void initState() {
    super.initState();
    _ownsPeriod = widget.controller == null;
    _period =
        widget.controller ??
        (widget.initialPeriod != null
            ? PeriodController(preset: widget.initialPeriod!)
            : PeriodController.allTime());
    _period.addListener(_load);
    _selectFilterKey(widget.initialFilterKey ?? widget.filterRequest?.value);
    widget.filterRequest?.addListener(_onFilterRequest);
    widget.reloadSignal?.addListener(_load);
    _load();
  }

  void _selectFilterKey(String? key) {
    if (key == null) return;
    final i = widget.source.filters.indexWhere((f) => f.key == key);
    if (i >= 0) _selectedFilter = i + 1;
  }

  void _onFilterRequest() {
    setState(() => _selectFilterKey(widget.filterRequest?.value));
  }

  @override
  void dispose() {
    widget.filterRequest?.removeListener(_onFilterRequest);
    widget.reloadSignal?.removeListener(_load);
    _period.removeListener(_load);
    if (_ownsPeriod) _period.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final token = ++_loadToken;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final loaded = await widget.source.load(_period.range);
      if (!mounted || token != _loadToken) return;
      setState(() {
        _entries = loaded;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || token != _loadToken) return;
      setState(() {
        _loading = false;
        _error = friendlyError(error);
      });
    }
  }

  List<HistoryEntry> get _searched {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return _entries;
    return [
      for (final e in _entries)
        if (e.searchText.contains(q)) e,
    ];
  }

  List<HistoryEntry> get _visible {
    final searched = _searched;
    if (_selectedFilter <= 0) return searched;
    final key = widget.source.filters[_selectedFilter - 1].key;
    return [
      for (final e in searched)
        if (e.filterKeys.contains(key)) e,
    ];
  }

  List<AppPillItem> get _pillItems {
    final searched = _searched;
    final items = <AppPillItem>[AppPillItem('All', count: searched.length)];
    for (final filter in widget.source.filters) {
      items.add(
        AppPillItem(
          filter.label,
          count: searched
              .where((e) => e.filterKeys.contains(filter.key))
              .length,
        ),
      );
    }
    return items;
  }

  List<(DateTime, List<HistoryEntry>)> _grouped(List<HistoryEntry> entries) {
    final map = <DateTime, List<HistoryEntry>>{};
    for (final entry in entries) {
      final day = DateTime(entry.day.year, entry.day.month, entry.day.day);
      map.putIfAbsent(day, () => []).add(entry);
    }
    final days = map.keys.toList()..sort((a, b) => b.compareTo(a));
    return [
      for (final day in days)
        (day, map[day]!..sort((a, b) => b.time.compareTo(a.time))),
    ];
  }

  Future<void> _open(HistoryEntry entry) async {
    await widget.source.open(context, entry);
    if (mounted) _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: widget.title,
        showBack: widget.showBack,
        actions: [
          ...widget.actions,
          PeriodButton(controller: _period),
          if (widget.moreItems.isNotEmpty) MoreMenu(items: widget.moreItems),
        ],
      ),
      body: AppBackground(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final phone = width < 600;
            final wide = width >= 900;
            final side = phone ? 12.0 : 24.0;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(side, 12, side, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (wide)
                        Row(
                          children: [
                            Expanded(
                              child: SearchBox(
                                controller: _search,
                                hint: widget.searchHint,
                                onChanged: (v) => setState(() => _query = v),
                                onClear: () {
                                  _search.clear();
                                  setState(() => _query = '');
                                },
                              ),
                            ),
                            const SizedBox(width: 14),
                            Flexible(
                              child: AppPillBar(
                                items: _pillItems,
                                selectedIndex: _selectedFilter,
                                onSelect: (i) =>
                                    setState(() => _selectedFilter = i),
                              ),
                            ),
                          ],
                        )
                      else ...[
                        SearchBox(
                          controller: _search,
                          hint: widget.searchHint,
                          onChanged: (v) => setState(() => _query = v),
                          onClear: () {
                            _search.clear();
                            setState(() => _query = '');
                          },
                        ),
                        const SizedBox(height: 10),
                        AppPillBar(
                          items: _pillItems,
                          selectedIndex: _selectedFilter,
                          onSelect: (i) => setState(() => _selectedFilter = i),
                        ),
                      ],
                      const SizedBox(height: 10),
                      _SummaryLine(summary: widget.source.summarize(_visible)),
                    ],
                  ),
                ),
                Expanded(child: _buildBody(constraints.maxWidth, side, wide)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildBody(double maxWidth, double side, bool wide) {
    if (_loading && _entries.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _entries.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: TextStyle(color: AppDesign.textSecondary, fontSize: 13),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: _load, child: const Text('Retry')),
          ],
        ),
      );
    }

    final visible = _visible;
    final contentWidth = maxWidth - side * 2;
    const gap = 16.0;
    final columns = wide ? 2 : 1;
    final cardWidth = columns == 2 ? (contentWidth - gap) / 2 : contentWidth;

    final children = <Widget>[];
    if (visible.isEmpty) {
      children.add(SizedBox(height: 220, child: EmptyState(widget.emptyText)));
    } else {
      final groups = _grouped(visible);
      for (final (day, entries) in groups) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 6, bottom: 8),
            child: Text(
              formatHistoryDay(day),
              style: TextStyle(
                color: AppDesign.textSecondary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ),
        );
        children.add(
          Wrap(
            spacing: gap,
            runSpacing: 12,
            children: [
              for (final entry in entries)
                SizedBox(
                  width: cardWidth,
                  child: HistoryCard(entry: entry, onTap: () => _open(entry)),
                ),
            ],
          ),
        );
        children.add(const SizedBox(height: 12));
      }
    }

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(side, 0, side, 24),
        children: children,
      ),
    );
  }
}

class _SummaryLine extends StatelessWidget {
  final HistorySummary summary;

  const _SummaryLine({required this.summary});

  @override
  Widget build(BuildContext context) {
    if (summary.items.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 18,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final item in summary.items)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                item.label,
                style: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 12,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
              if (item.valueText.isNotEmpty) ...[
                const SizedBox(width: 4),
                Text(
                  item.valueText,
                  style: TextStyle(
                    color: switch (item.tone) {
                      HistorySummaryTone.normal => AppDesign.textSecondary,
                      HistorySummaryTone.green => AppDesign.amountGreen,
                      HistorySummaryTone.amber => AppDesign.amountAmber,
                      HistorySummaryTone.red => AppDesign.amountRed,
                    },
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
              ],
            ],
          ),
      ],
    );
  }
}

/// History cards for an already-loaded list, embedded in another screen's
/// scroll (register day tabs, customer credit). 2 columns at ≥ 900 px, else
/// 1 (U10). Not scrollable itself.
class HistoryEntryGrid extends StatelessWidget {
  final List<HistoryEntry> entries;
  final ValueChanged<HistoryEntry>? onOpen;
  final String emptyText;

  const HistoryEntryGrid({
    super.key,
    required this.entries,
    this.onOpen,
    this.emptyText = 'Nothing here yet',
  });

  @override
  Widget build(BuildContext context) {
    if (entries.isEmpty) {
      return SizedBox(height: 160, child: EmptyState(emptyText));
    }
    final ordered = [...entries]..sort((a, b) => b.time.compareTo(a.time));
    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 16.0;
        final columns = constraints.maxWidth >= 760 ? 2 : 1;
        final width = columns == 2
            ? (constraints.maxWidth - gap) / 2
            : constraints.maxWidth;
        return Wrap(
          spacing: gap,
          runSpacing: 12,
          children: [
            for (final entry in ordered)
              SizedBox(
                width: width,
                child: HistoryCard(
                  entry: entry,
                  onTap: onOpen == null ? null : () => onOpen!(entry),
                ),
              ),
          ],
        );
      },
    );
  }
}
