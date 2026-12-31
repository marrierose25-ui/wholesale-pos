import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../../core/feedback/feedback.dart';
import '../../../core/history/history.dart';
import '../../../core/printing/print_actions.dart';
import '../../../core/printing/print_document.dart';
import '../../../core/printing/templates/sale_receipt_print.dart';
import '../../../core/payments/money_back.dart';
import '../../../core/theme/app_design.dart';
import '../../../core/theme/ui_kit/ui_kit.dart';
import '../../../core/utils/date_formatter.dart';
import 'sale_edit_flows.dart';
import 'sale_edit_items_screen.dart';
import 'sale_history_source.dart';
import '../../../core/requests/requests.dart';

/// Opens the sale preview.
Future<void> openSalePreview(
  BuildContext context, {
  required Sale sale,
  required SaleScreensDeps deps,
}) {
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => SalePreviewScreen(sale: sale, deps: deps),
    ),
  );
}

/// Sale preview: details grid, Items | Payments | ቀሪ እቃ | Changes tabs and
/// the ⋮ menu (Edit items, Edit payments, Print, Save as PDF, Return items,
/// Void sale / Approve void).
class SalePreviewScreen extends StatefulWidget {
  final Sale sale;
  final SaleScreensDeps deps;

  const SalePreviewScreen({super.key, required this.sale, required this.deps});

  @override
  State<SalePreviewScreen> createState() => _SalePreviewScreenState();
}

class _SalePreviewScreenState extends State<SalePreviewScreen> {
  late Sale _sale = widget.sale;
  List<SaleRevision> _revisions = const [];
  String? _revisionsError;
  List<PickupHistoryRow>? _pickupRows;
  PosCustomer? _customer;
  VoidRequest? _pendingRequest;

  SaleScreensDeps get deps => widget.deps;

  @override
  void initState() {
    super.initState();
    _loadExtras();
  }

  Future<void> _loadExtras() async {
    final sale = _sale;
    if (sale.isEdited) {
      try {
        final revisions = await deps.sales.getSaleRevisions(
          sale.id,
          userId: deps.currentUser.id,
        );
        if (mounted) setState(() => _revisions = revisions);
      } catch (error) {
        if (mounted) setState(() => _revisionsError = friendlyError(error));
      }
    }
    final pickups = deps.pickups;
    if (sale.collectLater && pickups != null) {
      try {
        final rows = await pickups.listHistory(saleId: sale.id);
        if (mounted) setState(() => _pickupRows = rows);
      } catch (_) {
        // The ቀሪ እቃ tab shows its own empty state.
      }
    }
    final credit = deps.credit;
    final customerId = sale.customerId;
    if (credit != null && customerId != null) {
      try {
        final all = await credit.listCustomers();
        for (final c in all) {
          if (c.id == customerId && mounted) setState(() => _customer = c);
        }
      } catch (_) {}
    }
    if (deps.canApprove && sale.hasPendingVoidRequest) {
      try {
        final requests = await deps.sales.getPendingVoidRequests(
          userId: deps.currentUser.id,
        );
        for (final r in requests) {
          if (r.saleId == sale.id && mounted) {
            setState(() => _pendingRequest = r);
          }
        }
      } catch (_) {}
    }
  }

  /// Re-reads this sale after an edit / void.
  Future<void> _reload() async {
    final created = _sale.createdAt.toLocal();
    final dayStart = DateTime(created.year, created.month, created.day);
    try {
      final sales = await deps.sales.getSales(
        userId: deps.currentUser.id,
        period: DateRange(
          start: dayStart,
          end: dayStart.add(const Duration(days: 1)),
        ),
      );
      for (final s in sales) {
        if (s.id == _sale.id && mounted) {
          setState(() {
            _sale = s;
            _revisions = const [];
            _revisionsError = null;
            _pendingRequest = null;
          });
        }
      }
    } catch (_) {}
    await _loadExtras();
  }

