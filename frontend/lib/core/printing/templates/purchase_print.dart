import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;
import 'package:pos_core/inventory.dart';

import '../print_document.dart';
import '../print_format.dart';

class PurchasePrintLine {
  final String item;
  final String qty;
  final String unitCost;
  final String total;

  const PurchasePrintLine({
    required this.item,
    required this.qty,
    required this.unitCost,
    required this.total,
  });
}

class PurchasePrintModel {
  final String number;
  final DateTime date;
  final String? supplier;
  final String? storeName;
  final List<PurchasePrintLine> lines;
  final String total;

  const PurchasePrintModel({
    required this.number,
    required this.date,
    this.supplier,
    this.storeName,
    required this.lines,
    required this.total,
  });

  factory PurchasePrintModel.fromDirectPurchase(
    DirectPurchase purchase, {
    String? storeName,
  }) {
    final lines = [
      for (final line in purchase.lines)
        PurchasePrintLine(
          item: line.productName,
          qty: '${formatQtyMilli(line.quantityMilliunits)} ${line.unit}',
          unitCost: MoneyUtils.formatBr(line.unitCostMinorUnits),
          total: MoneyUtils.formatBr(line.lineTotalMinorUnits),
        ),
    ];
    return PurchasePrintModel(
      number: purchase.id.length > 8
          ? purchase.id.substring(0, 8).toUpperCase()
          : purchase.id.toUpperCase(),
      date: purchase.purchasedAt,
      storeName: storeName,
      lines: lines,
      total: MoneyUtils.formatBr(purchase.totalMinorUnits),
    );
  }

  factory PurchasePrintModel.fromReceipt(
    PurchaseReceipt receipt, {
    required Map<String, String> productNames,
    String? supplier,
    String? storeName,
  }) {
    var total = 0;
    final lines = <PurchasePrintLine>[];
    for (final line in receipt.lines) {
      final lineTotal = ((line.quantityMilliunits * line.unitCostMinorUnits + 500) ~/ 1000).toInt();
      total += lineTotal;
      lines.add(
        PurchasePrintLine(
          item: productNames[line.productId] ?? line.productId,
          qty: formatQtyMilli(line.quantityMilliunits),
          unitCost: MoneyUtils.formatBr(line.unitCostMinorUnits),
          total: MoneyUtils.formatBr(lineTotal),
        ),
      );
    }
    return PurchasePrintModel(
      number: receipt.id.length > 8
          ? receipt.id.substring(0, 8).toUpperCase()
          : receipt.id.toUpperCase(),
      date: receipt.receivedAt,
      supplier: supplier,
      storeName: storeName,
      lines: lines,
      total: MoneyUtils.formatBr(total),
    );
  }
}

Future<pw.Document> buildPurchasePrint({
  required PurchasePrintModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: 'Purchase',
    documentNumber: 'DP-${model.number}',
    header: header,
    meta: [MapEntry('Date', formatPrintDate(model.date))],
    parties: [
      if ((model.supplier ?? '').trim().isNotEmpty)
        PrintParty('Supplier', model.supplier!.trim()),
      if ((model.storeName ?? '').trim().isNotEmpty)
        PrintParty('Store', model.storeName!.trim()),
    ],
    sections: [
      PrintSection(
        table: PrintTableData(
          headers: const ['Item', 'Qty', 'Unit cost', 'Total'],
          rightAligned: const {2, 3},
          rows: [
            for (final line in model.lines)
              [line.item, line.qty, line.unitCost, line.total],
          ],
        ),
        totals: [MapEntry('TOTAL', model.total)],
        boldTotals: const {'TOTAL'},
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
