import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../core/shell/refresh.dart';
import '../../core/feedback/feedback.dart';
import '../../core/payments/bank_picker.dart';
import '../../core/payments/money_back.dart';
import '../../core/theme/app_design.dart';
import '../../core/theme/ui_kit/ui_kit.dart';
import '../../core/utils/date_formatter.dart';
import 'salesman_dialogs.dart';
import 'salesman_parts.dart';

/// One sale and its steps. Whoever opens it may release it and enter a
/// payment; the owner approves, edits and cancels.
class SalesmanSaleScreen extends StatefulWidget {
  final SalesmanRepository repository;
  final User currentUser;
  final SalesmanBook book;
  final String saleId;
  final VoidCallback? onDataChanged;

  const SalesmanSaleScreen({
    super.key,
    required this.repository,
    required this.currentUser,
    required this.book,
    required this.saleId,
    this.onDataChanged,
  });

  @override
  State<SalesmanSaleScreen> createState() => _SalesmanSaleScreenState();
}

class _SalesmanSaleScreenState extends State<SalesmanSaleScreen> {
  late SalesmanBook _book = widget.book;

  String get _user => widget.currentUser.id;
  bool _may(String action) => widget.currentUser.mayDo(action);
  SalesmanSale get _sale => _book.sale(widget.saleId);

