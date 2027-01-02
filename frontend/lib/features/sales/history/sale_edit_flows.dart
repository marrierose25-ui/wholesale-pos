import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart' hide AppBackend;
import 'package:pos_core/pos_core.dart';

import '../../../core/feedback/feedback.dart';
import '../../../core/payments/bank_picker.dart';
import '../../../core/payments/money_back.dart';
import '../../../core/theme/app_design.dart';
import '../../../core/theme/ui_kit/ui_kit.dart';
import '../../../core/utils/date_formatter.dart';
import 'sale_history_source.dart';
import '../../../core/requests/requests.dart';

/// The current tender split of [sale] (cash / bank / credit).
SalePaymentSplit saleSplit(Sale sale) => SalePaymentSplit(
  cash: salePaidBy(sale, 'CASH'),
  bank: salePaidBy(sale, 'BANK'),
  loan: sale.loanMinorUnits,
);

/// One sale line with its product resolved (unit chain + stock).
class ResolvedSaleLine {
  final SaleItem item;
  final PosInventoryProductMatch match;
  final int unitIndex;

  const ResolvedSaleLine({
    required this.item,
    required this.match,
    required this.unitIndex,
  });

  SaleEditLine toEditLine({int? quantityMilliunits, int? unitPrice}) =>
      SaleEditLine(
        productId: item.productId,
        unitIndex: unitIndex,
        quantityMilliunits:
            quantityMilliunits ?? item.billingQuantityMilliunits ?? 0,
        unitPriceMinorUnits: unitPrice ?? item.unitPriceSnapshotMinorUnits,
      );
}

/// Looks every line's product up in its store so edits keep the billed unit.
/// Throws a plain-sentence exception when an item can no longer be found.
Future<List<ResolvedSaleLine>> resolveSaleLines(
  PosInventoryRepository inventory,
  Sale sale,
) async {
  final result = <ResolvedSaleLine>[];
  for (final item in sale.items) {
    final storeId = item.stockStoreId;
    if (storeId == null) {
      throw Exception('${item.productNameSnapshot} has no store on this sale.');
    }
    final matches = await inventory.searchProducts(
      storeId: storeId,
      query: item.productNameSnapshot,
      limit: 50,
    );
    PosInventoryProductMatch? match;
    for (final m in matches) {
      if (m.product.id == item.productId) match = m;
    }
    if (match == null) {
      throw Exception(
        '${item.productNameSnapshot} could not be found in its store.',
      );
    }
    final product = match.product;
    var unitIndex = -1;
    for (var i = 0; i < product.unitOptionCount; i++) {
      if (product.unitFactorMilliunitsAt(i) == item.unitFactorMilliunits) {
        unitIndex = i;
        break;
      }
    }
    if (unitIndex < 0) {
      throw Exception(
        'The units of ${product.name} changed after this sale, so it can '
        'not be edited here.',
      );
    }
    result.add(
      ResolvedSaleLine(item: item, match: match, unitIndex: unitIndex),
    );
  }
  return result;
}

String _splitText(SalePaymentSplit s) {
  final parts = <String>[
    if (s.cash > 0) 'cash ${formatMoney(s.cash)}',
    if (s.bank > 0) 'bank ${formatMoney(s.bank)}',
    if (s.loan > 0) 'loan ${formatMoney(s.loan)}',
  ];
  return parts.isEmpty ? 'nothing paid' : parts.join(' · ');
}

/// Offers to ask when an edit was refused only for want of a yes.
Future<bool?> askForEdit(
  BuildContext context,
  Object error,
  Sale sale,
  SaleEdit edit,
  String userId,
) async {
  final returning = edit.kind == 'RETURN';
  return await offerToAsk(
        context,
        error,
        action: returning ? 'sale_return' : 'sale_lower',
        targetId: sale.id,
        wanted: edit.toApiBody(),
        line: returning
            ? 'Return items of sale ${sale.receiptNumber}'
            : 'Make sale ${sale.receiptNumber} smaller',
        userId: userId,
      )
      ? true
      : null;
}

