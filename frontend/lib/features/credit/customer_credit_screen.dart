import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/feedback/feedback.dart';
import '../../core/history/history.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/print_document.dart';
import '../../core/printing/templates/credit_statement_print.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/data_kit.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import '../sales/history/sale_history_source.dart';
import '../sales/history/sale_preview_screen.dart';

/// Everything the customer pages need, built once by the shell.
class CustomerScreensDeps {
  final CreditRepository credit;
  final User currentUser;
  final ShiftRepository? shifts;
  final BulkOrderRepository? bulkOrders;
  final SaleRepository? sales;
  final VoidCallback? onChanged;

  const CustomerScreensDeps({
    required this.credit,
    required this.currentUser,
    this.shifts,
    this.bulkOrders,
    this.sales,
    this.onChanged,
  });

  bool get isOwner => currentUser.role == 'OWNER';
}

/// Opens one customer's credit page.
Future<void> openCustomerCredit(
  BuildContext context, {
  required PosCustomer customer,
  required CustomerScreensDeps deps,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => CustomerCreditScreen(customer: customer, deps: deps),
    ),
  );
}

/// Customer credit page (Round 3, E2, mockup 27): the customer's name and
/// number on top, Print statement, Record repayment, ⋮ Edit / Remove; KPI
/// tiles Loaned / Repaid / Still owes; then history cards for credit sales,
/// bulk orders and repayments under one segmented control and a period.
class CustomerCreditScreen extends StatefulWidget {
  final PosCustomer customer;
  final CustomerScreensDeps deps;

  const CustomerCreditScreen({
    super.key,
    required this.customer,
    required this.deps,
  });

  @override
  State<CustomerCreditScreen> createState() => _CustomerCreditScreenState();
}

class _CustomerCreditScreenState extends State<CustomerCreditScreen> {
  static const _uuid = Uuid();

  final PeriodController _period = PeriodController.allTime();
  late PosCustomer _customer = widget.customer;
  int _outstanding = 0;
  List<CreditRepayment> _repayments = const [];
  List<Sale> _sales = const [];
  Map<String, String> _refundReceipts = const {};
  Map<String, int> _remaining = const {};
  Map<String, int> _cancelCredits = const {};
  List<CreditRound> _rounds = const [];
  int? _selectedRound;
  int _tab = 0;
  bool _loading = true;
  String? _error;

  CustomerScreensDeps get _deps => widget.deps;

  late final SaleScreensDeps? _saleDeps = _deps.sales == null
      ? null
      : SaleScreensDeps(
          sales: _deps.sales!,
          currentUser: _deps.currentUser,
          credit: _deps.credit,
          onChanged: _deps.onChanged,
        );

  @override
  void initState() {
    super.initState();
    _period.addListener(_onPeriodChanged);
    _load();
  }

  @override
  void dispose() {
    _period.removeListener(_onPeriodChanged);
    _period.dispose();
    super.dispose();
  }

