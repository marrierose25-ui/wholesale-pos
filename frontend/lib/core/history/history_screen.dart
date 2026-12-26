import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

import '../shell/refresh.dart';
import '../theme/app_design.dart';
import '../theme/data_kit/empty_state.dart';
import '../theme/data_kit/period.dart';
import '../theme/data_kit/period_button.dart';
import 'history_card.dart';
import 'history_day_layout.dart';
import 'history_models.dart';
import '../feedback/feedback.dart';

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
            : PeriodController(preset: DataPeriodPreset.thisMonth));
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

  Future<void> _open(HistoryEntry entry) async {
    await once(this, () => widget.source.open(context, entry));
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
          if (!isPhone(context)) ...widget.actions,
          PeriodButton(controller: _period),
          RefreshButton(onRefresh: _load),
          if (widget.moreItems.isNotEmpty) MoreMenu(items: widget.moreItems),
        ],
      ),
      bottomNavigationBar: PhoneActionBar.of(context, widget.actions),
      body: AppBackground(
        child: _loading && _entries.isEmpty
            ? const Center(child: CircularProgressIndicator())
            : _error != null && _entries.isEmpty
              ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Text(_error!, textAlign: TextAlign.center),
                  TextButton(onPressed: _load, child: const Text('Retry')),
                ]))
              : Column(children: [Expanded(child: HistoryDayLayout(entries: _entries,
                  summarize: widget.source.summarize, filters: widget.source.filters,
                  onOpen: _open, emptyText: widget.emptyText, searchHint: widget.searchHint,
                  initialFilterKey: _selectedFilter > 0 &&
                      _selectedFilter <= widget.source.filters.length
                      ? widget.source.filters[_selectedFilter - 1].key : null,
                  onRefresh: _load))]),
      ),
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
          runSpacing: isPhone(context) ? 0 : 12,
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