  Future<pw.Document> _buildReceipt() async {
    final sale = _sale;
    final pickups = deps.pickups;
    // Read again: goods may have been given since this page opened.
    final rows =
        sale.collectLater && sale.status != 'VOIDED' && pickups != null
        ? await pickups.listHistory(saleId: sale.id)
        : null;
    return buildSaleReceiptPrint(
      model: SaleReceiptModel.fromSale(
        sale,
        collectLater: rows == null
            ? const []
            : saleRowsStillToCollect(sale, rows),
        customerName: saleCustomerName(sale, _customer),
      ),
      header: await loadPrintHeader(),
    );
  }

  String get _fileName =>
      printFileName('Sale', _sale.receiptNumber, date: _sale.createdAt);

  Future<void> _editItems() async {
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SaleEditItemsScreen(sale: _sale, deps: deps),
      ),
    );
    if (saved == true) await _reload();
  }

  Future<void> _editPayments() async {
    if (await showEditPaymentsDialog(context, deps: deps, sale: _sale)) {
      await _reload();
    }
  }

  Future<void> _returnItems() async {
    if (await showReturnItemsDialog(context, deps: deps, sale: _sale)) {
      await _reload();
    }
  }

  Future<void> _void() async {
    if (await showVoidSaleDialog(context, deps: deps, sale: _sale)) {
      await _reload();
    }
  }

  Future<void> _approveVoid() async {
    final request = _pendingRequest;
    if (request == null) return;
    if (await approveSaleVoid(
      context,
      deps: deps,
      requestId: request.id,
      receiptNumber: _sale.receiptNumber,
      sale: _sale,
    )) {
      await _reload();
    }
  }

  Future<void> _rejectVoid() async {
    final request = _pendingRequest;
    if (request == null) return;
    final ok = await runAction<bool>(
      context,
      action: () async {
        await deps.sales.rejectVoidRequest(request.id, deps.currentUser.id);
        return true;
      },
      successTitle: 'Void rejected',
      successDetail: (_) => _sale.receiptNumber,
      failTitle: 'Void not rejected',
    );
    if (ok == true) {
      deps.onChanged?.call();
      await _reload();
    }
  }

  List<MoreMenuItem> get _menu {
    final sale = _sale;
    final voided = sale.status == 'VOIDED';
    final pending = sale.hasPendingVoidRequest;
    final canEdit = !voided && !pending && sale.customerId != 'giveaway' && deps.inventory != null;
    bool may(String a) => deps.currentUser.mayDo(a) || deps.currentUser.mayAsk(a);
    final canReturn = canEdit && may('sale_return');
    final canRaise = canEdit && may('sale_edit');
    return [
      if (canRaise || (canEdit && may('sale_lower')))
        MoreMenuItem(
          label: !deps.currentUser.mayDo('sale_edit') &&
                  deps.currentUser.mayAsk('sale_lower')
              ? 'Ask to make it smaller'
              : 'Edit items',
          onTap: _editItems,
        ),
      if (canRaise) MoreMenuItem(label: 'Edit payments', onTap: _editPayments),
      MoreMenuItem(
        label: 'Print',
        onTap: () => printDocument(context, _buildReceipt, _fileName),
      ),
      MoreMenuItem(
        label: 'Save as PDF',
        onTap: () => savePdfDocument(context, _buildReceipt, _fileName),
      ),
      if (canReturn)
        MoreMenuItem(
          label: deps.currentUser.mayAsk('sale_return')
              ? 'Ask to return items'
              : 'Return items',
          onTap: _returnItems,
        ),
      if (!voided && !pending)
        if (may('sale_void'))
          MoreMenuItem(label: 'Void sale', danger: true, onTap: _void),
      if (!voided && pending && deps.canApprove && _pendingRequest != null) ...[
        MoreMenuItem(label: 'Approve void', danger: true, onTap: _approveVoid),
        MoreMenuItem(label: 'Reject void', onTap: _rejectVoid),
      ],
    ];
  }

  int? get _profit {
    var profit = 0;
    for (final item in _sale.items) {
      final cost = item.unitCostMm;
      if (cost == null) return null;
      final base = CollectLaterMath.lineOutMilliunits(
        billingQuantityMilliunits: item.billingQuantityMilliunits,
        unitFactorMilliunits: item.unitFactorMilliunits,
      );
      profit += item.lineTotalMinorUnits - CostMath.valueMinor(base, cost);
    }
    return profit;
  }

  @override
  Widget build(BuildContext context) {
    final sale = _sale;
    final voided = sale.status == 'VOIDED';
    final paidNow =
        salePaidByAfterRefunds(sale, 'CASH') +
        salePaidByAfterRefunds(sale, 'BANK');
    final profit = deps.canSeeCost ? _profit : null;
    final name = saleCustomerName(sale, _customer);
    return HistoryPreviewScaffold(
      title: 'Sale ${sale.receiptNumber}',
      chips: [
        if (sale.loanAfterRefundsMinorUnits > 0 && !voided)
          const StatusChipData('Loan', tone: StatusTone.amber),
        if (sale.isEdited)
          const StatusChipData('Edited', tone: StatusTone.amber),
        if (voided) const StatusChipData('Voided', tone: StatusTone.red),
        if (!voided && sale.hasPendingVoidRequest)
          const StatusChipData('Void waiting', tone: StatusTone.red),
      ],
      onPrint: () => printDocument(context, _buildReceipt, _fileName),
      moreItems: _menu,
      detailsTitle: 'Sale details',
      below: RequestsCard(
        userId: deps.currentUser.id,
        targetId: sale.id,
        onAnswered: () {
          deps.onChanged?.call();
          _reload();
        },
      ),
      details: [
        HistoryDetail('Customer', name),
        HistoryDetail('Phone', _customer?.phone ?? '—'),
        HistoryDetail('Date', formatAddisDateTime(sale.createdAt)),
        HistoryDetail('Cashier', sale.cashierName ?? '—'),
        HistoryDetail(
          'Sale total',
          MoneyUtils.formatBr(sale.revenueAfterRefundsMinorUnits),
          tone: voided ? AppDesign.textMuted : AppDesign.amountGreen,
        ),
        HistoryDetail('Paid now', MoneyUtils.formatBr(paidNow)),
        HistoryDetail(
          'On loan',
          MoneyUtils.formatBr(sale.loanAfterRefundsMinorUnits),
          tone: sale.loanAfterRefundsMinorUnits > 0 ? AppDesign.amountAmber : null,
        ),
        if (deps.canSeeCost)
          HistoryDetail(
            'Profit',
            profit == null ? '—' : MoneyUtils.formatBr(profit),
          ),
        if (sale.isEdited && sale.editedAt != null)
          HistoryDetail('Edited', formatAddisDateTime(sale.editedAt!)),
        if (voided)
          HistoryDetail(
            'Voided',
            sale.voidReason ?? '—',
            tone: AppDesign.amountRed,
          ),
        if (sale.refundCashMinorUnits + sale.refundBankMinorUnits > 0)
          HistoryDetail(
            'Money given back',
            moneyBackText(
              sale.refundCashMinorUnits,
              sale.refundBankMinorUnits,
              sale.refundBankName,
            ),
          ),
      ],
      tabs: [
        HistoryTab(
          'Items',
          (_) => HistoryItemsTable(
            rows: [
              for (final item in sale.items)
                HistoryItemRow(
                  name: item.productNameSnapshot,
                  sku: '',
                  qtyText: item.quantityText,
                  unitPriceMinor: item.unitPriceSnapshotMinorUnits,
                  totalMinor: item.lineTotalMinorUnits,
                ),
            ],
            totalMinor: sale.revenueAfterRefundsMinorUnits,
          ),
        ),
        HistoryTab('Payments', (_) => _paymentsTab()),
        if (sale.collectLater) HistoryTab('ቀሪ እቃ', (_) => _pickupsTab()),
        HistoryTab('Changes', (_) => _changesTab()),
      ],
    );
  }

  Widget _listCard(List<Widget> rows, {String empty = 'Nothing here'}) {
    return KitCard(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
      child: rows.isEmpty
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Text(
                empty,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: AppDesign.textMuted,
                  fontSize: 13,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < rows.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: AppDesign.hairline),
                  rows[i],
                ],
              ],
            ),
    );
  }

  Widget _line(String title, String sub, String amount, {Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  softWrap: true,
                  style: TextStyle(
                    color: AppDesign.textStrong,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    fontFamily: AppDesign.fontBody,
                  ),
                ),
                if (sub.isNotEmpty)
                  Text(
                    sub,
                    softWrap: true,
                    style: TextStyle(
                      color: AppDesign.textMuted,
                      fontSize: 11.5,
                      fontFamily: AppDesign.fontBody,
                    ),
                  ),
              ],
            ),
          ),
          Text(
            amount,
            style: AppDesign.data(
              fontSize: 13.5,
              weight: FontWeight.w700,
              color: color ?? AppDesign.textStrong,
            ),
          ),
        ],
      ),
    );
  }

  static String _methodLabel(String method) => switch (method) {
    'CASH' => 'Cash',
    'BANK' => 'Bank transfer',
    _ => 'Loan',
  };

  Widget _paymentsTab() {
    final sale = _sale;
    final rows = <Widget>[];
    if (sale.payments.isEmpty) {
      rows.add(
        _line(
          _methodLabel(
            sale.paymentMethod == 'LOAN' ? 'LOAN' : sale.paymentMethod,
          ),
          formatAddisDateTime(sale.createdAt),
          formatMoney(sale.revenueAfterRefundsMinorUnits),
        ),
      );
    }
    for (final p in sale.payments) {
      rows.add(
        _line(
          p.bankName == null
              ? _methodLabel(p.method)
              : '${_methodLabel(p.method)} · ${p.bankName}',
          formatAddisDateTime(p.createdAt),
          formatMoney(p.amountMinorUnits),
          color: p.method == 'LOAN' ? AppDesign.amountAmber : null,
        ),
      );
    }
    void givenBack(int cash, int bank, String? bankName, DateTime at, String why) {
      for (final (label, amount) in [
        ('Cash', cash),
        (bankName == null ? 'Bank' : 'Bank · $bankName', bank),
      ]) {
        if (amount <= 0) continue;
        rows.add(
          _line(
            '$label given back',
            '${formatAddisDateTime(at)} · $why',
            '−${formatMoney(amount)}',
            color: AppDesign.amountRed,
          ),
        );
      }
    }

    for (final r in _revisions) {
      final before = r.before;
      final after = r.after;
      final money = r.refundCashMinorUnits + r.refundBankMinorUnits;
      if (money > 0) {
        givenBack(
          r.refundCashMinorUnits,
          r.refundBankMinorUnits,
          r.refundBankName,
          r.editedAt,
          'items returned · ${r.editedByName ?? '—'}',
        );
        continue;
      }
      for (final (method, delta) in [
        ('CASH', after.cashMinorUnits - before.cashMinorUnits),
        ('BANK', after.bankMinorUnits - before.bankMinorUnits),
        ('LOAN', after.loanMinorUnits - before.loanMinorUnits),
      ]) {
        if (delta == 0) continue;
        rows.add(
          _line(
            '${_methodLabel(method)} ${delta > 0 ? 'added' : 'taken back'}',
            '${formatAddisDateTime(r.editedAt)} · ${r.editedByName ?? '—'}',
            '${delta > 0 ? '+' : '−'}${formatMoney(delta.abs())}',
            color: delta > 0 ? AppDesign.amountGreen : AppDesign.amountRed,
          ),
        );
      }
    }
    for (final p in _pickupRows ?? const <PickupHistoryRow>[]) {
      if (p.kind != 'CANCEL' || p.refundMethod == 'LOAN') continue;
      final byBank = p.refundMethod == 'BANK';
      givenBack(
        byBank ? 0 : p.refundMinorUnits,
        byBank ? p.refundMinorUnits : 0,
        p.bankName,
        p.createdAt,
        'ቀሪ እቃ refund',
      );
    }
    if (sale.voidedAt case final at?) {
      givenBack(
        sale.refundCashMinorUnits,
        sale.refundBankMinorUnits,
        sale.refundBankName,
        at,
        'sale voided',
      );
    }
    return _listCard(rows, empty: 'No payments');
  }

  Widget _pickupsTab() {
    final rows = _pickupRows;
    if (rows == null) {
      return _listCard(const [], empty: 'Loading ቀሪ እቃ');
    }
    final collected = <String, int>{};
    final cancelled = <String, int>{};
    for (final r in rows) {
      final map = r.kind == 'CANCEL' ? cancelled : collected;
      map[r.saleItemId] = (map[r.saleItemId] ?? 0) +
          (r.kind == 'UNDO_PICKUP' ? -r.quantityMilliunits : r.quantityMilliunits);
    }
    return _listCard([
      for (final item in _sale.items)
        () {
          final out = CollectLaterMath.lineOutMilliunits(
            billingQuantityMilliunits: item.billingQuantityMilliunits,
            unitFactorMilliunits: item.unitFactorMilliunits,
          );
          final got = collected[item.id] ?? 0;
          final gone = cancelled[item.id] ?? 0;
          final waiting = CollectLaterMath.waitingMilliunits(
            lineOutMilliunits: out,
            collectedMilliunits: got,
            cancelledMilliunits: gone,
          );
          // In the unit it was sold in ("2 carton"); a part of one is counted
          // in the item's smallest unit ("5 of 36").
          final factor = item.unitFactorMilliunits ?? 1000;
          final unit = item.quantityText
              .replaceFirst(RegExp(r'^[\d.,\s]+'), '')
              .trim();
          String q(int m) => factor > 0 && m * 1000 % factor == 0
              ? '${MoneyUtils.milliunitsToString(m * 1000 ~/ factor)} $unit'
                    .trim()
              : '${MoneyUtils.milliunitsToString(m)} of '
                    '${MoneyUtils.milliunitsToString(out)}';
          return _line(
            item.productNameSnapshot,
            'Collected ${q(got)}'
            '${gone > 0 ? ' · Cancelled ${q(gone)}' : ''}',
            waiting > 0 ? 'Waiting ${q(waiting)}' : 'Done',
            color: waiting > 0 ? AppDesign.amountAmber : AppDesign.amountGreen,
          );
        }(),
    ]);
  }

  static String _kindLabel(String kind) => switch (kind) {
    'ITEMS' => 'Items changed',
    'PAYMENTS' => 'Payments changed',
    'RETURN' => 'Items returned',
    _ => kind,
  };

  Widget _changesTab() {
    if (_revisionsError != null) {
      return _listCard(const [], empty: _revisionsError!);
    }
    return _listCard([
      for (final r in _revisions.reversed)
        InkWell(
          onTap: () => _showRevision(r),
          child: _line(
            _kindLabel(r.kind),
            '${formatAddisDateTime(r.editedAt)} · ${r.editedByName ?? '—'}'
                '${(r.note ?? '').isEmpty ? '' : ' · ${r.note}'}',
            '${formatMoney(r.before.totalMinorUnits)} → '
                '${formatMoney(r.after.totalMinorUnits)}',
          ),
        ),
    ], empty: 'Never edited');
  }

  Future<void> _showRevision(SaleRevision r) async {
    Widget table(String title, SaleSnapshot s) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        KitLabel(title),
        for (final l in s.lines)
          SummaryRow(
            '${l.name} ${MoneyUtils.milliunitsToString(l.quantityMilliunits)} × '
            '${formatMoney(l.unitPriceMinorUnits)}',
            formatMoney(l.lineTotalMinorUnits),
          ),
        SummaryRow('Total', formatMoney(s.totalMinorUnits), bold: true),
        Text(
          'Cash ${formatMoney(s.cashMinorUnits)} · '
          'Bank ${formatMoney(s.bankMinorUnits)} · '
          'Loan ${formatMoney(s.loanMinorUnits)}',
          style: TextStyle(
            color: AppDesign.textMuted,
            fontSize: 11.5,
            fontFamily: AppDesign.fontBody,
          ),
        ),
      ],
    );
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => KitDialog(
        title: _kindLabel(r.kind),
        badge: StatusChip(formatAddisDateTime(r.editedAt)),
        body: [
          table('Before', r.before),
          const KitDivider(vertical: 12),
          table('After', r.after),
        ],
        actions: [
          BusyButton(
            label: 'Close',
            style: BusyButtonStyle.outline,
            onPressed: () async => Navigator.of(dialogContext).pop(),
          ),
        ],
      ),
    );
  }
}