  void _onPeriodChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    setState(() {
      // Keep the day layout on a reload, so the chosen day stays open.
      _loading = _sales.isEmpty && _repayments.isEmpty;
      _error = null;
    });
    final id = _customer.id;
    try {
      final credits = await _deps.credit.listCustomerCredits();
      final repayments = await _deps.credit.listRepayments(customerId: id);
      Map<String, int> cancelCredits = const {};
      try {
        cancelCredits = await _deps.credit.loanCancelCredits(id);
      } catch (_) {
        cancelCredits = const {};
      }
      final salesRepo = _deps.sales;
      // Round 5 A6: debts are all-time COMPLETED sales; the period picker
      // only filters which history cards are shown.
      final sales = salesRepo == null
          ? const <Sale>[]
          : [
              for (final s in await salesRepo.getSales(
                userId: _deps.currentUser.id,
                status: 'COMPLETED',
              ))
                if (s.customerId == id && s.loanMinorUnits > 0) s,
            ];
      var refundReceipts = const <String, String>{};
      final hasRefund = repayments.any((r) => r.id.startsWith('refund:'));
      if (hasRefund && salesRepo != null) {
        try {
          final voided = await salesRepo.getSales(
            userId: _deps.currentUser.id,
            status: 'VOIDED',
          );
          refundReceipts = {
            for (final v in voided) v.id: v.receiptNumber,
          };
        } catch (_) {
          refundReceipts = const {};
        }
      }
      final debts = <CreditDebt>[
        for (final s in sales)
          if (s.loanMinorUnits - (cancelCredits[s.id] ?? 0) > 0)
            CreditDebt(
              id: s.id,
              kind: 'SALE',
              at: s.createdAt,
              amount: s.loanMinorUnits - (cancelCredits[s.id] ?? 0),
            ),
      ];
      final remaining = allocateCredit(
        debts: debts,
        pooled: [
          for (final r in repayments)
            CreditPayment(at: r.createdAt, amount: r.totalMinorUnits),
        ],
      );
      final rounds = buildCreditRounds([
        for (final d in debts) CreditEvent(at: d.at, borrowed: d.amount),
        for (final r in repayments)
          if (r.id.startsWith('refund:'))
            CreditEvent(
              at: r.createdAt,
              refunded: r.totalMinorUnits.abs(),
            )
          else
            CreditEvent(at: r.createdAt, repaid: r.totalMinorUnits),
      ]);
      if (!mounted) return;
      final credit = credits.where((c) => c.customer.id == id).firstOrNull;
      setState(() {
        if (credit != null) _customer = credit.customer;
        _outstanding = credit?.outstandingMinorUnits ?? 0;
        _repayments = repayments;
        _sales = sales;
        _refundReceipts = refundReceipts;
        _remaining = remaining;
        _cancelCredits = cancelCredits;
        _rounds = rounds;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  CreditRound? get _openRound {
    for (final r in _rounds.reversed) {
      if (r.isOpen) return r;
    }
    return null;
  }

  List<CreditRound> get _closedRounds {
    final closed = [
      for (final r in _rounds)
        if (!r.isOpen) r,
    ];
    return closed.reversed.toList();
  }

  bool _inRound(DateTime t, CreditRound? round) {
    if (round == null) return false;
    if (t.isBefore(round.start)) return false;
    final closed = round.closedAt;
    if (closed != null && t.isAfter(closed)) return false;
    return true;
  }

  // -- Cards ---------------------------------------------------------------

  static const Color _debtTint = Color(0xFFFFF4E0);
  static const Color _repayTint = Color(0xFFE8F6EE);

  HistoryEntry _saleEntry(Sale s) {
    final base = SaleHistorySource.entryFor(s, _customer);
    return HistoryEntry(
      id: 'sale:${s.id}',
      partyName: base.partyName,
      partyInitial: base.partyInitial,
      partySub: base.partySub,
      docNo: base.docNo,
      time: base.time,
      lines: base.lines,
      chips: [
        StatusChipData(
          'Left on credit ${formatMoney(_remaining[s.id] ?? (s.loanMinorUnits - (_cancelCredits[s.id] ?? 0)))}',
          tone: StatusTone.amber,
        ),
        ...base.chips.where((c) => c.tone != StatusTone.green),
      ],
      totalMinor: base.totalMinor,
      totalTone: base.totalTone,
      voidNote: base.voidNote,
      headerTint: _debtTint,
      searchText: base.searchText,
      filterKeys: const {'sale'},
      day: base.day,
    );
  }

  HistoryEntry _repaymentEntry(CreditRepayment r) {
    final time = toAddisAbabaTime(r.createdAt);
    if (r.id.startsWith('refund:')) {
      final saleId = r.id.substring('refund:'.length);
      final receipt = _refundReceipts[saleId] ??
          (saleId.length > 8 ? saleId.substring(0, 8) : saleId);
      return HistoryEntry(
        id: 'repay:${r.id}',
        partyName: 'Refund for voided sale $receipt',
        partyInitial: 'R',
        partySub: (r.note ?? '').trim(),
        docNo: 'R-${r.id.substring(0, r.id.length < 6 ? r.id.length : 6).toUpperCase()}',
        time: time,
        lines: const [],
        chips: const [
          StatusChipData('Refund', tone: StatusTone.grey),
        ],
        totalMinor: r.totalMinorUnits,
        headerTint: const Color(0xFFF1F1F1),
        searchText: ['refund', receipt, r.note ?? ''].join(' ').toLowerCase(),
        filterKeys: const {'repayment'},
        day: DateTime(time.year, time.month, time.day),
      );
    }
    final methods = [
      if (r.cashMinorUnits > 0) 'Cash',
      if (r.bankMinorUnits > 0) 'Bank',
    ];
    return HistoryEntry(
      id: 'repay:${r.id}',
      partyName: 'Repayment',
      partyInitial: 'R',
      partySub: (r.note ?? '').trim(),
      docNo: 'R-${r.id.substring(0, r.id.length < 6 ? r.id.length : 6).toUpperCase()}',
      time: time,
      lines: [
        if (r.cashMinorUnits > 0)
          HistoryLine(label: 'Cash', qtyText: '', amountMinor: r.cashMinorUnits),
        if (r.bankMinorUnits > 0)
          HistoryLine(label: 'Bank', qtyText: '', amountMinor: r.bankMinorUnits),
      ],
      chips: [
        StatusChipData(
          methods.isEmpty ? 'Cash' : methods.join(' + '),
          tone: StatusTone.green,
        ),
      ],
      totalMinor: r.totalMinorUnits,
      headerTint: _repayTint,
      searchText: ['repayment', r.note ?? '', ...methods].join(' ').toLowerCase(),
      filterKeys: const {'repayment'},
      day: DateTime(time.year, time.month, time.day),
    );
  }

  List<HistoryEntry> _entries() {
    if (_tab == 4) {
      final closed = _closedRounds;
      return [
        for (var i = 0; i < closed.length; i++)
          () {
            final r = closed[i];
            final n = _rounds.indexOf(r) + 1;
            final start = formatAddisDate(r.start);
            final end = formatAddisDate(r.closedAt!);
            return HistoryEntry(
              id: 'round:${_rounds.indexOf(r)}',
              partyName: 'Round $n · $start – $end',
              partyInitial: 'R',
              partySub:
                  'Borrowed ${formatMoney(r.borrowed)} · '
                  'Repaid ${formatMoney(r.repaid)}',
              docNo: '',
              time: r.closedAt!,
              lines: const [],
              chips: const [StatusChipData('Closed', tone: StatusTone.grey)],
              totalMinor: 0,
              headerTint: _repayTint,
              searchText: 'round $n',
              day: DateTime(r.closedAt!.year, r.closedAt!.month, r.closedAt!.day),
            );
          }(),
      ];
    }
    final round = _selectedRound != null && _selectedRound! < _rounds.length
        ? _rounds[_selectedRound!]
        : _openRound;
    bool inPeriod(DateTime t) =>
        _period.range.contains(toAddisAbabaTime(t));
    final sales = [
      for (final s in _sales)
        if (_inRound(s.createdAt, round) && inPeriod(s.createdAt))
          _saleEntry(s),
    ];
    final repay = [
      for (final r in _repayments)
        if (_inRound(r.createdAt, round) && inPeriod(r.createdAt))
          _repaymentEntry(r),
    ];
    return [...sales, ...repay]..sort((a, b) => b.time.compareTo(a.time));
  }

  Future<void> _open(HistoryEntry e) async {
    final colon = e.id.indexOf(':');
    final kind = e.id.substring(0, colon);
    final id = e.id.substring(colon + 1);
    if (kind == 'round') {
      final index = int.tryParse(id);
      if (index != null && index < _rounds.length) {
        setState(() {
          _selectedRound = index;
          _tab = 0;
        });
      }
      return;
    }
    if (kind == 'sale' && _saleDeps != null) {
      final sale = _sales.where((s) => s.id == id).firstOrNull;
      if (sale == null) return;
      await openSalePreview(context, sale: sale, deps: _saleDeps);
    } else {
      return;
    }
    if (mounted) await _load();
  }

  HistorySummary _daySummary(List<HistoryEntry> entries) {
    var borrowed = 0;
    var repaid = 0;
    for (final e in entries) {
      if (e.id.startsWith('sale:')) {
        final sale = _sales.where((s) => s.id == e.id.substring(5)).firstOrNull;
        if (sale != null && sale.status != 'VOIDED') {
          borrowed += sale.loanMinorUnits - (_cancelCredits[sale.id] ?? 0);
        }
      } else if (e.id.startsWith('repay:')) {
        final repay = _repayments.where((r) => r.id == e.id.substring(6)).firstOrNull;
        if (repay != null && !repay.id.startsWith('refund:')) repaid += repay.totalMinorUnits;
      }
    }
    final count = entries.where((e) => !e.isVoided).length;
    return HistorySummary([
        HistorySummaryItem(plural(count, 'entry', 'entries'), ''),
      if (borrowed > 0) HistorySummaryItem('Borrowed', formatMoney(borrowed)),
      if (repaid > 0) HistorySummaryItem('Repaid', formatMoney(repaid)),
    ]);
  }

  // -- Actions -------------------------------------------------------------

  Future<void> _recordRepayment() async {
    if (_outstanding <= 0) {
      await showResult(
        context,
        ok: false,
        title: 'Nothing to collect',
        detail: '${_customer.name} does not owe anything.',
      );
      return;
    }
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _RepaymentDialog(
        customer: _customer,
        outstanding: _outstanding,
        onSave: (cash, bank, note) async {
          String? shiftId;
          final shifts = _deps.shifts;
          if (shifts != null) {
            final shift = await shifts.getActiveShift(
              userId: _deps.currentUser.id,
            );
            shiftId = shift?.id;
          }
          await _deps.credit.recordRepayment(
            id: _uuid.v4(),
            customerId: _customer.id,
            cashMinorUnits: cash,
            bankMinorUnits: bank,
            note: note.isEmpty ? null : note,
            shiftId: shiftId,
            createdBy: _deps.currentUser.id,
            createdAt: DateTime.now(),
          );
        },
      ),
    );
    if (saved == true) {
      _deps.onChanged?.call();
      await _load();
    }
  }

  Future<void> _editCustomer() async {
    final saved = await showCustomerEditor(
      context,
      credit: _deps.credit,
      existing: _customer,
    );
    if (saved) {
      _deps.onChanged?.call();
      await _load();
    }
  }

  Future<void> _removeCustomer() async {
    if (_outstanding > 0) {
      await showResult(
        context,
        ok: false,
        title: 'Cannot remove',
        detail:
            '${_customer.name} still owes ${formatMoney(_outstanding)}. '
            'Collect the balance first.',
      );
      return;
    }
    final ok = await confirmAction(
      context,
      title: 'Remove ${_customer.name}?',
      message:
          'The customer is hidden from the list and the POS picker. '
          'Their sales and repayments are kept.',
      confirmLabel: 'Remove',
      danger: true,
    );
    if (!ok || !mounted) return;
    final done = await runAction<bool>(
      context,
      action: () async {
        await _deps.credit.deleteCustomer(
          _customer.id,
          actorUserId: _deps.currentUser.id,
        );
        return true;
      },
      successTitle: 'Customer removed',
      failTitle: 'Not removed',
    );
    if (done != true) return;
    _deps.onChanged?.call();
    if (mounted) Navigator.of(context).maybePop();
  }

  Future<pw.Document> _statement() async {
    return buildCreditStatementPrint(
      model: CreditStatementModel.fromCustomer(
        credit: CustomerCredit(
          customer: _customer,
          outstandingMinorUnits: _outstanding,
        ),
        repayments: _repayments,
        creditSales: _sales,
        cancelCredits: _cancelCredits,
      ),
      header: await loadPrintHeader(),
    );
  }

  // -- Build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final phone = (_customer.phone ?? '').trim();
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: _customer.name,
        chips: [
          StatusChip(_customer.numberLabel, tone: StatusTone.blue),
          if (phone.isNotEmpty) StatusChip(phone),
        ],
        actions: [
          PrintActions(
            tooltip: 'Print statement',
            fileName: printFileName('CreditStatement', _customer.numberLabel),
            buildDocument: _statement,
          ),
          BusyButton(
            key: const ValueKey('credit_record_repayment'),
            label: 'Record repayment',
            onPressed: _recordRepayment,
          ),
          // Berari is fixed: no rename and no removal.
          if (_customer.id != 'walk-in')
            MoreMenu(
              items: [
                MoreMenuItem(label: 'Edit customer', onTap: _editCustomer),
                if (_deps.isOwner)
                  MoreMenuItem(
                    label: 'Remove customer',
                    danger: true,
                    onTap: _removeCustomer,
                  ),
              ],
            ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 28),
          children: [
            _kpis(),
            const SizedBox(height: 18),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                AppSegmented(
                  key: const ValueKey('customer_credit_tabs'),
                  tabs: const ['Activity', 'History'],
                  selectedIndex: _tab == 4 ? 1 : 0,
                  onSelect: (i) => setState(() {
                    _tab = i == 1 ? 4 : 0;
                    if (i == 1) _selectedRound = null;
                  }),
                ),
                PeriodButton(controller: _period),
              ],
            ),
            const SizedBox(height: 14),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(40),
                child: Center(child: CupertinoActivityIndicator()),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppDesign.danger),
                ),
              )
            else if (_tab != 4)
              HistoryDayLayout(
                embedded: true, entries: _entries(), summarize: _daySummary,
                filters: const [HistoryFilter('sale', 'Credit sales'),
                  HistoryFilter('repayment', 'Repayments')],
                onOpen: _open,
                emptyText: _openRound == null && _selectedRound == null
                    ? 'Nothing owed'
                    : 'Nothing in this period',
              )
            else
              HistoryEntryGrid(
                entries: _entries(),
                onOpen: _open,
                emptyText: 'No closed rounds yet',
              ),
          ],
        ),
      ),
    );
  }

  Widget _kpis() {
    final open = _openRound;
    final borrowed = open?.borrowed ?? 0;
    final repaid = open?.repaid ?? 0;
    final refunded = open?.refunded ?? 0;
    final tiles = [
      KpiLetterTile(
        letter: 'L',
        label: 'Borrowed this round',
        value: formatMoney(borrowed),
        tone: StatusTone.amber,
      ),
      KpiLetterTile(
        letter: 'R',
        label: 'Repaid this round',
        value: formatMoney(repaid),
        caption: refunded > 0 ? 'Refunded ${formatMoney(refunded)}' : null,
        tone: StatusTone.green,
        valueColor: AppDesign.amountGreen,
      ),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(AppDesign.cardRadius + 2),
          border: Border.all(
            color: _outstanding > 0
                ? AppDesign.amountRed.withValues(alpha: 0.55)
                : Colors.transparent,
            width: 1.5,
          ),
        ),
        child: KpiLetterTile(
          key: const ValueKey('customer_still_owes'),
          letter: 'O',
          label: 'Still owes',
          value: formatMoney(_outstanding),
          tone: _outstanding > 0 ? StatusTone.red : StatusTone.grey,
          valueColor: _outstanding > 0 ? AppDesign.amountRed : null,
        ),
      ),
    ];
    final matches = borrowed - repaid + refunded == _outstanding;
    return LayoutBuilder(
      builder: (context, c) {
        final columns = c.maxWidth >= 640 ? 3 : 1;
        const gap = 12.0;
        final w = (c.maxWidth - gap * (columns - 1)) / columns;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                for (final t in tiles) SizedBox(width: w, child: t),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Borrowed ${formatMoney(borrowed)} − '
              'Repaid ${formatMoney(repaid)} + '
              'Refunded ${formatMoney(refunded)} = '
              '${formatMoney(_outstanding)}'
              '${matches ? '' : ' (does not match)'}',
              key: const ValueKey('customer_round_check'),
              style: TextStyle(
                color: matches ? AppDesign.textMuted : AppDesign.danger,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Cash + bank repayment dialog. Never lets the total pass the balance.
class _RepaymentDialog extends StatefulWidget {
  final PosCustomer customer;
  final int outstanding;
  final Future<void> Function(int cash, int bank, String note) onSave;

  const _RepaymentDialog({
    required this.customer,
    required this.outstanding,
    required this.onSave,
  });

  @override
  State<_RepaymentDialog> createState() => _RepaymentDialogState();
}

class _RepaymentDialogState extends State<_RepaymentDialog> {
  final _cash = TextEditingController();
  final _bank = TextEditingController();
  final _note = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _cash.dispose();
    _bank.dispose();
    _note.dispose();
    super.dispose();
  }

  int? _amount(TextEditingController c) {
    final t = c.text.trim();
    if (t.isEmpty) return 0;
    return MoneyUtils.stringToMinorUnits(t);
  }

  Future<void> _trySave() async {
    final cash = _amount(_cash);
    final bank = _amount(_bank);
    if (cash == null || bank == null || cash < 0 || bank < 0) {
      setState(() => _error = 'Enter a valid amount.');
      return;
    }
    if (cash + bank <= 0) {
      setState(() => _error = 'Enter a repayment amount greater than zero.');
      return;
    }
    if (cash + bank > widget.outstanding) {
      setState(
        () => _error =
            'The balance is only ${formatMoney(widget.outstanding)}.',
      );
      return;
    }
    final navigator = Navigator.of(context);
    try {
      await widget.onSave(cash, bank, _note.text.trim());
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Repayment not saved',
          detail: friendlyError(e),
        );
      }
      return;
    }
    if (!mounted) return;
    await showResult(
      context,
      ok: true,
      title: 'Repayment saved',
      detail: '${widget.customer.name} · ${formatMoney(cash + bank)}',
    );
    navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return KitDialog(
      title: 'Record repayment',
      badge: StatusChip(
        'Owes ${formatMoney(widget.outstanding)}',
        tone: StatusTone.red,
      ),
      body: [
        Text(
          widget.customer.name,
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const KitLabel('Cash'),
                  KitTextField(
                    fieldKey: const ValueKey('repay_cash'),
                    controller: _cash,
                    hint: '0.00',
                    numeric: true,
                    onChanged: (_) => setState(() => _error = null),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const KitLabel('Bank'),
                  KitTextField(
                    fieldKey: const ValueKey('repay_bank'),
                    controller: _bank,
                    hint: '0.00',
                    numeric: true,
                    onChanged: (_) => setState(() => _error = null),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        const KitLabel('Note (optional)'),
        KitTextField(controller: _note, hint: 'Note'),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            style: TextStyle(color: AppDesign.amountRed, fontSize: 12),
          ),
        ],
      ],
      actions: [
        BusyButton(
          label: 'Cancel',
          style: BusyButtonStyle.outline,
          onPressed: () async => Navigator.of(context).pop(false),
        ),
        BusyButton(
          key: const ValueKey('repay_save'),
          label: 'Save repayment',
          onPressed: _trySave,
        ),
      ],
    );
  }
}

/// Add or edit a customer (name, phone, notes) with the duplicate-phone
/// warning. Returns true when something was saved.
Future<bool> showCustomerEditor(
  BuildContext context, {
  required CreditRepository credit,
  PosCustomer? existing,
  List<PosCustomer> others = const [],
}) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => _CustomerEditorDialog(
      credit: credit,
      existing: existing,
      others: others,
    ),
  );
  return saved == true;
}