  Future<void> _reload() async {
    try {
      final book = await widget.repository.book(userId: _user);
      if (mounted) setState(() => _book = book);
    } catch (e) {
      if (mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Not refreshed',
          detail: friendlyError(e),
        );
      }
    }
  }

  Future<void> _step(
    Future<void> Function(String id, {required String userId}) action,
    String done,
    String failed,
  ) async {
    final ok = await runAction<bool>(
      context,
      action: () async {
        await action(_sale.id, userId: _user);
        return true;
      },
      successTitle: done,
      successDetail: (_) => _sale.numberLabel,
      failTitle: failed,
    );
    if (ok != true) return;
    widget.onDataChanged?.call();
    if (mounted) await _reload();
  }

  Future<void> _release() =>
      _step(widget.repository.release, 'Sale released', 'Sale not released');

  Future<void> _cancel() async {
    final sale = _sale;
    // A paid sale asks how the money goes back; the loan choice stays out.
    final RefundWay? way;
    if (sale.paid > 0) {
      way = await askMoneyBack(
        context,
        title: 'Cancel sale ${sale.numberLabel}?',
        message:
            '${formatQty(sale.quantityMilliunits, sale.unit)} goes back to '
            '${sale.itemName}. Give ${formatMoney(sale.paid)} back to '
            '${sale.customerName}.',
        total: sale.paid,
        confirmLabel: 'Cancel sale',
      );
      if (way == null || !mounted) return;
    } else {
      final ok = await confirmAction(
        context,
        title: 'Cancel sale ${sale.numberLabel}?',
        message:
            '${formatQty(sale.quantityMilliunits, sale.unit)} goes back to '
            '${sale.itemName}.',
        confirmLabel: 'Cancel sale',
        danger: true,
      );
      if (!ok || !mounted) return;
      way = null;
    }
    final done = await runAction<bool>(
      context,
      action: () async {
        await widget.repository.cancel(sale.id, refund: way, userId: _user);
        return true;
      },
      successTitle: 'Sale cancelled',
      successDetail: (_) => sale.numberLabel,
      failTitle: 'Not cancelled',
    );
    if (done == true) {
      widget.onDataChanged?.call();
      if (mounted) await _reload();
    }
  }

  Future<void> _undo(SalesmanPayment p) async {
    final ok = await confirmAction(
      context,
      title: 'Undo this payment?',
      message:
          '${salesmanPaymentWay(p)} ${formatMoney(p.amountMinorUnits)} of '
          '${_sale.customerName} is owed again.'
          '${p.method == 'CASH' ? ' The cash leaves the Register today.' : ''}',
      confirmLabel: 'Undo payment',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _after(
      undoSalesmanPayment(
        context,
        repository: widget.repository,
        sale: _sale,
        payment: p,
        userId: _user,
      ),
    );
  }

  Future<void> _undoGive() async {
    final sale = _sale;
    final qty = formatQty(sale.quantityMilliunits, sale.unit);
    final ok = await confirmAction(
      context,
      title: 'Undo giving $qty?',
      message: '${sale.itemName} waits in the Warehouse again. The money stays.',
      confirmLabel: 'Undo give',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _after(
      runAction<bool>(
        context,
        action: () async {
          await widget.repository.undoGive(sale.id, userId: _user);
          return true;
        },
        successTitle: 'Give undone',
        successDetail: (_) => '${sale.itemName} $qty',
        failTitle: 'Not undone',
      ).then((done) => done == true),
    );
  }

  Future<void> _return() => _after(
    showSalesmanReturnDialog(
      context,
      repository: widget.repository,
      sale: _sale,
      userId: _user,
    ),
  );

  Future<void> _after(Future<bool> dialog) async {
    if (!await dialog) return;
    widget.onDataChanged?.call();
    if (mounted) await _reload();
  }

  Future<void> _pay() => _after(
    showSalesmanPayDialog(
      context,
      owner: _may('salesman_paid'),
      repository: widget.repository,
      sale: _sale,
      userId: _user,
    ),
  );

  Future<void> _decide(SalesmanPayment p, bool approve) => _after(
    decideSalesmanPayment(
      context,
      repository: widget.repository,
      sale: _sale,
      payment: p,
      userId: _user,
      approve: approve,
    ),
  );

  Future<void> _edit() => _after(
    showSalesmanSaleDialog(
      context,
      repository: widget.repository,
      book: _book,
      userId: _user,
      item: _book.item(_sale.itemId),
      sale: _sale,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final phone = MediaQuery.sizeOf(context).width < 600;
    final sale = _sale;
    final chips = salesmanSaleChips(sale);
    final edit = _may('salesman_edit') && sale.canEdit;
    final cancel = _may('salesman_cancel') && sale.canEdit;
    final ret = _may('salesman_undo') && sale.returnableMilliunits > 0;
    final next = [
      if (sale.canRelease)
        BusyButton(
          label: 'Release',
          style: BusyButtonStyle.blue,
          onPressed: _release,
        ),
      if (sale.canPay &&
          (_may('salesman_paid') ||
              widget.currentUser.mayAsk('salesman_paid')))
        BusyButton(
          label: 'Mark as paid',
          style: BusyButtonStyle.outline,
          onPressed: _pay,
        ),
    ];
    return Scaffold(
      backgroundColor: AppDesign.screenBg,
      appBar: AppTopBar(
        title: 'Sale ${sale.numberLabel}',
        chips: phone ? const [] : chips,
        actions: [
          RefreshButton(onRefresh: _reload),
          MoreMenu(
            tooltip: 'Sale options',
            items: [
              if (phone && edit) MoreMenuItem(label: 'Edit', onTap: _edit),
              if (ret)
                MoreMenuItem(label: 'Return', onTap: _return),
              if (_may('give_undo') &&
                  sale.returnableMilliunits > 0 &&
                  sale.returns.isEmpty)
                MoreMenuItem(label: 'Undo give', onTap: _undoGive),
              if (phone && cancel)
                MoreMenuItem(
                  label: 'Cancel sale',
                  danger: true,
                  onTap: _cancel,
                ),
            ],
          ),
        ],
      ),
      bottomNavigationBar: phone && next.isNotEmpty
          ? SalesmanBottomBar(next)
          : null,
      body: EditorLayout(
        main: [
          if (phone) Wrap(spacing: 6, runSpacing: 6, children: chips),
          _head(sale, phone),
          _line(sale),
          _left(sale),
        ],
        side: [
          KitCard(
            child: Column(
              children: [
                SummaryRow('Total', '${formatMoney(sale.total)} Br', big: true),
                SummaryRow('Paid', formatMoney(sale.paid)),
                SummaryRow(
                  sale.paidTooMuch > 0 && !sale.isCancelled
                      ? 'Paid too much'
                      : 'Remaining',
                  formatMoney(
                    sale.isCancelled ? 0 : sale.remaining.abs(),
                  ),
                  tone: sale.remaining == 0 || sale.isCancelled
                      ? SummaryTone.normal
                      : sale.paidTooMuch > 0
                      ? SummaryTone.red
                      : SummaryTone.amber,
                ),
                if (sale.moneyBack > 0)
                  SummaryRow(
                    'Money given back',
                    formatMoney(sale.moneyBack),
                  ),
              ],
            ),
          ),
          for (final p in sale.waitingPayments) _waiting(p),
          _money(sale),
          _steps(sale),
          if (!phone) ...[
            ...next,
            if (edit)
              BusyButton(
                label: 'Edit',
                style: BusyButtonStyle.outline,
                onPressed: _edit,
              ),
            if (cancel)
              BusyButton(
                label: 'Cancel sale',
                style: BusyButtonStyle.outline,
                onPressed: _cancel,
              ),
            if (ret)
              BusyButton(
                label: 'Return',
                style: BusyButtonStyle.outline,
                onPressed: _return,
              ),
          ],
        ],
      ),
    );
  }

  Widget _waiting(SalesmanPayment p) => KitCard(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SummaryRow(
          'Waiting for the owner',
          formatMoney(p.amountMinorUnits),
          tone: SummaryTone.amber,
          bold: true,
        ),
        Text(
          '${salesmanPaymentWay(p)}'
          '${p.createdByName == null ? '' : ' · ${p.createdByName}'}'
          ' · ${formatAddisDateTime(p.createdAt)}',
          style: AppDesign.body(color: AppDesign.textMuted, fontSize: 12.5),
        ),
        if (_may('approve_requests')) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: BusyButton(
                  label: 'Reject',
                  style: BusyButtonStyle.outline,
                  onPressed: () => _decide(p, false),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: BusyButton(
                  label: 'Approve',
                  onPressed: () => _decide(p, true),
                ),
              ),
            ],
          ),
        ],
      ],
    ),
  );

  /// Every payment with its answer, and the goods that came back.
  Widget _money(SalesmanSale sale) {
    if (sale.payments.isEmpty && sale.returns.isEmpty) {
      return const SizedBox.shrink();
    }
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Money', style: AppDesign.typeSectionTitle),
          const SizedBox(height: 6),
          for (final p in sale.payments)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: LineItemCell(
                      '${salesmanPaymentWay(p)} '
                      '${formatMoney(p.amountMinorUnits)}',
                      sub: '${formatAddisDateTime(p.createdAt)}'
                          '${p.createdByName == null ? '' : ' · ${p.createdByName}'}',
                    ),
                  ),
                  if (p.undoneAt != null)
                    const StatusChip('Undone', tone: StatusTone.red)
                  else if (p.isWaiting)
                    const StatusChip('Waiting', tone: StatusTone.amber)
                  else if (_may('salesman_undo') && p.counts && !sale.isCancelled)
                    BusyButton(
                      label: 'Undo',
                      style: BusyButtonStyle.outline,
                      onPressed: () => _undo(p),
                    ),
                ],
              ),
            ),
          for (final r in sale.returns)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  Expanded(
                    child: LineItemCell(
                      '${formatQty(r.quantityMilliunits, sale.unit)} back',
                      sub: '${r.reason} · ${formatAddisDateTime(r.createdAt)}',
                    ),
                  ),
                  if (r.cashMinorUnits + r.bankMinorUnits > 0)
                    Text(
                      moneyBackText(
                        r.cashMinorUnits,
                        r.bankMinorUnits,
                        r.bankName,
                      ),
                      style: AppDesign.body(
                        color: AppDesign.textMuted,
                        fontSize: 12.5,
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _box(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      KitLabel(label),
      Container(
        constraints: const BoxConstraints(minHeight: 42),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: AppDesign.fieldFill,
          borderRadius: BorderRadius.circular(AppDesign.fieldRadius),
          border: Border.all(color: AppDesign.fieldBorder),
        ),
        child: Text(value, style: AppDesign.body(color: AppDesign.textStrong)),
      ),
    ],
  );

  Widget _head(SalesmanSale sale, bool phone) {
    final customer = _box('Customer', sale.customerName);
    final date = _box('Date', formatDayShort(toAddisAbabaTime(sale.createdAt)));
    return KitCard(
      child: phone
          ? Column(children: [customer, const SizedBox(height: 12), date])
          : Row(
              children: [
                Expanded(flex: 8, child: customer),
                const SizedBox(width: 12),
                Expanded(flex: 5, child: date),
              ],
            ),
    );
  }

  Widget _line(SalesmanSale sale) => LinesTable(
    rowCount: 1,
    columns: const [
      LinesTableColumn('Item', flex: 3),
      LinesTableColumn('Unit', flex: 2),
      LinesTableColumn('Qty', flex: 2, align: TextAlign.right),
      LinesTableColumn('Unit price', flex: 2, align: TextAlign.right),
      LinesTableColumn('Total', flex: 2, align: TextAlign.right),
    ],
    cells: (_) => [
      LineItemCell(sale.itemName),
      LineTextCell(sale.unit),
      LineAmountCell(formatQty(sale.quantityMilliunits, '')),
      LineAmountCell(formatMoney(sale.unitPriceMinorUnits), bold: false),
      LineAmountCell(formatMoney(sale.total)),
    ],
    phoneRow: (_) => Row(
      children: [
        Expanded(
          child: LineItemCell(
            sale.itemName,
            sub:
                '${formatQty(sale.quantityMilliunits, sale.unit)} × '
                '${formatMoney(sale.unitPriceMinorUnits)}',
          ),
        ),
        LineAmountCell(formatMoney(sale.total)),
      ],
    ),
  );

  Widget _left(SalesmanSale sale) {
    final left = _book.leftOf(_book.item(sale.itemId));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      decoration: BoxDecoration(
        color: left < 0 ? AppDesign.chipRedFill : AppDesign.chipBlueFill,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        'Left: ${formatQty(left, sale.unit)} of ${sale.itemName}.',
        style: AppDesign.body(
          color: left < 0 ? AppDesign.chipRedText : AppDesign.chipBlueText,
          fontSize: 13,
        ),
      ),
    );
  }

  Widget _steps(SalesmanSale sale) {
    String at(DateTime? time, String otherwise) =>
        time == null ? otherwise : formatAddisDateTime(time);
    final ways = [
      if (sale.paidBy('CASH') > 0) 'Cash',
      ...{
        for (final p in sale.payments)
          if (p.counts && p.method == 'BANK') bankLabel(p.bankName),
      },
    ].join(' and ');
    final steps = [
      (true, 'Saved', formatAddisDateTime(sale.createdAt)),
      (
        sale.releasedAt != null,
        'Released',
        at(sale.releasedAt, 'Goes to Warehouse, Salesman'),
      ),
      (
        sale.givenAt != null,
        'Given',
        at(
          sale.givenAt,
          'All ${formatQty(sale.quantityMilliunits, sale.unit)} at once',
        ),
      ),
      (
        sale.isPaid,
        'Paid',
        sale.isPaid ? ways : '${formatMoney(sale.remaining)} remaining',
      ),
      (sale.isDone, 'In history', 'By itself when it is given and paid'),
    ];
    if (sale.isCancelled) {
      return KitCard(
        child: SalesmanRow(
          title: 'Cancelled',
          sub: formatAddisDateTime(sale.cancelledAt!),
          value: '',
        ),
      );
    }
    final current = steps.indexWhere((s) => !s.$1);
    return KitCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Steps', style: AppDesign.typeSectionTitle),
          const SizedBox(height: 6),
          for (var i = 0; i < steps.length; i++)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _dot(steps[i].$1, i == current),
                  const SizedBox(width: 10),
                  Expanded(child: LineItemCell(steps[i].$2, sub: steps[i].$3)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _dot(bool done, bool current) => Container(
    width: 22,
    height: 22,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      color: done
          ? AppDesign.primary
          : current
          ? AppDesign.chipBlueFill
          : AppDesign.chipGreyFill,
    ),
    child: done
        ? const Icon(
            CupertinoIcons.checkmark,
            size: 12,
            color: AppDesign.onPrimary,
          )
        : current
        ? const Icon(CupertinoIcons.circle_fill, size: 8, color: AppDesign.blue)
        : null,
  );
}