/// Moves the split from [oldTotal] to [newTotal]: extra money defaults to
/// Cash; less money comes back from Cash first, then Bank, then credit.
SalePaymentSplit adjustSplit(SalePaymentSplit old, int newTotal) {
  final diff = newTotal - old.total;
  if (diff >= 0) {
    return SalePaymentSplit(
      cash: old.cash + diff,
      bank: old.bank,
      loan: old.loan,
    );
  }
  var less = -diff;
  final cash = old.cash >= less ? old.cash - less : 0;
  less -= old.cash - cash;
  final bank = old.bank >= less ? old.bank - less : 0;
  less -= old.bank - bank;
  final loan = old.loan - less;
  return SalePaymentSplit(cash: cash, bank: bank, loan: loan < 0 ? 0 : loan);
}

/// Edit payments dialog. With [newLines] it finishes an
/// Edit items change (kind ITEMS) as ONE editSale call; without, it only
/// moves money between cash / bank / credit (kind PAYMENTS).
/// Returns true when the sale was saved.
Future<bool> showEditPaymentsDialog(
  BuildContext context, {
  required SaleScreensDeps deps,
  required Sale sale,
  List<SaleEditLine>? newLines,
  int? newTotal,
  String kind = 'PAYMENTS',
}) async {
  final lines = newLines ?? await _currentLinesOrNull(context, deps, sale);
  if (lines == null || !context.mounted) return false;
  final total = newTotal ?? sale.totalMinorUnits;
  final before = saleSplit(sale);
  final start = newTotal == null ? before : adjustSplit(before, total);
  final cash = TextEditingController(
    text: MoneyUtils.minorUnitsToString(start.cash),
  );
  final banks = BankSplit(
    SaleEditMath.banksFor([
      for (final p in sale.payments)
        if (p.method == 'BANK') (name: p.bankName, amount: p.amountMinorUnits),
    ], start.bank),
  );
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) {
        final c = MoneyUtils.stringToMinorUnits(cash.text.trim()) ?? -1;
        final b = banks.total ?? -1;
        final loan = total - c - b;
        final noLoan =
            sale.customerId == null ||
            sale.customerId == 'walk-in' ||
            sale.customerId == 'giveaway';
        String? problem;
        if (c < 0 || b < 0) {
          problem = 'Enter amounts like 1500 or 1500.50.';
        } else if (loan < 0) {
          problem = 'Cash + bank can not be more than the sale total.';
        } else if (loan > 0 && noLoan) {
          problem = 'Pick a saved customer to leave money on loan.';
        } else {
          problem = banks.problem;
        }
        return KitDialog(
          title: 'Edit payments',
          badge: StatusChip(sale.receiptNumber, tone: StatusTone.blue),
          body: [
            SummaryRow('Sale total', formatMoney(total), bold: true),
            const SizedBox(height: 8),
            const KitLabel('Cash'),
            KitTextField(
              fieldKey: const Key('edit_pay_cash'),
              controller: cash,
              numeric: true,
              onChanged: (_) => setLocal(() {}),
            ),
            const SizedBox(height: 10),
            const KitLabel('Bank transfer'),
            KitTextField(
              fieldKey: const Key('edit_pay_bank'),
              controller: banks.first,
              numeric: true,
              onChanged: (_) => setLocal(() {}),
            ),
            if (banks.isUsed) ...[
              const SizedBox(height: 10),
              BankSplitFields(
                split: banks,
                onChanged: () => setLocal(() {}),
              ),
            ],
            const SizedBox(height: 8),
            SummaryRow(
              'On loan',
              loan < 0 ? '—' : formatMoney(loan),
              bold: true,
              tone: loan > 0 ? SummaryTone.amber : SummaryTone.normal,
            ),
            Text(
              'Before: ${_splitText(before)}',
              style: TextStyle(
                color: AppDesign.textMuted,
                fontSize: 11.5,
                fontFamily: AppDesign.fontBody,
              ),
            ),
            if (problem != null) ...[
              const SizedBox(height: 6),
              Text(
                problem,
                style: TextStyle(
                  color: AppDesign.amountAmber,
                  fontSize: 12,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ],
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(dialogContext).pop(false),
            ),
            BusyButton(
              key: const Key('edit_pay_save'),
              label: 'Save payments',
              onPressed: problem != null
                  ? null
                  : () async {
                      if (!await _confirmOldDayEdit(
                        dialogContext,
                        sale,
                        c - before.cash,
                        cashChange: true,
                      )) {
                        return;
                      }
                      if (!dialogContext.mounted) return;
                      final edit = SaleEdit(
                              saleId: sale.id,
                              expectedRevision: sale.editCount,
                              newLines: lines,
                              newPayments: SalePaymentSplit(
                                cash: c,
                                bank: b,
                                loan: loan,
                                bankName: banks.parts.firstOrNull?.name,
                                banks: banks.parts,
                              ),
                              kind: kind,
                            );
                      final ok = await runAction<bool>(
                        dialogContext,
                        action: () async {
                          await deps.sales.editSale(edit, userId: deps.currentUser.id);
                          return true;
                        },
                        successTitle: 'Sale updated',
                        successDetail: (_) =>
                            '${sale.receiptNumber} · ${MoneyUtils.formatBr(total)}',
                        failTitle: 'Sale not updated',
                        instead: (e) =>
                            askForEdit(dialogContext, e, sale, edit, deps.currentUser.id),
                      );
                      if (ok == true && dialogContext.mounted) {
                        Navigator.of(dialogContext).pop(true);
                      }
                    },
            ),
          ],
        );
      },
    ),
  );
  if (saved == true) deps.onChanged?.call();
  return saved == true;
}