class _CustomerEditorDialog extends StatefulWidget {
  final CreditRepository credit;
  final PosCustomer? existing;
  final List<PosCustomer> others;

  const _CustomerEditorDialog({
    required this.credit,
    required this.existing,
    required this.others,
  });

  @override
  State<_CustomerEditorDialog> createState() => _CustomerEditorDialogState();
}

class _CustomerEditorDialogState extends State<_CustomerEditorDialog> {
  static const _uuid = Uuid();
  late final _name = TextEditingController(text: widget.existing?.name ?? '');
  late final _phone = TextEditingController(
    text: widget.existing?.phone ?? '',
  );
  late final _notes = TextEditingController(
    text: widget.existing?.notes ?? '',
  );
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _notes.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    final phone = _phone.text.trim();
    final notes = _notes.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'A customer needs a name.');
      return;
    }
    final existing = widget.existing;
    final duplicate = phone.isEmpty
        ? null
        : widget.others
              .where((c) => c.id != existing?.id && c.phone == phone)
              .firstOrNull;
    final navigator = Navigator.of(context);
    try {
      await widget.credit.saveCustomer(
        PosCustomer(
          id: existing?.id ?? _uuid.v4(),
          name: name,
          phone: phone.isEmpty ? null : phone,
          notes: notes.isEmpty ? null : notes,
          customerNo: existing?.customerNo,
          createdAt: existing?.createdAt ?? DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      );
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Customer not saved',
          detail: friendlyError(e),
        );
      }
      return;
    }
    if (!mounted) return;
    await showResult(
      context,
      ok: true,
      title: existing == null ? 'Customer added' : 'Customer saved',
      detail: duplicate == null
          ? name
          : 'Phone also belongs to ${duplicate.numberLabel} '
                '(${duplicate.name}).',
    );
    navigator.pop(true);
  }

  @override
  Widget build(BuildContext context) {
    return KitDialog(
      title: widget.existing == null ? 'New customer' : 'Edit customer',
      badge: widget.existing == null
          ? null
          : StatusChip(widget.existing!.numberLabel, tone: StatusTone.blue),
      body: [
        const KitLabel('Name'),
        KitTextField(
          fieldKey: const ValueKey('customer_name'),
          controller: _name,
          hint: 'Customer name',
          onChanged: (_) => setState(() => _error = null),
        ),
        const SizedBox(height: 10),
        const KitLabel('Phone (optional)'),
        KitTextField(
          fieldKey: const ValueKey('customer_phone'),
          controller: _phone,
          hint: '09…',
        ),
        const SizedBox(height: 10),
        const KitLabel('Notes (optional)'),
        KitTextField(controller: _notes, hint: 'Notes'),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            style: TextStyle(color: AppDesign.amountRed, fontSize: 12),
          ),
        ],
      ],
      actions: [
        BusyButton(
          label: 'Cancel',
          style: BusyButtonStyle.outline,
          onPressed: () async => Navigator.of(context).pop(false),
        ),
        BusyButton(
          key: const ValueKey('customer_save'),
          label: 'Save',
          onPressed: _save,
        ),
      ],
    );
  }
}
