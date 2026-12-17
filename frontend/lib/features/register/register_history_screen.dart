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
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';

/// The single Register History view, opened from the Register screen's one
/// "Register History" button: every cash movement grouped by day, newest
/// first, with search and a period (date) picker. Tap a day to open that
/// day's compact register history (Sales / Credits / Debits tabs and the net
/// drawer change) in [RegisterDayScreen].
class RegisterHistoryScreen extends StatefulWidget {
  final ShiftRepository shiftRepository;
  final SaleRepository saleRepository;
  final User currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;

  const RegisterHistoryScreen({
    super.key,
    required this.shiftRepository,
    required this.saleRepository,
    required this.currentUser,
    this.pickupRepository,
    this.creditRepository,
  });

  @override
  State<RegisterHistoryScreen> createState() => RegisterHistoryScreenState();
}

class RegisterHistoryScreenState extends State<RegisterHistoryScreen> {
  List<Shift> _shifts = [];

  /// Every movement, unfiltered — used so a tapped day always shows its
  /// complete picture (all types) even when a tab/search narrows the list.
  List<CashMovement> _all = [];
  bool _isLoading = true;
  String? _error;

  final TextEditingController _searchController = TextEditingController();
  Timer? _searchDebounce;

  ReportPeriod _period = ReportPeriod.allTime;
  DateTimeRange? _customRange;

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  bool get _hasActiveFilters =>
      _searchController.text.isNotEmpty || _period != ReportPeriod.allTime;

  /// The day window the period picker currently selects (null = all time).
  DateRange? get _activeWindow {
    if (_period == ReportPeriod.allTime) return null;
    final range = _period.toDateRange();
    if (range != null) return range;
    final custom = _customRange;
    if (custom == null) return null;
    return DateRange.custom(custom.start, custom.end);
  }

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

      final text = _searchController.text.trim().toLowerCase();
      final window = _activeWindow;
      final visibleShifts = shifts.where((shift) {
        if (window != null && !window.contains(shift.openedAt)) return false;
        if (text.isNotEmpty) {
          final haystack = [
            shift.cashierName ?? shift.cashierId,
            shift.status,
          ].join(' ').toLowerCase();
          if (!haystack.contains(text)) return false;
        }
        return true;
      }).toList();

      if (!mounted) return;
      setState(() {
        _shifts = visibleShifts;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = friendlyError(e);
      });
    }
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 350), load);
  }

  void _clearFilters() {
    _searchController.clear();
    setState(() {
      _period = ReportPeriod.allTime;
      _customRange = null;
    });
    load();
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
          const SizedBox(height: 10),
          Row(
            children: [
              PeriodDropdown(
                value: _period,
                customRange: _customRange,
                onChanged: (period, range) {
                  setState(() {
                    _period = period;
                    _customRange = range;
                  });
                  load();
                },
              ),
              if (_hasActiveFilters)
                TextButton(
                  onPressed: _clearFilters,
                  child: const Text('Clear Filters'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildBodySlivers() {
    if (_isLoading && _shifts.isEmpty) {
      return const [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    if (_error != null && _shifts.isEmpty) {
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
    if (_shifts.isEmpty) {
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
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
        sliver: SliverToBoxAdapter(
          child: HistoryTable(
            printTitle: 'Register history',
            columns: const [
              'No.',
              'Date',
              'Cashier',
              'Opened',
              'Closed',
              'Expected',
              'Counted',
              'Difference',
            ],
            columnWidths: const [44, 110, 120, 70, 70, 100, 100, 100],
            rows: [
              for (var i = 0; i < _shifts.length; i++)
                HistoryTableRow([
                  '${i + 1}',
                  SalesByDayScreen.formatDay(_shifts[i].openedAt),
                  _shifts[i].cashierName ?? _shifts[i].cashierId,
                  formatAddisTime(_shifts[i].openedAt),
                  _shifts[i].closedAt == null
                      ? '—'
                      : formatAddisTime(_shifts[i].closedAt!),
                  _shifts[i].expectedCashMinorUnits == null
                      ? '—'
                      : MoneyUtils.formatBr(_shifts[i].expectedCashMinorUnits!),
                  _shifts[i].closingCashMinorUnits == null
                      ? '—'
                      : MoneyUtils.formatBr(_shifts[i].closingCashMinorUnits!),
                  _shifts[i].discrepancy == null
                      ? '—'
                      : '${_shifts[i].discrepancy! > 0
                                ? '+'
                                : _shifts[i].discrepancy! < 0
                                ? '-'
                                : ''}'
                            '${MoneyUtils.formatBr(_shifts[i].discrepancy!.abs())}',
                ], onTap: () => _openShift(_shifts[i])),
            ],
          ),
        ),
      ),
    ];
  }

  Future<void> _openShift(Shift shift) async {
    final t = shift.openedAt;
    final day = DateTime(t.year, t.month, t.day);
    final dayMovements = _all.where((m) {
      final mt = m.createdAt;
      return mt.year == day.year && mt.month == day.month && mt.day == day.day;
    }).toList();
    Map<String, int> summary = const {};
    try {
      summary = await widget.shiftRepository.getShiftSummary(
        shift,
        userId: widget.currentUser.id,
      );
    } catch (_) {
      summary = const {};
    }
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RegisterDayScreen(
          saleRepository: widget.saleRepository,
          pickupRepository: widget.pickupRepository,
          creditRepository: widget.creditRepository,
          currentUser: widget.currentUser,
          day: day,
          movements: dayMovements,
          shift: shift,
          shiftSummary: summary,
        ),
      ),
    );
  }
}
