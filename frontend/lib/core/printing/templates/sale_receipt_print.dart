import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;
import 'package:pos_core/pos_core.dart';

import '../print_document.dart';

class SaleReceiptLineModel {
  final String item;
  final String qty;
  final String unitPrice;
  final String total;

  const SaleReceiptLineModel({
    required this.item,
    required this.qty,
    required this.unitPrice,
    required this.total,
  });
}

class SaleReceiptModel {
  final String receiptNumber;
  final DateTime date;
  final String? customerName;
  final List<SaleReceiptLineModel> lines;
  final String total;
  final String amountPaid;
  final String change;
  final Map<String, String> tenders;
  final String? creditBalance;

  /// R3 print: "Edited {date}" under the number for an edited sale.
  final DateTime? editedAt;

  /// Collect-later reminder lines ("chew 30 kuntal waits at megazen").
  final List<String> collectLater;

  const SaleReceiptModel({
    required this.receiptNumber,
    required this.date,
    this.customerName,
    required this.lines,
    required this.total,
    required this.amountPaid,
    required this.change,
    required this.tenders,
    this.creditBalance,
    this.editedAt,
    this.collectLater = const [],
  });

  factory SaleReceiptModel.fromSale(
    Sale sale, {
    int? creditBalanceMinorUnits,
    List<String> collectLater = const [],
    DateTime? editedAt,
    String? customerName,
  }) {
    final lines = [
      for (final item in sale.items)
        SaleReceiptLineModel(
          item: item.productNameSnapshot,
          qty: item.quantityText,
          unitPrice: MoneyUtils.formatBr(item.unitPriceSnapshotMinorUnits),
          total: MoneyUtils.formatBr(item.lineTotalMinorUnits),
        ),
    ];
    final tenders = <String, String>{};
    if (sale.payments.isNotEmpty) {
      final sums = <String, int>{};
      for (final payment in sale.payments) {
        sums[payment.method] =
            (sums[payment.method] ?? 0) + payment.amountMinorUnits;
      }
      tenders.addAll(
        sums.map((k, v) => MapEntry(k, MoneyUtils.formatBr(v))),
      );
    } else if (sale.paymentMethod != 'MIXED') {
      tenders[sale.paymentMethod] = MoneyUtils.formatBr(sale.totalMinorUnits);
    }
    final hasLoan =
        sale.paymentMethod == 'LOAN' ||
        sale.payments.any((p) => p.method == 'LOAN') ||
        (creditBalanceMinorUnits ?? 0) > 0;
    return SaleReceiptModel(
      receiptNumber: sale.receiptNumber,
      date: sale.createdAt,
      customerName: customerName ?? sale.customerName,
      lines: lines,
      total: MoneyUtils.formatBr(sale.totalMinorUnits),
      amountPaid: MoneyUtils.formatBr(sale.amountPaidMinorUnits),
      change: MoneyUtils.formatBr(sale.changeMinorUnits),
      tenders: tenders,
      creditBalance: hasLoan && creditBalanceMinorUnits != null
          ? MoneyUtils.formatBr(creditBalanceMinorUnits)
          : null,
      editedAt: editedAt ?? sale.editedAt,
      collectLater: collectLater,
    );
  }
}

Future<pw.Document> buildSaleReceiptPrint({
  required SaleReceiptModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  final customer = (model.customerName ?? '').trim();
  final totals = <MapEntry<String, String>>[
    MapEntry('TOTAL', model.total),
    if (model.tenders.containsKey('CASH'))
      MapEntry('Paid cash', model.tenders['CASH']!),
    if (model.tenders.containsKey('BANK'))
      MapEntry('Paid bank', model.tenders['BANK']!),
    if (model.tenders.containsKey('LOAN'))
      MapEntry('Left on credit', model.tenders['LOAN']!),
    if (model.change.isNotEmpty &&
        model.change != MoneyUtils.formatBr(0) &&
        model.change != '0.00')
      MapEntry('Change', model.change),
    if (model.creditBalance != null)
      MapEntry('Credit balance after sale', model.creditBalance!),
  ];
  return buildPrintDocument(
    title: 'Sales receipt',
    documentNumber: model.receiptNumber,
    header: header,
    meta: [
      MapEntry('Date', formatPrintDateTime(model.date)),
      if (model.editedAt != null)
        MapEntry('Edited', formatPrintDateTime(model.editedAt!)),
    ],
    parties: [
      PrintParty(
        'Customer',
        customer.isEmpty ? 'Berari' : customer,
      ),
    ],
    sections: [
      PrintSection(
        table: PrintTableData(
          headers: const ['Item', 'Qty', 'Unit price', 'Total'],
          rightAligned: const {2, 3},
          rows: [
            for (final line in model.lines)
              [line.item, line.qty, line.unitPrice, line.total],
          ],
        ),
      ),
      PrintSection(totals: totals, boldTotals: const {'TOTAL'}),
      if (model.collectLater.isNotEmpty)
        PrintSection(
          heading: 'Still to collect',
          dashedText: model.collectLater.join('\n'),
        ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
