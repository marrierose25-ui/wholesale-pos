import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../dashboard/sales_by_day_screen.dart';
import 'cash_history_screen.dart';

/// The single Register History view, opened from the Register screen's one
/// "Register History" button: every cash movement grouped by day, newest
/// first, with search and a period (date) picker. Tap a day to open that
/// day's compact register history (Sales / Credits / Debits tabs and the net
/// drawer change) in [RegisterDayScreen].
class RegisterHistoryScreen extends StatefulWidget {
  final ShiftRepository shiftRepository;
  final SaleRepository saleRepository;
  final User currentUser;

  /// Collect-later ledger — forwarded to the day detail so collect-later
  /// receipts can show per-line collected / waiting / cancelled figures.
  final PickupRepository? pickupRepository;

  const RegisterHistoryScreen({
    super.key,
    required this.shiftRepository,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
  });

  @override
  State<RegisterHistoryScreen> createState() => RegisterHistoryScreenState();
}

class RegisterHistoryScreenState extends State<RegisterHistoryScreen> {
  List<_MovementDayGroup> _days = [];

  /// Every movement, unfiltered — used so a tapped day always shows its
  /// complete picture (all types) even when a tab/search narrows the list.
  List<CashMovement> _all = [];
  bool _isLoading = true;
  String? _error;

  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;

  final PeriodController _periodController = PeriodController.allTime();

  @override
  void initState() {
    super.initState();
    _periodController.addListener(_onPeriodChanged);
    load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _periodController.removeListener(_onPeriodChanged);
    _periodController.dispose();
    super.dispose();
  }

  void _onPeriodChanged() => load();

  bool get _hasActiveFilters =>
      _searchController.text.isNotEmpty || !_periodController.isAllTime;

  /// The day window the period picker currently selects (null = all time).
  DateRange? get _activeWindow =>
      _periodController.isAllTime ? null : _periodController.range;

