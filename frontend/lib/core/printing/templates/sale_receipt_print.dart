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
  });

  factory SaleReceiptModel.fromSale(Sale sale, {int? creditBalanceMinorUnits}) {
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
      customerName: sale.customerName,
      lines: lines,
      total: MoneyUtils.formatBr(sale.totalMinorUnits),
      amountPaid: MoneyUtils.formatBr(sale.amountPaidMinorUnits),
      change: MoneyUtils.formatBr(sale.changeMinorUnits),
      tenders: tenders,
      creditBalance: hasLoan && creditBalanceMinorUnits != null
          ? MoneyUtils.formatBr(creditBalanceMinorUnits)
          : null,
    );
  }
}

Future<pw.Document> buildSaleReceiptPrint({
  required SaleReceiptModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  final totals = <MapEntry<String, String>>[
    MapEntry('Total', model.total),
    for (final entry in model.tenders.entries) MapEntry(entry.key, entry.value),
    MapEntry('Paid', model.amountPaid),
    MapEntry('Change', model.change),
    if (model.creditBalance != null)
      MapEntry('Credit balance', model.creditBalance!),
  ];
  return buildPrintDocument(
    title: 'Sale receipt ${model.receiptNumber}',
    header: header,
    meta: [
      MapEntry('Date', formatPrintDateTime(model.date)),
      MapEntry('Customer', (model.customerName ?? '').trim().isEmpty
          ? 'Walk-in customer'
          : model.customerName!.trim()),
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
      PrintSection(totals: totals),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