Future<List<SaleEditLine>?> _currentLinesOrNull(
  BuildContext context,
  SaleScreensDeps deps,
  Sale sale,
) async {
  final inventory = deps.inventory;
  if (inventory == null) return null;
  try {
    final resolved = await resolveSaleLines(inventory, sale);
    return [for (final r in resolved) r.toEditLine()];
  } catch (error) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Can not edit this sale',
        detail: friendlyError(error),
      );
    }
    return null;
  }
}

/// Return items dialog: per line − / + (0..bought), the
/// refund amount and where it comes from. Saves ONE editSale(kind RETURN).
Future<bool> showReturnItemsDialog(
  BuildContext context, {
  required SaleScreensDeps deps,
  required Sale sale,
}) async {
  final inventory = deps.inventory;
  if (inventory == null) return false;
  List<ResolvedSaleLine> resolved;
  try {
    resolved = await resolveSaleLines(inventory, sale);
  } catch (error) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Can not return items',
        detail: friendlyError(error),
      );
    }
    return false;
  }
  if (!context.mounted) return false;
  final split = saleSplit(sale);
  final controllers = [
    for (final _ in resolved) TextEditingController(text: '0'),
  ];
  // Starts with the way it was paid.
  final choice = MoneyBackChoice(
    method: split.cash > 0
        ? 'CASH'
        : split.bank > 0
        ? 'BANK'
        : 'LOAN',
    bankName: _bankOf(sale),
  );
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) {
        var refund = 0;
        var returnedLines = 0;
        var allReturned = true;
        final newLines = <SaleEditLine>[];
        for (var i = 0; i < resolved.length; i++) {
          final r = resolved[i];
          final bought = r.item.billingQuantityMilliunits ?? 0;
          final back =
              (MoneyUtils.stringToMilliunits(controllers[i].text.trim()) ?? 0)
                  .clamp(0, bought);
          if (back > 0) returnedLines++;
          final keep = bought - back;
          if (keep > 0) {
            allReturned = false;
            newLines.add(r.toEditLine(quantityMilliunits: keep));
          }
          final oldTotal = r.item.lineTotalMinorUnits;
          final newTotal = keep == 0
              ? 0
              : MoneyUtils.tryLineTotalMinorUnits(
                      r.item.unitPriceSnapshotMinorUnits,
                      keep,
                    ) ??
                    oldTotal;
          refund += oldTotal - newTotal;
        }
        String? problem;
        if (controllers.any(quantityUnreadable)) {
          problem = quantityHelp;
        } else if (returnedLines == 0) {
          problem = null;
        } else if (allReturned) {
          problem = 'Everything is returned: void the sale instead.';
        } else if (choice.method == 'LOAN' && refund > split.loan) {
          problem =
              'Only ${formatMoney(split.loan)} is on loan. '
              'Pick another way.';
        }
        final overPaid = choice.method == 'LOAN'
            ? 0
            : refund - split.cash - split.bank;
        return KitDialog(
          title: 'Return items',
          body: [
            for (var i = 0; i < resolved.length; i++)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            resolved[i].item.productNameSnapshot,
                            softWrap: true,
                            style: TextStyle(
                              color: AppDesign.textStrong,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                          Text(
                            'bought ${resolved[i].item.quantityText}',
                            style: TextStyle(
                              color: AppDesign.textMuted,
                              fontSize: 11.5,
                              fontFamily: AppDesign.fontBody,
                            ),
                          ),
                        ],
                      ),
                    ),
                    QtyStepper(
                      fieldKey: Key('return_qty_$i'),
                      controller: controllers[i],
                      max: resolved[i].item.billingQuantityMilliunits ?? 0,
                      fieldWidth: 56,
                      onChanged: (_) => setLocal(() {}),
                    ),
                  ],
                ),
              ),
            const KitDivider(),
            SummaryRow(
              'Refund',
              MoneyUtils.formatBr(refund),
              bold: true,
              tone: SummaryTone.amber,
            ),
            const SizedBox(height: 6),
            MoneyBackPicker(
              choice: choice,
              total: refund,
              loanMinor: split.loan,
              loanFits: refund <= split.loan,
              note: overPaid > 0
                  ? 'Only ${formatMoney(split.cash + split.bank)} was paid at '
                        'the sale. The customer gets the money and still owes '
                        '${formatMoney(overPaid)} for it.'
                  : null,
              onChanged: () => setLocal(() {}),
            ),
            if (problem != null) ...[
              const SizedBox(height: 6),
              Text(
                problem,
                style: TextStyle(
                  color: AppDesign.amountAmber,
                  fontSize: 12,
                  fontFamily: AppDesign.fontBody,
                ),
              ),
            ],
          ],
          actions: [
            BusyButton(
              label: 'Cancel',
              style: BusyButtonStyle.outline,
              onPressed: () async => Navigator.of(dialogContext).pop(false),
            ),
            BusyButton(
              key: const Key('return_save'),
              label: returnedLines == 0
                  ? 'Return items'
                  : 'Return $returnedLines ${returnedLines == 1 ? 'item' : 'items'}',
              onPressed:
                  returnedLines == 0 ||
                      problem != null ||
                      !choice.ready(refund)
                  ? null
                  : () async {
                      if (!await _confirmOldDayEdit(
        dialogContext,
        sale,
        refund.abs(),
      )) {
        return;
      }
      if (!dialogContext.mounted) return;
      final edit = SaleEdit(
                              saleId: sale.id,
                              expectedRevision: sale.editCount,
                              newLines: newLines,
                              newPayments: split,
                              kind: 'RETURN',
                              refund: choice.way,
                            );
      final ok = await runAction<bool>(
                        dialogContext,
                        action: () async {
                          await deps.sales.editSale(edit, userId: deps.currentUser.id);
                          return true;
                        },
                        successTitle: 'Items returned',
                        successDetail: (_) =>
                            'Refund ${MoneyUtils.formatBr(refund)}',
                        failTitle: 'Items not returned',
        instead: (e) =>
            askForEdit(dialogContext, e, sale, edit, deps.currentUser.id),
                      );
                      if (ok == true && dialogContext.mounted) {
                        Navigator.of(dialogContext).pop(true);
                      }
                    },
            ),
          ],
        );
      },
    ),
  );
  if (saved == true) deps.onChanged?.call();
  return saved == true;
}

