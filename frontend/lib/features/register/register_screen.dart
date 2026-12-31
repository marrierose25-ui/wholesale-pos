import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_core/register.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/shell/refreshable_tab.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/data_kit/kpi_tile.dart' show TileRows;
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import '../../core/utils/plural.dart';
import '../inventory/purchase_void_flow.dart';
import '../sales/history/sale_edit_flows.dart';
import '../sales/history/sale_history_source.dart';
import '../salesman/salesman_dialogs.dart';
import 'register_history_screen.dart';
import 'register_kit.dart';
import '../../core/requests/requests.dart';

/// The register. There is no closing: the day
/// resets at midnight and the drawer cash carries over. KPI row, today's
/// credits/debits, the "Drawer today" breakdown and, for the owner, the
/// "Waiting for you" approvals (sale voids and credit/debit voids).
class RegisterScreen extends StatefulWidget {
  final User currentUser;
  final ShiftRepository shiftRepository;
  final SaleRepository saleRepository;
  final PickupRepository? pickupRepository;
  final CreditRepository? creditRepository;
  final PosInventoryRepository? inventoryRepository;

  /// The workers' pay ledger. Null on backends without the
  /// feature — the pill then never shows.
  final WorkersPayRepository? workersPayRepository;

  /// Purchase voids wait for the owner next to the sale voids.
  final DirectPurchaseRepository? directPurchaseRepository;

  /// Its cash goes into this drawer, and its payments wait for the owner here.
  final SalesmanRepository? salesman;
  final VoidCallback onShiftUpdated;

  /// Opens the day report print. The ⋮ item is hidden when null.
  final void Function(BuildContext context, DateTime day)? onPrintDayReport;

  /// This device's (or browser's) own settings.
  final Future<String?> Function(String key)? getSetting;
  final Future<void> Function(String key, String value)? setSetting;

  const RegisterScreen({
    super.key,
    required this.currentUser,
    this.getSetting,
    this.setSetting,
    required this.shiftRepository,
    required this.saleRepository,
    this.pickupRepository,
    this.creditRepository,
    this.inventoryRepository,
    this.workersPayRepository,
    this.directPurchaseRepository,
    this.salesman,
    required this.onShiftUpdated,
    this.onPrintDayReport,
  });

  @override
  State<RegisterScreen> createState() => RegisterScreenState();
}

