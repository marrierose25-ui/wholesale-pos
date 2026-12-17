import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;
import 'package:pos_core/pos_core.dart';

import '../print_document.dart';

class ShiftCloseModel {
  final String? cashierName;
  final DateTime openedAt;
  final DateTime? closedAt;
  final String opening;
  final String cashTakings;
  final String bankTakings;
  final String deposits;
  final String withdrawals;
  final String refunds;
  final String expected;
  final String? counted;
  final String? difference;

  const ShiftCloseModel({
    this.cashierName,
    required this.openedAt,
    this.closedAt,
    required this.opening,
    required this.cashTakings,
    required this.bankTakings,
    required this.deposits,
    required this.withdrawals,
    required this.refunds,
    required this.expected,
    this.counted,
    this.difference,
  });

  factory ShiftCloseModel.fromShift(Shift shift, Map<String, int> summary) {
    final opening = shift.openingCashMinorUnits;
    final cashTakings = summary['cash_sales'] ?? 0;
    final deposits = summary['deposits'] ?? 0;
    final withdrawals = summary['withdrawals'] ?? 0;
    final refunds = summary['cash_refunds'] ?? 0;
    final expected =
        summary['expected_cash'] ??
        shift.expectedCashMinorUnits ??
        (opening + cashTakings + deposits - withdrawals - refunds);
    final counted = shift.closingCashMinorUnits;
    return ShiftCloseModel(
      cashierName: shift.cashierName,
      openedAt: shift.openedAt,
      closedAt: shift.closedAt,
      opening: MoneyUtils.formatBr(opening),
      cashTakings: MoneyUtils.formatBr(cashTakings),
      bankTakings: MoneyUtils.formatBr(summary['bank_sales'] ?? 0),
      deposits: MoneyUtils.formatBr(deposits),
      withdrawals: MoneyUtils.formatBr(withdrawals),
      refunds: MoneyUtils.formatBr(refunds),
      expected: MoneyUtils.formatBr(expected),
      counted: counted == null ? null : MoneyUtils.formatBr(counted),
      difference: counted == null
          ? null
          : MoneyUtils.formatBr(counted - expected),
    );
  }
}

Future<pw.Document> buildShiftClosePrint({
  required ShiftCloseModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: 'Register close summary',
    header: header,
    meta: [
      MapEntry('Opened', formatPrintDateTime(model.openedAt)),
      if (model.closedAt != null)
        MapEntry('Closed', formatPrintDateTime(model.closedAt!)),
      if ((model.cashierName ?? '').trim().isNotEmpty)
        MapEntry('Cashier', model.cashierName!.trim()),
    ],
    sections: [
      PrintSection(
        totals: [
          MapEntry('Opening cash', model.opening),
          MapEntry('Cash takings', model.cashTakings),
          MapEntry('Bank takings', model.bankTakings),
          MapEntry('Deposits', model.deposits),
          MapEntry('Withdrawals', model.withdrawals),
          MapEntry('Cash refunds', model.refunds),
          MapEntry('Expected cash', model.expected),
          MapEntry('Counted cash', model.counted ?? '—'),
          MapEntry('Difference', model.difference ?? '—'),
        ],
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