  Future<void> load({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _error = null;
      });
    }
    try {
      final movements = await widget.shiftRepository.getCashMovements(
        userId: widget.currentUser.id,
      );
      _all = movements;

      // Fetch shifts so we can show days that had a register opened/closed
      // even if there were zero cash movements.
      final shifts = await widget.shiftRepository.getShiftHistory(
        userId: widget.currentUser.id,
      );

      final sales = await widget.saleRepository.getSales(
        userId: widget.currentUser.id,
        status: 'COMPLETED',
      );
      final cashByDay = <DateTime, int>{};
      for (final s in sales) {
        if (s.paymentMethod != 'CASH') continue;
        final t = s.createdAt;
        final key = DateTime(t.year, t.month, t.day);
        cashByDay[key] = (cashByDay[key] ?? 0) + s.totalMinorUnits;
      }

      final text = _searchController.text.trim().toLowerCase();
      final window = _activeWindow;

      final visible = movements.where((m) {
        if (window != null && !window.contains(m.createdAt)) {
          return false;
        }
        if (text.isNotEmpty) {
          final haystack = [
            m.reason,
            m.userName ?? '',
            MoneyUtils.formatBr(m.amountMinorUnits),
          ].join(' ').toLowerCase();
          if (!haystack.contains(text)) return false;
        }
        return true;
      }).toList();

      final buckets = <DateTime, List<CashMovement>>{};
      final allDays = <DateTime>{};

      // 1. Add days from cash movements
      for (final m in visible) {
        final t = m.createdAt;
        final key = DateTime(t.year, t.month, t.day);
        (buckets[key] ??= []).add(m);
        allDays.add(key);
      }

      // 2. Add days from shifts (even if they have 0 movements)
      for (final shift in shifts) {
        if (window != null && !window.contains(shift.openedAt)) continue;
        if (text.isNotEmpty) continue;
        final t = shift.openedAt;
        allDays.add(DateTime(t.year, t.month, t.day));
      }

      final keys = allDays.toList()..sort((a, b) => b.compareTo(a));

      if (!mounted) return;
      setState(() {
        _days = [
          for (final k in keys)
            _MovementDayGroup(k, buckets[k] ?? [], cashByDay[k] ?? 0),
        ];
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = e.toString().replaceAll('Exception: ', '');
      });
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), load);
  }

  void _clearFilters() {
    _searchController.clear();
    _periodController.selectAllTime();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      body: AppBackground(
        child: RefreshIndicator(
          onRefresh: () => load(silent: true),
          child: CustomScrollView(
            slivers: [
              IosLargeTitle.sliver(
                context,
                title: 'Register History',
                actions: [
                  PeriodButton(controller: _periodController),
                  IconButton(
                    icon: const Icon(CupertinoIcons.arrow_clockwise),
                    onPressed: load,
                  ),
                ],
              ),
              SliverToBoxAdapter(child: _buildFilterBar()),
              ..._buildBodySlivers(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilterBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _searchController,
            decoration: InputDecoration(
              hintText: 'Search reason, user, amount...',
              prefixIcon: const Icon(CupertinoIcons.search),
              suffixIcon: _searchController.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear search',
                      icon: const Icon(CupertinoIcons.xmark),
                      onPressed: () {
                        _searchController.clear();
                        load();
                      },
                    ),
            ),
            onChanged: _onSearchChanged,
            onSubmitted: (_) => load(),
          ),
          if (_hasActiveFilters) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _clearFilters,
                child: const Text('Clear Filters'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildBodySlivers() {
    if (_isLoading && _days.isEmpty) {
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_error != null && _days.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_error!),
                const SizedBox(height: 8),
                TextButton(onPressed: load, child: const Text('Retry')),
              ],
            ),
          ),
        ),
      ];
    }
    if (_days.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                _hasActiveFilters
                    ? 'No movements match these filters.'
                    : 'No register history recorded yet.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppDesign.textLo),
              ),
            ),
          ),
        ),
      ];
    }
    var movementCount = 0;
    for (final group in _days) {
      movementCount += group.movements.length;
    }
    final slivers = <Widget>[
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
        sliver: SliverToBoxAdapter(
          child: KpiGrid(
            children: [
              KpiTile(
                icon: CupertinoIcons.calendar,
                label: 'Days',
                value: '${_days.length}',
                accent: AppDesign.primary,
              ),
              KpiTile(
                icon: CupertinoIcons.list_bullet,
                label: 'Movements',
                value: '$movementCount',
                accent: AppDesign.blue,
              ),
            ],
          ),
        ),
      ),
    ];
    for (final group in _days) {
      final relative = _relativeLabel(group.day);
      final countLabel =
          '${group.movements.length} movement${group.movements.length == 1 ? '' : 's'}';
      final net = group.netMinorUnits;
      final netText =
          '${net > 0 ? '+' : net < 0 ? '-' : ''}'
          '${MoneyUtils.formatBr(net.abs())}';
      slivers.add(
        SliverPersistentHeader(
          pinned: true,
          delegate: DataDayHeaderDelegate(
            child: DataDayHeader(
              title: SalesByDayScreen.formatDay(group.day),
              secondary: relative.isEmpty
                  ? countLabel
                  : '$relative · $countLabel',
              trailing: netText,
              onTap: () => _openDay(group),
            ),
          ),
        ),
      );
      final rows = [
        for (final movement in group.movements)
          DataListRow(
            primary: movement.reason,
            secondary: [
              formatAddisTime(movement.createdAt),
              movement.isDeposit
                  ? 'Credit'
                  : movement.type == 'EXPENSE'
                  ? 'Expense'
                  : 'Debit',
              if ((movement.userName ?? '').trim().isNotEmpty)
                movement.userName!.trim(),
            ].join(' · '),
            values: [
              '${movement.isDeposit ? '+' : '-'}'
                  '${MoneyUtils.formatBr(movement.amountMinorUnits)}',
            ],
            onTap: () => _openDay(group),
          ),
      ];
      slivers.add(
        SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) => ColoredBox(
              color: AppDesign.card,
              child: DataListRowTile(
                row: rows[index],
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
            ),
            childCount: rows.length,
          ),
        ),
      );
    }
    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: 24)));
    return slivers;
  }

  String _relativeLabel(DateTime day) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    return '';
  }

  void _openDay(_MovementDayGroup group) {
    // Always the complete day (ignores the active search filter).
    final dayMovements = _all.where((m) {
      final t = m.createdAt;
      return t.year == group.day.year &&
          t.month == group.day.month &&
          t.day == group.day.day;
    }).toList();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RegisterDayScreen(
          saleRepository: widget.saleRepository,
          pickupRepository: widget.pickupRepository,
          currentUser: widget.currentUser,
          day: group.day,
          movements: dayMovements,
        ),
      ),
    );
  }
}

/// One calendar day of cash movements plus that day's cash sales (for the net).
class _MovementDayGroup {
  final DateTime day;
  final List<CashMovement> movements;
  final int cashSalesMinorUnits;

  _MovementDayGroup(this.day, this.movements, this.cashSalesMinorUnits);

  /// Net drawer change: cash sales + credits − debits — the same figure the
  /// day detail reports, so the list and the drill-down always agree.
  int get netMinorUnits =>
      cashSalesMinorUnits +
      movements.fold(0, (sum, m) {
        return sum + (m.isDeposit ? m.amountMinorUnits : -m.amountMinorUnits);
      });
}