class RegisterScreenState extends State<RegisterScreen>
    with RefreshableTab<RegisterScreen> {
  @override
  void refreshTab() {
    loadData(silent: true);
  }

  Shift? _shift;
  RegisterDay? _day;
  Map<String, int> _snapshot = const {};
  List<CashMovement> _movements = const [];
  List<VoidRequest> _saleVoids = const [];
  List<CashMovement> _cashVoids = const [];
  List<DirectPurchase> _purchaseVoids = const [];
  List<(SalesmanSale, SalesmanPayment)> _salesmanWaiting = const [];

  // The workers' pay pill state (balance + the last 30 days of
  // ledger rows for the since-last-zero window). Null when the backend has
  // no workers'-pay feature or the reads fail.
  int? _workersBalance;
  List<WorkersPayEntry> _workersEntries = const [];
  WorkersDoublePayment? _paidTwice;
  bool _isLoading = true;
  String? _loadError;
  int _filter = 0;

  bool get _approves => widget.currentUser.mayDo('approve_requests');
  bool get _pays => widget.currentUser.mayDo('pay_workers');

  DateTime get _today {
    final now = toAddisAbabaTime(DateTime.now());
    return DateTime(now.year, now.month, now.day);
  }

  SaleScreensDeps get _saleDeps => SaleScreensDeps(
    sales: widget.saleRepository,
    currentUser: widget.currentUser,
    pickups: widget.pickupRepository,
    credit: widget.creditRepository,
    inventory: widget.inventoryRepository,
    onChanged: widget.onShiftUpdated,
  );

  @override
  void initState() {
    super.initState();
    loadData();
  }

  Future<void> loadData({bool silent = false}) async {
    if (!silent) {
      setState(() {
        _isLoading = true;
        _loadError = null;
      });
    }
    try {
      final userId = widget.currentUser.id;
      final shift = await widget.shiftRepository.ensureActiveShift(
        userId,
        userId: userId,
      );
      final todayRange = DateRange.today();
      final snapshot = await widget.shiftRepository.getRegisterSnapshot(
        todayRange,
        userId: userId,
      );
      RegisterDay? day;
      List<CashMovement> movements = const [];
      try {
        day = await widget.shiftRepository.getRegisterDay(
          _today,
          userId: userId,
        );
        movements = await widget.shiftRepository.getCashMovements(
          userId: userId,
          period: todayRange,
        );
      } catch (_) {
        // Older servers gate these behind register history: the KPI row
        // still shows from the snapshot.
      }
      var saleVoids = const <VoidRequest>[];
      var cashVoids = const <CashMovement>[];
      var purchaseVoids = const <DirectPurchase>[];
      var salesmanWaiting = const <(SalesmanSale, SalesmanPayment)>[];
      if (_approves) {
        try {
          final book = await widget.salesman?.book(userId: userId);
          salesmanWaiting = [
            for (final s in book?.sales ?? const <SalesmanSale>[])
              for (final p in s.waitingPayments) (s, p),
          ];
        } catch (_) {
          // The drawer still shows.
        }
        try {
          purchaseVoids =
              await widget.directPurchaseRepository?.pendingPurchaseVoids() ??
              const [];
        } catch (_) {
          // An older server: the other requests still show.
        }
        saleVoids = await widget.saleRepository.getPendingVoidRequests(
          userId: userId,
        );
        try {
          cashVoids = await widget.shiftRepository.getPendingCashMovementVoids(
            userId: userId,
          );
        } catch (_) {}
      }
      int? workersBalance;
      var workersEntries = const <WorkersPayEntry>[];
      WorkersDoublePayment? paidTwice;
      final workersPay = widget.workersPayRepository;
      if (workersPay != null) {
        try {
          workersBalance = await workersPay.balance();
          workersEntries = await workersPay.entries(window: true);
          if (_pays) {
            paidTwice = possibleWorkersDoublePayment(await workersPay.entries());
            if (paidTwice != null &&
                await widget.getSetting?.call(_putAwayKey(paidTwice)) != null) {
              paidTwice = null;
            }
          }
        } catch (_) {
          // Older backends without the ledger: the pill stays hidden.
        }
      }
      if (!mounted) return;
      setState(() {
        _shift = shift;
        _snapshot = snapshot;
        _day = day;
        _movements = [...movements]
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        _saleVoids = saleVoids;
        _cashVoids = cashVoids;
        _purchaseVoids = purchaseVoids;
        _salesmanWaiting = salesmanWaiting;
        _workersBalance = workersBalance;
        _workersEntries = workersEntries;
        _paidTwice = paidTwice;
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _loadError = friendlyError(e);
      });
    }
  }

  int get _drawerNow => _day?.drawerEnd ?? (_snapshot['balance'] ?? 0);

  Future<void> _newMovement(bool deposit) async {
    final shift = _shift;
    if (shift == null) return;
    final saved = await showNewMovementDialog(
      context,
      deposit: deposit,
      drawerNow: _drawerNow,
      save: (amount, reason, photo) => widget.shiftRepository.addCashMovement(
        shift.id,
        deposit ? 'DEPOSIT' : 'WITHDRAWAL',
        amount,
        reason,
        userId: widget.currentUser.id,
        photo: photo,
      ),
    );
    if (!saved) return;
    widget.onShiftUpdated();
    await loadData(silent: true);
  }

  /// The workers'-pay pill tap — the ledger dialog, and the
  /// owner's "Pay workers" action. The ledger write itself (WITHDRAWAL +
  /// PAYOUT, one transaction, balance + drawer checks) lives in the
  /// repository; this only shows the result and reloads.
  Future<void> _openWorkersPay() async {
    final balance = _workersBalance;
    if (balance == null) return;
    final paid = await showWorkersPayDialog(
      context,
      isOwner: _pays,
      balance: balance,
      entries: _workersEntries,
      userId: widget.currentUser.id,
      pay: (amountMinor) => widget.workersPayRepository!.payWorkers(
        amountMinor: amountMinor,
        userId: widget.currentUser.id,
      ),
    );
    if (!paid) return;
    if (mounted) {
      await showResult(context, ok: true, title: 'Workers paid');
    }
    widget.onShiftUpdated();
    await loadData(silent: true);
  }

  Future<void> _openMovement(CashMovement m) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CashMovementPreviewScreen(
          movement: m,
          shifts: widget.shiftRepository,
          workersPay: widget.workersPayRepository,
          currentUser: widget.currentUser,
          onChanged: widget.onShiftUpdated,
        ),
      ),
    );
    if (mounted) await loadData(silent: true);
  }

  void _openHistory() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RegisterHistoryScreen(
          shiftRepository: widget.shiftRepository,
          saleRepository: widget.saleRepository,
          currentUser: widget.currentUser,
          pickupRepository: widget.pickupRepository,
          creditRepository: widget.creditRepository,
          inventoryRepository: widget.inventoryRepository,
          workersPay: widget.workersPayRepository,
          onChanged: widget.onShiftUpdated,
          onPrintDayReport: widget.onPrintDayReport,
        ),
      ),
    );
  }

  Future<void> _approveSaleVoid(VoidRequest r) async {
    if (await approveSaleVoid(
      context,
      deps: _saleDeps,
      requestId: r.id,
      receiptNumber: r.sale?.receiptNumber ?? '',
      sale: r.sale,
    )) {
      await loadData(silent: true);
    }
  }

  Future<void> _rejectSaleVoid(VoidRequest r) async {
    final ok = await runAction<bool>(
      context,
      action: () async {
        await widget.saleRepository.rejectVoidRequest(
          r.id,
          widget.currentUser.id,
        );
        return true;
      },
      successTitle: 'Void rejected',
      successDetail: (_) => r.sale?.receiptNumber ?? '',
      failTitle: 'Void not rejected',
    );
    if (ok == true) await loadData(silent: true);
  }

  Future<void> _decidePurchaseVoid(DirectPurchase p, bool approve) async {
    if (await decidePurchaseVoid(
      context,
      repository: widget.directPurchaseRepository!,
      purchase: p,
      user: widget.currentUser,
      approve: approve,
    )) {
      widget.onShiftUpdated();
      await loadData(silent: true);
    }
  }

  Future<void> _decideCashVoid(CashMovement m, bool approve) async {
    final ok = await runAction<bool>(
      context,
      action: () async {
        if (approve) {
          await widget.shiftRepository.approveCashMovementVoid(
            m.id,
            userId: widget.currentUser.id,
          );
        } else {
          await widget.shiftRepository.rejectCashMovementVoid(
            m.id,
            userId: widget.currentUser.id,
          );
        }
        return true;
      },
      successTitle: approve ? '${movementKind(m)} voided' : 'Void rejected',
      successDetail: (_) => MoneyUtils.formatBr(m.amountMinorUnits),
      failTitle: approve ? 'Void not approved' : 'Void not rejected',
    );
    if (ok == true) {
      widget.onShiftUpdated();
      await loadData(silent: true);
    }
  }

  Future<void> _decideSalesman(
    SalesmanSale s,
    SalesmanPayment p,
    bool approve,
  ) async {
    if (await decideSalesmanPayment(
      context,
      repository: widget.salesman!,
      sale: s,
      payment: p,
      userId: widget.currentUser.id,
      approve: approve,
    )) {
      widget.onShiftUpdated();
      await loadData(silent: true);
    }
  }

  /// Today's drawer money that has no card of its own.
  List<(String, String, int)> get _totals => [
    if (_day case final day?) ...[
      if (day.cashSales != 0) ('POS', 'Cash from sales today', day.cashSales),
      if (day.salesmanCash != 0)
        (
          'Salesman',
          day.salesmanCash > 0 ? 'Cash paid today' : 'Cash given back today',
          day.salesmanCash,
        ),
      if (day.voidRefundsCash + day.cashRefunds != 0)
        (
          'Refunds',
          'Cash given back today',
          -(day.voidRefundsCash + day.cashRefunds),
        ),
    ],
  ];

  bool get _showWorkersPay =>
      _workersBalance != null &&
      (_workersBalance != 0 || _workersEntries.isNotEmpty);

  @override
  Widget build(BuildContext context) {
    final canHistory = widget.currentUser.can('register_history');
    final phone = isPhone(context);
    final cashButtons = [
      if (widget.currentUser.mayDo('cash_in'))
        _ActionPill(
          label: '+ Cash in',
          color: AppDesign.amountGreen,
          onTap: _shift == null ? null : () => _newMovement(true),
        ),
      if (widget.currentUser.mayDo('cash_out'))
        _ActionPill(
          label: '− Cash out',
          color: AppDesign.amountRed,
          onTap: _shift == null ? null : () => _newMovement(false),
        ),
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Register',
        showBack: false,
        actions: [
          if (MediaQuery.sizeOf(context).width >= 1000)
            const TopBarPill(icon: CupertinoIcons.calendar, label: 'Today'),
          // The workers'-pay pill — hidden only when the balance is 0
          // AND nothing was earned or paid in the last 30 days.
          if (_showWorkersPay && !phone)
            TopBarPill(
              icon: CupertinoIcons.person_2,
              label: "Workers' pay ${formatMoney(_workersBalance!)}",
              onTap: _openWorkersPay,
            ),
          if (!phone) ...cashButtons,
          RefreshButton(onRefresh: loadData),
          MoreMenu(
            items: [
              if (canHistory)
                MoreMenuItem(label: 'Register history', onTap: _openHistory),
              if (widget.onPrintDayReport != null)
                MoreMenuItem(
                  label: 'Print day report',
                  onTap: () => widget.onPrintDayReport!(context, _today),
                ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: _isLoading || _loadError != null
          ? null
          : PhoneActionBar.of(context, cashButtons),
      body: AppBackground(child: _body()),
    );
  }

  Widget _body() {
    if (_isLoading) return const Center(child: CupertinoActivityIndicator());
    if (_loadError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _loadError!,
              textAlign: TextAlign.center,
              style: TextStyle(color: AppDesign.amountRed, fontSize: 13.5),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: loadData, child: const Text('Retry')),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: () => loadData(silent: true),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final wide = width >= 900;
          final pad = width < 600 ? 12.0 : 24.0;
          final left = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [_movementsHeader(), const SizedBox(height: 12), _list()],
          );
          final right = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _drawerCard(),
              if (_paidTwice != null) ...[
                const SizedBox(height: 14),
                _paidTwiceCard(_paidTwice!),
              ],
              if (_approves &&
                  (_saleVoids.isNotEmpty ||
                      _cashVoids.isNotEmpty ||
                      _purchaseVoids.isNotEmpty ||
                      _salesmanWaiting.isNotEmpty)) ...[
                const SizedBox(height: 14),
                _waitingCard(),
              ],
              RequestsCard(
                userId: widget.currentUser.id,
                onAnswered: () => loadData(silent: true),
              ),
            ],
          );
          return ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: EdgeInsets.fromLTRB(pad, 20, pad, 28),
            children: [
              _kpis(width - pad * 2),
              const SizedBox(height: 18),
              if (wide)
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: left),
                    const SizedBox(width: 20),
                    SizedBox(width: 340, child: right),
                  ],
                )
              else ...[
                right,
                const SizedBox(height: 18),
                left,
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _kpis(double width) {
    final day = _day;
    final cashSales = day?.cashSales ?? (_snapshot['today_cash_sales'] ?? 0);
    final bankSales = day?.bankSales ?? (_snapshot['today_bank_sales'] ?? 0);
    final credits = day?.creditsIn ?? (_snapshot['today_deposits'] ?? 0);
    final debits = day?.debitsOut ?? (_snapshot['today_withdrawals'] ?? 0);
    final tiles = <Widget>[
      _DrawerTile(
        value: MoneyUtils.formatBr(_drawerNow),
        caption: day == null
            ? null
            : '${formatMoney(day.drawerStart)} carried from yesterday',
      ),
      _SmallKpi(
        letter: 'C',
        label: 'Cash sales',
        value: formatMoney(cashSales),
        caption: day == null ? null : plural(day.salesCount, 'sale'),
      ),
      _SmallKpi(
        letter: 'B',
        label: 'Bank sales',
        value: formatMoney(bankSales),
      ),
      _SmallKpi(
        letter: '+',
        label: 'Cash in',
        value: credits == 0 ? '0' : '+${formatMoney(credits)}',
        caption: day == null ? null : '${day.creditsCount} today',
        tone: StatusTone.green,
      ),
      _SmallKpi(
        letter: '−',
        label: 'Cash out',
        value: debits == 0 ? '0' : '−${formatMoney(debits)}',
        caption: day == null ? null : '${day.debitsCount} today',
        tone: StatusTone.red,
      ),
    ];
    final columns = width >= 1100
        ? 5
        : width >= 700
        ? 3
        : 2;
    if (isPhone(context)) {
      return PhoneStats(hero: tiles.first, [
        ...tiles.skip(1),
        if (_showWorkersPay)
          PhoneRow(
            "Workers' pay",
            value: formatMoney(_workersBalance!),
            onTap: _openWorkersPay,
          ),
      ]);
    }
    if (columns == 5) return TileRows(tiles, columns: 5);
    return Column(
      children: [
        SizedBox(width: double.infinity, child: tiles.first),
        const SizedBox(height: 12),
        TileRows(tiles.sublist(1), columns: columns == 3 ? 4 : 2),
      ],
    );
  }

  Widget _movementsHeader() {
    final credits =
        _movements.where((m) => m.isDeposit).length +
        _totals.where((t) => t.$3 > 0).length;
    final all = _movements.length + _totals.length;
    final debits = all - credits;
    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      runSpacing: 10,
      spacing: 12,
      children: [
        Text(
          "Today's money in and out",
          style: TextStyle(
            color: AppDesign.textStrong,
            fontSize: 15,
            fontWeight: FontWeight.w700,
            fontFamily: AppDesign.fontBody,
          ),
        ),
        AppPillBar(
          items: [
            AppPillItem('All', count: all),
            AppPillItem('Cash in', count: credits),
            AppPillItem('Cash out', count: debits),
          ],
          selectedIndex: _filter,
          onSelect: (i) => setState(() => _filter = i),
          padding: EdgeInsets.zero,
        ),
      ],
    );
  }

  Widget _list() {
    final visible = [
      for (final m in _movements)
        if (_filter == 0 ||
            (_filter == 1 && m.isDeposit) ||
            (_filter == 2 && !m.isDeposit))
          m,
    ];
    final totals = [
      for (final t in _totals)
        if (_filter == 0 || (_filter == 1) == (t.$3 > 0)) t,
    ];
    if (visible.isEmpty && totals.isEmpty) {
      return KitCard(
        child: Text(
          'No money in or out today',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: AppDesign.textMuted,
            fontSize: 13,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (title, sub, amount) in totals) ...[
          KitCard(
            child: Row(
              children: [
                MovementAvatar(deposit: amount > 0),
                const SizedBox(width: 12),
                Expanded(child: LineItemCell(title, sub: sub)),
                Text(
                  '${amount > 0 ? '+' : '−'}${formatMoney(amount.abs())}',
                  style: AppDesign.data(
                    fontSize: 16,
                    weight: FontWeight.w700,
                    color: amount > 0
                        ? AppDesign.amountGreen
                        : AppDesign.amountRed,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
        for (final m in visible) ...[
          CashMovementCard(movement: m, onTap: () => _openMovement(m)),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  Widget _drawerCard() {
    final day = _day;
    if (day == null) {
      return KitCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const KitCardTitle('Drawer today'),
            const SizedBox(height: 8),
            SummaryRow(
              'In drawer',
              formatMoney(_drawerNow),
              bold: true,
              tone: SummaryTone.green,
            ),
          ],
        ),
      );
    }
    String money(int v) =>
        v > 0 ? '+${formatMoney(v)}' : v < 0 ? '−${formatMoney(-v)}' : formatMoney(0);
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const KitCardTitle('Drawer today'),
          const SizedBox(height: 8),
          SummaryRow('From yesterday', formatMoney(day.drawerStart)),
          SummaryRow('Cash sales', money(day.cashSales)),
          if (day.salesmanCash != 0)
            SummaryRow('Salesman cash', money(day.salesmanCash)),
          SummaryRow('Cash in', money(day.creditsIn)),
          SummaryRow('Cash out', money(-day.debitsOut)),
          if (day.workersPaid != 0)
            SummaryRow("Workers' pay", money(-day.workersPaid)),
          if (day.voidRefundsCash != 0)
            SummaryRow('Voided and returned', money(-day.voidRefundsCash)),
          if (day.cashRefunds != 0)
            SummaryRow('ቀሪ እቃ and faktur refunds', money(-day.cashRefunds)),
          if (day.cashPaymentChanges != 0)
            SummaryRow(
              day.editedSaleFrom == null
                  ? 'Changes to earlier days'
                  : 'Edit of a sale from ${formatMonthDay(day.editedSaleFrom!)}',
              money(day.cashPaymentChanges),
            ),
          const KitDivider(),
          SummaryRow(
            'In drawer',
            formatMoney(day.drawerEnd),
            bold: true,
            tone: SummaryTone.green,
          ),
          const SizedBox(height: 4),
          Text(
            'Start ${formatMoney(day.drawerStart)} + In ${formatMoney(day.sumIn)} '
            '− Out ${formatMoney(day.sumOut)} = ${formatMoney(day.drawerEnd)}'
            '${day.reconciles ? '' : ' (does not match)'}',
            style: TextStyle(
              color: day.reconciles ? AppDesign.textMuted : AppDesign.danger,
              fontSize: 11.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          if (day.bankRefunds != 0)
            Text(
              'Also ${formatMoney(day.bankRefunds)} refunded by bank, not from '
              'the drawer',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
        ],
      ),
    );
  }

  static String _putAwayKey(WorkersDoublePayment pair) =>
      'workers_paid_twice:${pair.first.id}:${pair.second.id}';

  Widget _paidTwiceCard(WorkersDoublePayment pair) => Card(
    child: Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'The workers may have been paid twice: '
            '${MoneyUtils.formatBr(-pair.second.amountMinorUnits)} on two '
            'devices at almost the same time',
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          for (final p in [pair.first, pair.second])
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                '${MoneyUtils.formatBr(-p.amountMinorUnits)} · '
                '${p.actorName ?? p.createdBy} · '
                '${formatMonthDayOf(p.createdAt)}, ${formatAddisTime(p.createdAt)}',
              ),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () async {
                await widget.setSetting?.call(_putAwayKey(pair), '1');
                if (mounted) setState(() => _paidTwice = null);
              },
              child: const Text('Put away'),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _waitingCard() {
    final count =
        _saleVoids.length +
        _cashVoids.length +
        _purchaseVoids.length +
        _salesmanWaiting.length;
    Widget item(
      String title,
      String sub,
      Future<void> Function() reject,
      Future<void> Function() approve, {
      String? effect,
    }) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              softWrap: true,
              style: TextStyle(
                color: AppDesign.textStrong,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            Text(
              sub,
              softWrap: true,
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            if (effect != null) ...[
              const SizedBox(height: 4),
              Text(
                effect,
                style: TextStyle(
                  color: AppDesign.textSecondary,
                  fontSize: 11.5,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: BusyButton(
                    label: 'Reject',
                    style: BusyButtonStyle.outline,
                    onPressed: reject,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: BusyButton(label: 'Approve', onPressed: approve),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final rows = <Widget>[
      for (final (s, p) in _salesmanWaiting)
        item(
          'Salesman payment ${formatMoney(p.amountMinorUnits)}',
          '${s.numberLabel} · ${s.customerName} · ${salesmanPaymentWay(p)}'
              '${p.createdByName == null ? '' : ' · ${p.createdByName}'}',
          () => _decideSalesman(s, p, false),
          () => _decideSalesman(s, p, true),
          effect: p.method == 'CASH'
              ? 'The cash goes into the drawer when you approve.'
              : null,
        ),
      for (final r in _saleVoids)
        item(
          'Void sale ${r.sale?.receiptNumber ?? ''}'
              '${r.sale == null ? '' : ' · ${formatMoney(r.sale!.totalMinorUnits)}'}',
          '${r.requesterName ?? ''} · "${r.reason}"',
          () => _rejectSaleVoid(r),
          () => _approveSaleVoid(r),
        ),
      for (final m in _cashVoids)
        item(
          'Void ${movementKind(m).toLowerCase()} '
              '${formatMoney(m.amountMinorUnits)}',
          '${m.userName ?? ''} · "${m.voidReason ?? ''}"',
          () => _decideCashVoid(m, false),
          () => _decideCashVoid(m, true),
        ),
      for (final p in _purchaseVoids)
        item(
          'Void purchase ${purchaseReference(p)}',
          '${p.voidRequestedByName ?? ''} · "${p.voidReason ?? ''}"',
          () => _decidePurchaseVoid(p, false),
          () => _decidePurchaseVoid(p, true),
          effect: purchaseVoidEffect(p),
        ),
    ];
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          KitCardTitle(
            'Waiting for you',
            trailing: StatusChip('$count', tone: StatusTone.amber),
          ),
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) Divider(height: 1, color: AppDesign.hairline),
            rows[i],
          ],
        ],
      ),
    );
  }
}

/// Outline pill with coloured text ("+ Credit" green, "− Debit" red).
class _ActionPill extends StatelessWidget {
  final String label;
  final Color color;
  final VoidCallback? onTap;

  const _ActionPill({required this.label, required this.color, this.onTap});

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) {
      return BusyButton(
        label: label,
        big: true,
        style: BusyButtonStyle.outline,
        onPressed: onTap == null ? null : () async => onTap!(),
      );
    }
    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppDesign.pillRadius),
        child: Container(
          height: 40,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppDesign.card,
            borderRadius: BorderRadius.circular(AppDesign.pillRadius),
            border: Border.all(color: color.withValues(alpha: 0.55)),
            boxShadow: AppDesign.pillShadow,
          ),
          child: Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              fontFamily: AppDesign.fontBody,
            ),
          ),
        ),
      ),
    );
  }
}

