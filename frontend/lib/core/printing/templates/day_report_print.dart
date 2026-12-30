import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';

import '../print_document.dart';

/// One day's register report: the Sales box, the Drawer
/// box, Credits, Debits (voided rows marked VOIDED), Top items and Voids and
/// edits. Built from the register day figures plus that day's sales and cash
/// movements.
class DayReportModel {
  final DateTime day;
  final RegisterDay register;
  final List<Sale> sales;
  final List<CashMovement> movements;
  final List<Sale> voidedSales;
  final List<SaleRevision> revisions;

  const DayReportModel({
    required this.day,
    required this.register,
    required this.sales,
    required this.movements,
    this.voidedSales = const [],
    this.revisions = const [],
  });
}

String _qtyText(int milli) => MoneyUtils.milliunitsToString(milli);

Future<pw.Document> buildDayReportPrint({
  required DayReportModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  final r = model.register;
  final salesTotal = model.sales.fold<int>(0, (s, x) => s + x.totalMinorUnits);
  int paidBy(String method) => model.sales.fold<int>(
    0,
    (s, x) =>
        s +
        (x.payments.isEmpty
            ? (x.paymentMethod == method ? x.totalMinorUnits : 0)
            : x.payments
                  .where((p) => p.method == method)
                  .fold<int>(0, (a, p) => a + p.amountMinorUnits)),
  );
  final refundsCash = r.voidRefundsCash + r.cashRefunds;
  final cashIn = r.sumIn;
  final cashOut = r.sumOut;

  final credits = [
    for (final m in model.movements)
      if (m.isDeposit && !m.isVoidApproved) m,
  ];
  final debits = [
    for (final m in model.movements)
      if (!m.isDeposit) m,
  ];

  // Top items by revenue across the day's completed sales.
  final byItem = <String, List<int>>{};
  for (final sale in model.sales) {
    for (final item in sale.items) {
      final agg = byItem.putIfAbsent(
        item.productNameSnapshot,
        () => [0, 0],
      );
      agg[0] += item.billingQuantityMilliunits ?? 0;
      agg[1] += item.lineTotalMinorUnits;
    }
  }
  final topItems = byItem.entries.toList()
    ..sort((a, b) => b.value[1].compareTo(a.value[1]));

  final voidRows = <List<String>>[
    for (final sale in model.voidedSales)
      [
        sale.receiptNumber,
        MoneyUtils.formatBr(sale.totalMinorUnits),
        'VOIDED',
      ],
  ];
  final editRows = <List<String>>[
    for (final rev in model.revisions)
      [
        rev.saleId.length > 8 ? rev.saleId.substring(0, 8) : rev.saleId,
        rev.kind,
        rev.editedByName ?? rev.editedBy,
        rev.note ?? '',
      ],
  ];

  return buildPrintDocument(
    title: 'Day report',
    documentNumber: formatPrintDate(model.day),
    header: header,
    meta: [MapEntry('Day', formatPrintDate(model.day))],
    sections: [
      PrintSection(
        heading: 'Sales',
        totals: [
          MapEntry('Sales count', '${r.salesCount}'),
          MapEntry('Total sales', MoneyUtils.formatBr(salesTotal)),
          MapEntry('Cash', MoneyUtils.formatBr(paidBy('CASH'))),
          MapEntry('Bank', MoneyUtils.formatBr(paidBy('BANK'))),
          MapEntry('Loan', MoneyUtils.formatBr(paidBy('LOAN'))),
        ],
        boldTotals: const {'Total sales'},
      ),
      PrintSection(
        heading: 'Drawer',
        totals: [
          MapEntry('Start', MoneyUtils.formatBr(r.drawerStart)),
          MapEntry('Cash in', MoneyUtils.formatBr(cashIn)),
          if (r.salesmanCash > 0)
            MapEntry(
              'Salesman cash (in Cash in)',
              MoneyUtils.formatBr(r.salesmanCash),
            ),
          MapEntry('Cash out', MoneyUtils.formatBr(cashOut)),
          if (r.salesmanCash < 0)
            MapEntry(
              'Salesman cash given back (in Cash out)',
              MoneyUtils.formatBr(-r.salesmanCash),
            ),
          if (refundsCash != 0)
            MapEntry(
              'Refunds in cash (in Cash out)',
              MoneyUtils.formatBr(refundsCash),
            ),
          if (r.bankRefunds != 0)
            MapEntry(
              'Refunds by bank (not in the drawer)',
              MoneyUtils.formatBr(r.bankRefunds),
            ),
          MapEntry('End', MoneyUtils.formatBr(r.drawerEnd)),
          MapEntry(
            'Check',
            'Start ${MoneyUtils.formatBr(r.drawerStart)} + '
                'In ${MoneyUtils.formatBr(r.sumIn)} − '
                'Out ${MoneyUtils.formatBr(r.sumOut)} = '
                '${MoneyUtils.formatBr(r.drawerEnd)}'
                '${r.reconciles ? '' : ' (does not match)'}',
          ),
        ],
        boldTotals: const {'End'},
      ),
      PrintSection(
        heading: 'Cash in',
        table: PrintTableData(
          headers: const ['Time', 'By', 'Reason', 'Amount'],
          rightAligned: const {3},
          rows: [
            for (final m in credits)
              [
                formatPrintDateTime(m.createdAt),
                m.userName ?? '',
                m.reason,
                MoneyUtils.formatBr(m.amountMinorUnits),
              ],
          ],
        ),
      ),
      PrintSection(
        heading: 'Cash out',
        table: PrintTableData(
          headers: const ['Time', 'By', 'Reason', 'Amount'],
          rightAligned: const {3},
          rows: [
            for (final m in debits)
              [
                formatPrintDateTime(m.createdAt),
                m.userName ?? '',
                m.isVoidApproved ? '${m.reason}  VOIDED' : m.reason,
                MoneyUtils.formatBr(m.amountMinorUnits),
              ],
          ],
        ),
      ),
      PrintSection(
        heading: 'Top items',
        table: PrintTableData(
          headers: const ['Item', 'Qty', 'Amount'],
          rightAligned: const {1, 2},
          rows: [
            for (final entry in topItems.take(10))
              [
                entry.key,
                _qtyText(entry.value[0]),
                MoneyUtils.formatBr(entry.value[1]),
              ],
          ],
        ),
      ),
      PrintSection(
        heading: 'Voids and edits',
        table: PrintTableData(
          headers: const ['Receipt', 'Amount', 'Status'],
          rightAligned: const {1},
          rows: voidRows,
        ),
        text: editRows.isEmpty
            ? null
            : editRows
                  .map((e) => '${e[0]} · ${e[1]} · ${e[2]}${e[3].isEmpty ? '' : ' · ${e[3]}'}')
                  .join('\n'),
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}

/// Loads one Addis day from the repositories and builds its day report.
Future<pw.Document> loadAndBuildDayReport({
  required ShiftRepository shifts,
  required SaleRepository sales,
  required String userId,
  required DateTime day,
  PrintHeader? header,
  DateTime? generatedAt,
}) async {
  final start = DateTime(day.year, day.month, day.day);
  final range = DateRange(
    start: start,
    end: start.add(const Duration(days: 1)),
  );
  final register = await shifts.getRegisterDay(start, userId: userId);
  var completed = const <Sale>[];
  var voided = const <Sale>[];
  try {
    completed = await sales.getSales(
      userId: userId,
      period: range,
      status: 'COMPLETED',
    );
  } catch (_) {
    completed = const [];
  }
  try {
    final all = await sales.getSales(userId: userId, period: range);
    voided = [
      for (final s in all)
        if (s.status == 'VOIDED') s,
    ];
  } catch (_) {
    voided = const [];
  }
  var movements = const <CashMovement>[];
  try {
    movements = await shifts.getCashMovements(userId: userId, period: range);
  } catch (_) {
    movements = const [];
  }
  return buildDayReportPrint(
    model: DayReportModel(
      day: start,
      register: register,
      sales: completed,
      movements: movements,
      voidedSales: voided,
    ),
    header: header,
    generatedAt: generatedAt,
  );
}