String? _bankOf(Sale sale) =>
    sale.payments.where((p) => p.method == 'BANK').firstOrNull?.bankName;

/// The refund window starts with the way the sale was paid.
MoneyBackChoice _wayItWasPaid(Sale sale, int refund) {
  final bank = salePaidByAfterRefunds(sale, 'BANK').clamp(0, refund);
  return MoneyBackChoice(
    method: bank == 0
        ? 'CASH'
        : bank == refund
        ? 'BANK'
        : 'BOTH',
    cashMinor: bank == 0 ? 0 : refund - bank,
    bankName: bank == 0 ? null : _bankOf(sale),
  );
}

/// An edit of a sale from an earlier day does not change the day that was
/// already closed; only the difference counts today.
Future<bool> _confirmOldDayEdit(
  BuildContext context,
  Sale sale,
  int difference, {
  bool cashChange = false,
}
) async {
  final now = DateTime.now();
  final nowDay = DateTime(now.year, now.month, now.day);
  final sold = sale.createdAt.toLocal();
  final saleDay = DateTime(sold.year, sold.month, sold.day);
  if (!saleDay.isBefore(nowDay)) return true;
  return confirmAction(
    context,
    title: 'Edit of an older sale',
    message: 'This sale is from ${formatMonthDayOf(sale.createdAt)}. '
        'That day stays as it was closed. '
        '${cashChange ? (difference == 0 ? 'The cash in the Register does not change.' : 'The cash in the Register changes by ${MoneyUtils.formatBr(difference)} today.') : 'The difference of ${MoneyUtils.formatBr(difference)} counts today.'}',
    confirmLabel: 'Save edit',
  );
}

