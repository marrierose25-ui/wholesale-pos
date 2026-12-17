import 'dart:convert';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/shift_close_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/app_theme.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../dashboard/sales_by_day_screen.dart';
import '../sales/sale_details.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';

String _hhmm(DateTime date) => formatAddisTime(date);

/// Full-screen viewer for a movement's proof photo. MemoryImage decodes and
/// caches the base64 blob by bytes; the error builder keeps a corrupt proof
/// from crashing the ledger.
Future<void> _openProof(BuildContext context, CashMovement m) async {
  final photo = m.photo;
  if (photo == null) return;
  final bytes = base64Decode(photo);
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog.fullscreen(
      backgroundColor: Colors.black,
      child: Stack(
        children: [
          Center(
            child: InteractiveViewer(
              child: Image(
                image: MemoryImage(bytes),
                fit: BoxFit.contain,
                errorBuilder: (context, error, stack) => const Text(
                  'Photo unavailable.',
                  style: TextStyle(color: Colors.white70),
                ),
              ),
            ),
          ),
          Positioned(
            top: 8,
            right: 8,
            child: IconButton(
              icon: const Icon(CupertinoIcons.xmark, color: Colors.white),
              onPressed: () => Navigator.of(dialogContext).pop(),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Level 2 of the Register History drill-down: everything that happened on the
/// tapped day, shown compactly behind Sales / Credits / Debits tabs. The
/// completed sales rung up that date (Cash = money that entered the drawer,
/// Bank/Loan = money that bypassed it), the day's credits, and its
/// debits/expenses, closed out by the net drawer change summary.
class RegisterDayScreen extends StatefulWidget {
  final SaleRepository saleRepository;
  final User? currentUser;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final DateTime day;
  final List<CashMovement> movements;
  final Shift? shift;
  final Map<String, int> shiftSummary;

  const RegisterDayScreen({
    super.key,
    required this.saleRepository,
    this.currentUser,
    this.pickupRepository,
    this.creditRepository,
    required this.day,
    required this.movements,
    this.shift,
    this.shiftSummary = const {},
  });

  @override
  State<RegisterDayScreen> createState() => _RegisterDayScreenState();
}

class _RegisterDayScreenState extends State<RegisterDayScreen> {
  List<Sale> _sales = [];
  bool _isLoading = true;
  String? _error;

  int _tab = 0;
  static const _tabLabels = ['Sales', 'Credits', 'Debits'];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      final range = DateRange(
        start: widget.day,
        end: widget.day.add(const Duration(days: 1)),
      );
      final sales = await widget.saleRepository.getSales(
        userId: widget.currentUser?.id ?? '',
        period: range,
        status: 'COMPLETED',
      );
      if (!mounted) return;
      setState(() {
        _sales = sales..sort((a, b) => b.createdAt.compareTo(a.createdAt));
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

  Widget _sectionHeader(String label) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 14, 6, 6),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: AppTheme.muted,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _empty(String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(6, 2, 6, 8),
      child: Text(text, style: TextStyle(fontSize: 12, color: AppTheme.muted)),
    );
  }

  Widget _movementTable(List<CashMovement> movements) {
    return HistoryTable(
      printTitle: 'Cash history',
      columns: const ['No.', 'Time', 'Type', 'Reason', 'User', 'Amount'],
      columnWidths: const [44, 70, 90, 170, 110, 110],
      rows: [
        for (var i = 0; i < movements.length; i++)
          HistoryTableRow(
            [
              '${i + 1}',
              _hhmm(movements[i].createdAt),
              movements[i].isDeposit
                  ? 'Credit'
                  : movements[i].type == 'EXPENSE'
                  ? 'Expense'
                  : 'Debit',
              movements[i].reason,
              movements[i].userName ?? '—',
              '${movements[i].isDeposit ? '+' : '-'}'
                  '${MoneyUtils.formatBr(movements[i].amountMinorUnits)}',
            ],
            onTap: movements[i].photo == null
                ? null
                : () => _openProof(context, movements[i]),
            trailing: movements[i].photo == null
                ? null
                : const Icon(
                    CupertinoIcons.camera,
                    size: 14,
                    color: AppDesign.blue,
                  ),
          ),
      ],
    );
  }

  Widget _summaryRow(
    String label,
    int minorUnits,
    Color color, {
    bool signed = true,
    bool bold = false,
  }) {
    final sign = minorUnits == 0 || !signed
        ? ''
        : minorUnits > 0
        ? '+'
        : '-';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: bold ? FontWeight.w800 : FontWeight.w500,
                color: bold ? AppDesign.textHi : AppTheme.muted,
              ),
            ),
          ),
          Text(
            '$sign${MoneyUtils.formatBr(minorUnits.abs())}',
            style: TextStyle(
              fontSize: 13,
              fontWeight: bold ? FontWeight.w800 : FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  // Same ledger line the Dashboard's Completed Sales drill-down uses — time,
  // item, quantity, unit price, total — tapping it opens the Sale Details
  // dialog when a signed-in user is available to authorise the void actions.
  Widget _saleRow(Sale s) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: SaleLedgerRow(
        sale: s,
        onTap: widget.currentUser == null
            ? null
            : () => showSaleDetails(
                context: context,
                sale: s,
                repository: widget.saleRepository,
                currentUser: widget.currentUser!,
                pickups: widget.pickupRepository,
                creditRepository: widget.creditRepository,
                onChanged: _load,
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final deposits = widget.movements.where((m) => m.isDeposit).toList();
    final withdrawals = widget.movements.where((m) => !m.isDeposit).toList();
    final depositsTotal = deposits.fold(0, (a, m) => a + m.amountMinorUnits);
    final withdrawalsTotal = withdrawals.fold(
      0,
      (a, m) => a + m.amountMinorUnits,
    );

    return Scaffold(
      backgroundColor: AppDesign.bg,
      appBar: AppTopBar(
        title: SalesByDayScreen.formatDay(widget.day),
        actions: [
          if (widget.shift != null)
            PrintActions(
              tooltip: 'Print register close',
              fileName: printFileName(
                'RegisterClose',
                SalesByDayScreen.formatDay(widget.shift!.openedAt),
                date: widget.shift!.openedAt,
              ),
              buildDocument: () async => buildShiftClosePrint(
                model: ShiftCloseModel.fromShift(
                  widget.shift!,
                  widget.shiftSummary,
                ),
                header: await loadPrintHeader(),
              ),
            ),
        ],
      ),
      body: AppBackground(
        child: _isLoading && _sales.isEmpty && _error == null
            ? const Center(child: CircularProgressIndicator())
            : RefreshIndicator(
                onRefresh: _load,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
                  children: [
                    PillTabs(
                      labels: _tabLabels,
                      selected: _tab,
                      onSelect: (i) => setState(() => _tab = i),
                    ),
                    // The summary card belongs to the money-movement tabs only:
                    // Credits shows its single figure, Debits shows its single
                    // figure. The Sales tab renders no summary at all.
                    if (_tab != 0) ...[
                      const SizedBox(height: 12),
                      GlassCard(
                        radius: AppDesign.radiusCardSm,
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                        child: Column(
                          children: [
                            if (_tab == 1)
                              _summaryRow(
                                'Credits',
                                depositsTotal,
                                AppTheme.success,
                              )
                            else
                              _summaryRow(
                                'Debits',
                                -withdrawalsTotal,
                                AppTheme.danger,
                              ),
                          ],
                        ),
                      ),
                    ],
                    // One tab at a time: the tapped day's sales, credits or
                    // debits, each with its own empty state.
                    ...switch (_tab) {
                      1 => [
                        _sectionHeader('Credits'),
                        if (deposits.isEmpty)
                          _empty('No credits this day.')
                        else
                          _movementTable(deposits),
                      ],
                      2 => [
                        _sectionHeader('Debits'),
                        if (withdrawals.isEmpty)
                          _empty('No debits this day.')
                        else
                          _movementTable(withdrawals),
                      ],
                      _ => [
                        _sectionHeader('Sales'),
                        if (_error == null && _sales.isNotEmpty)
                          const SaleLedgerHeader(),
                        if (_error != null)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(6, 2, 6, 8),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    _error!,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: AppTheme.danger,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  onPressed: _load,
                                  child: const Text('Retry'),
                                ),
                              ],
                            ),
                          )
                        else if (_sales.isEmpty)
                          _empty('No sales on this day.')
                        else
                          for (final s in _sales) _saleRow(s),
                      ],
                    },
                  ],
                ),
              ),
      ),
    );
  }
}