/// Solid green "Cash in drawer now" tile.
class _DrawerTile extends StatelessWidget {
  final String value;
  final String? caption;

  const _DrawerTile({required this.value, this.caption});

  @override
  Widget build(BuildContext context) {
    if (isPhone(context)) {
      return PhoneHero(
        label: 'Cash in drawer now',
        value: value,
        valueKey: const Key('register_drawer_now'),
        sub: caption,
        color: AppDesign.amountGreen,
      );
    }
    return Container(
      constraints: const BoxConstraints(minHeight: 112),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppDesign.primary,
        borderRadius: BorderRadius.circular(AppDesign.cardRadius),
        boxShadow: AppDesign.softCardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            'Cash in drawer now',
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.9),
              fontSize: 12.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            value,
            key: const Key('register_drawer_now'),
            style: AppDesign.data(
              fontSize: 26,
              weight: FontWeight.w700,
              color: Colors.white,
            ),
          ),
          if (caption != null) ...[
            const SizedBox(height: 4),
            Text(
              caption!,
              style: TextStyle(
                color: Colors.white.withValues(alpha: 0.85),
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// White KPI tile with a letter badge.
class _SmallKpi extends StatelessWidget {
  final String letter;
  final String label;
  final String value;
  final String? caption;
  final StatusTone tone;

  const _SmallKpi({
    required this.letter,
    required this.label,
    required this.value,
    this.caption,
    this.tone = StatusTone.blue,
  });

  @override
  Widget build(BuildContext context) {
    return KpiLetterTile(
      letter: letter,
      label: label,
      value: value,
      caption: caption,
      tone: tone,
    );
  }
}