/// Money that was repaid on a loan is asked twice before it goes back
/// (owner decision 2026-12-13).
Future<bool> _confirmLoanRefund(
  BuildContext context,
  Sale sale,
  int refund,
  RefundWay way,
) async {
  if (refund <= 0 || sale.loanMinorUnits <= 0) return true;
  final parts = way.split(refund);
  return confirmAction(
    context,
    title: 'Confirm refund',
    message:
        'Give ${moneyBackText(parts.cash, parts.bank, way.bankName)} back to '
        'the customer now and void the sale? This cannot be undone.',
    confirmLabel: 'Refund and void',
    danger: true,
  );
}

/// Void dialog. Cashier → request to the owner; owner →
/// immediate void, saying how the money goes back.
Future<bool> showVoidSaleDialog(
  BuildContext context, {
  required SaleScreensDeps deps,
  required Sale sale,
}) async {
  final reason = TextEditingController();
  final owner = deps.canVoid;
  var refund = 0;
  if (owner) {
    try {
      refund = await deps.sales.voidRefundAmount(
        sale.id,
        userId: deps.currentUser.id,
      );
    } catch (error) {
      if (context.mounted) {
        await showResult(
          context,
          ok: false,
          title: 'Can not void this sale',
          detail: friendlyError(error),
        );
      }
      return false;
    }
    if (!context.mounted) return false;
  }
  final choice = _wayItWasPaid(sale, refund);
  final stores = sale.items
      .map((i) => i.stockStoreId)
      .whereType<String>()
      .toSet();
  final split = saleSplit(sale);
  final saved = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setLocal) => KitDialog(
        title: 'Void sale',
        badge: owner
            ? null
            : const StatusChip('Owner approves', tone: StatusTone.amber),
        body: [
          Text(
            owner
                ? 'Stock returns to its store.'
                : 'Stock returns to its store. The owner approves it and '
                      'chooses how the money goes back.',
            style: TextStyle(
              color: AppDesign.textSecondary,
              fontSize: 13.5,
              fontFamily: AppDesign.fontBody,
            ),
          ),
          if (stores.isEmpty) const SizedBox.shrink(),
          const SizedBox(height: 12),
          const KitLabel('Reason (required)'),
          KitTextField(
            fieldKey: const Key('void_reason'),
            controller: reason,
            maxLines: 3,
            autofocus: true,
            onChanged: (_) => setLocal(() {}),
          ),
          const SizedBox(height: 10),
          if (owner) ...[
            SummaryRow(
              'Money back to the customer',
              formatMoney(refund),
              bold: true,
            ),
            if (refund > 0) ...[
              const SizedBox(height: 6),
              MoneyBackPicker(
                choice: choice,
                total: refund,
                note: sale.loanMinorUnits > 0
                    ? 'This is what the customer paid for this loan sale.'
                    : null,
                onChanged: () => setLocal(() {}),
              ),
            ] else if (sale.loanMinorUnits > 0)
              Text(
                'Nothing was paid. The loan of this sale is taken off.',
                style: AppDesign.body(
                  color: AppDesign.textMuted,
                  fontSize: 12.5,
                ),
              ),
          ] else ...[
            const KitLabel('Paid'),
            Text(
              _splitText(split),
              style: AppDesign.data(
                fontSize: 13,
                weight: FontWeight.w500,
                color: AppDesign.textStrong,
              ),
            ),
          ],
        ],
        actions: [
          BusyButton(
            label: 'Cancel',
            style: BusyButtonStyle.outline,
            onPressed: () async => Navigator.of(dialogContext).pop(false),
          ),
          BusyButton(
            key: const Key('void_send'),
            label: owner ? 'Void sale' : 'Send to owner',
            style: BusyButtonStyle.danger,
            onPressed:
                reason.text.trim().isEmpty ||
                    (refund > 0 && !choice.ready(refund))
                ? null
                : () async {
                    final text = reason.text.trim();
                    if (owner) {
                      try {
                        if (!await _confirmLoanRefund(
                          dialogContext,
                          sale,
                          refund,
                          choice.way,
                        )) {
                          return;
                        }
                        await deps.sales.voidSale(
                          sale.id,
                          deps.currentUser.id,
                          text,
                          refund: refund > 0 ? choice.way : null,
                        );
                        if (!dialogContext.mounted) return;
                        await showResult(
                          dialogContext,
                          ok: true,
                          title: 'Sale voided',
                          detail: sale.receiptNumber,
                        );
                        if (dialogContext.mounted) {
                          Navigator.of(dialogContext).pop(true);
                        }
                      } catch (error) {
                        if (dialogContext.mounted) {
                          await showResult(
                            dialogContext,
                            ok: false,
                            title: 'Sale not voided',
                            detail: friendlyError(error),
                          );
                        }
                      }
                      return;
                    }
                    final ok = await runAction<bool>(
                      dialogContext,
                      action: () async {
                        await deps.sales.requestVoid(
                          sale.id,
                          deps.currentUser.id,
                          text,
                        );
                        return true;
                      },
                      successTitle: 'Void sent to owner',
                      successDetail: (_) => sale.receiptNumber,
                      failTitle: 'Void not sent',
                    );
                    if (ok == true && dialogContext.mounted) {
                      Navigator.of(dialogContext).pop(true);
                    }
                  },
          ),
        ],
      ),
    ),
  );
  if (saved == true) deps.onChanged?.call();
  return saved == true;
}

/// Owner approves a pending void request and says how the money goes back.
Future<bool> approveSaleVoid(
  BuildContext context, {
  required SaleScreensDeps deps,
  required String requestId,
  required String receiptNumber,
  Sale? sale,
}) async {
  try {
    final refund = await deps.sales.voidRefundAmount(
      requestId,
      userId: deps.currentUser.id,
    );
    if (!context.mounted) return false;
    RefundWay? way;
    if (refund > 0) {
      way = await askMoneyBack(
        context,
        title: 'Approve void',
        message: '$receiptNumber is voided and its money goes back.',
        total: refund,
        confirmLabel: 'Void and refund',
        start: sale == null ? null : _wayItWasPaid(sale, refund),
      );
      if (way == null || !context.mounted) return false;
    }
    await deps.sales.approveVoidRequest(
      requestId,
      deps.currentUser.id,
      refund: way,
    );
    if (!context.mounted) return false;
    await showResult(
      context,
      ok: true,
      title: 'Sale voided',
      detail: receiptNumber,
    );
    deps.onChanged?.call();
    return true;
  } catch (error) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Void not approved',
        detail: friendlyError(error),
      );
    }
    return false;
  }
}
