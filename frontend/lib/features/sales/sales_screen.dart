import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/theme/app_design.dart';
import 'new_sale_screen.dart';

/// The POS screen. The redesign trims it to a single action: tapping "New
/// Sale" opens [NewSaleScreen], the single-page checkout that picks the
/// selling store, captures inventory-linked item rows, customer, payment
/// method and reason, then records the sale and hands off to the register.
class SalesScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final ShiftRepository shiftRepository;

  /// Direct-deduction inventory lookup for the New Sale dialog. Null on
  /// backends without the inventory foundation — the dialog then stays
  /// manual-only, exactly as before.
  final PosInventoryRepository? inventoryRepository;

  /// Customer credit directory — required on the checkout form whenever a
  /// loan remainder exists so the debt lands on a real customer record.
  final CreditRepository? creditRepository;
  final String deviceId;
  final User currentUser;
  final VoidCallback onSaleCompleted;

  const SalesScreen({
    super.key,
    required this.saleRepository,
    required this.shiftRepository,
    this.inventoryRepository,
    this.creditRepository,
    required this.deviceId,
    required this.currentUser,
    required this.onSaleCompleted,
  });

  @override
  State<SalesScreen> createState() => SalesScreenState();
}

class SalesScreenState extends State<SalesScreen> {
  bool _isProcessing = false;

  /// Today's tally for the status strip — loaded silently and refreshed
  /// after every recorded sale so the numbers are never stale.
  Map<String, int> _todayStats = const {};

  @override
  void initState() {
    super.initState();
    loadShift();
    _loadTodayStats();
  }

  Future<void> _loadTodayStats() async {
    try {
      final stats = await widget.saleRepository.getDashboardStats(
        userId: widget.currentUser.id,
        period: DateRange.today(),
      );
      if (mounted) setState(() => _todayStats = stats);
    } catch (_) {
      // The strip is decorative context — a failed read just leaves dashes.
    }
  }

  /// The POS header's refresh action and the shell's tab hook: re-read the
  /// tally and make sure the shift is still open. The tally used to refresh
  /// only after a recorded sale, so landing on a stale tab showed yesterday's
  /// numbers until the next sale.
  Future<void> refresh() async {
    await Future.wait<void>([loadShift(), _loadTodayStats()]);
  }

  /// Guarantees a perpetual open shift so a sale can always be recorded. Safe
  /// to call again from the shell's refresh hook (it is idempotent).
  Future<void> loadShift() async {
    try {
      await widget.shiftRepository.ensureActiveShift(
        widget.currentUser.id,
        userId: widget.currentUser.id,
      );
    } catch (_) {
      // A missing shift surfaces at post time inside the sale form.
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  /// Opens the single-page sale form. Every sale must come out of a
  /// store-enabled inventory record, so without a [PosInventoryRepository]
  /// there is nothing to sell from and the button explains instead of
  /// opening a form that could only fail.
  Future<void> _newSale() async {
    if (_isProcessing) return;
    final inventory = widget.inventoryRepository;
    if (inventory == null) {
      _showMessage(
        'Inventory lookup is unavailable on this device, so sales cannot '
        'be recorded.',
      );
      return;
    }
    // Every sale is booked against a directory customer now, so a backend
    // without the credit repository cannot open the checkout at all.
    if (widget.creditRepository == null) {
      _showMessage(
        'The customer directory is unavailable on this device, so sales '
        'cannot be recorded.',
      );
      return;
    }
    setState(() => _isProcessing = true);
    try {
      final result = await Navigator.of(context).push<(String, String?)>(
        MaterialPageRoute<(String, String?)>(
          builder: (_) => NewSaleScreen(
            saleRepository: widget.saleRepository,
            shiftRepository: widget.shiftRepository,
            inventoryRepository: inventory,
            creditRepository: widget.creditRepository,
            deviceId: widget.deviceId,
            currentUser: widget.currentUser,
            onDataChanged: _loadTodayStats,
          ),
        ),
      );
      if (result == null || !mounted) return;
      _showMessage(result.$2 ?? 'Sale ${result.$1} recorded');
      widget.onSaleCompleted();
      _loadTodayStats();
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppBar(
        title: const Text('Point of Sale'),
        actions: [
          IconButton(
            icon: const Icon(CupertinoIcons.arrow_clockwise),
            onPressed: refresh,
          ),
          const SizedBox(width: 16),
        ],
      ),
      body: AppBackground(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: FadeSlideIn(
              child: GlassCard(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 32,
                    vertical: 40,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Today's tally — quiet context above the one action.
                      Row(
                        children: [
                          Expanded(
                            child: _todayStat(
                              'Sales today',
                              '${_todayStats['sales_count'] ?? 0}',
                            ),
                          ),
                          Container(
                            width: 1,
                            height: 30,
                            color: AppDesign.stroke,
                          ),
                          Expanded(
                            child: _todayStat(
                              "Today's total",
                              MoneyUtils.formatBr(_todayStats['revenue'] ?? 0),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 28),
                      // The + circle is the one and only action: tap it to
                      // ring up a sale. No labels, no descriptions.
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        color: AppDesign.blue,
                        disabledColor: AppDesign.blue.withValues(alpha: 0.4),
                        borderRadius: BorderRadius.circular(44),
                        onPressed: _isProcessing ? null : _newSale,
                        child: SizedBox(
                          width: 88,
                          height: 88,
                          child: Center(
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 180),
                              child: _isProcessing
                                  ? const SizedBox(
                                      key: ValueKey('spinner'),
                                      width: 34,
                                      height: 34,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 3,
                                        color: AppDesign.onBlue,
                                      ),
                                    )
                                  : const Icon(
                                      key: ValueKey('plus'),
                                      CupertinoIcons.plus,
                                      size: 48,
                                      color: AppDesign.onBlue,
                                    ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// One cell of the today's-tally strip: a small secondary label over a
  /// bold tabular figure, centered in its half of the row.
  Widget _todayStat(String label, String value) {
    return Column(
      children: [
        Text(
          label,
          style: TextStyle(
            color: AppDesign.textLo,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.2,
          ),
        ),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            style: TextStyle(
              color: AppDesign.textHi,
              fontSize: 20,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ),
      ],
    );
  }
}
