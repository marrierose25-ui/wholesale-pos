import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;
import 'package:pos_core/pos_core.dart';

import '../print_document.dart';
import '../print_format.dart';

/// One printed bulk-order line. Final price only: no list price, no discount,
/// no cost and no take ticks.
class BulkOrderPrintLine {
  final String qty;
  final String item;
  final String unitPrice;
  final String total;

  const BulkOrderPrintLine({
    required this.qty,
    required this.item,
    required this.unitPrice,
    required this.total,
  });
}

/// Everything the bulk-order document prints, already priced and formatted.
/// Deliberately has no list-price, discount or cost fields.
class BulkOrderPrintModel {
  final String number;
  final DateTime date;
  final String customer;
  final String? customerPhone;
  final String? customerNumber;
  final List<BulkOrderPrintLine> lines;
  final String itemsTotal;
  final String workersPrice;
  final String grandTotal;
  final String paid;
  final String balance;

  const BulkOrderPrintModel({
    required this.number,
    required this.date,
    required this.customer,
    this.customerPhone,
    this.customerNumber,
    required this.lines,
    required this.itemsTotal,
    required this.workersPrice,
    required this.grandTotal,
    required this.paid,
    required this.balance,
  });

  factory BulkOrderPrintModel.fromOrder(
    BulkOrder order, {
    String? customerPhone,
    String? customerNumber,
    int? remainingMinor,
  }) {
    final lines = <BulkOrderPrintLine>[];
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final active = BulkOrderMath.activeQty(line);
      if (active <= 0) continue;
      final qty = line.unitLabel == null
          ? formatQtyMilli(active)
          : '${formatQtyMilli(active)} ${line.unitLabel}';
      lines.add(
        BulkOrderPrintLine(
          qty: qty,
          item: line.productNameSnapshot,
          unitPrice: MoneyUtils.formatBr(line.unitPriceMinorUnits),
          total: MoneyUtils.formatBr(BulkOrderMath.lineItemsTotal(line)),
        ),
      );
    }
    return BulkOrderPrintModel(
      number: order.numberLabel,
      date: order.createdAt,
      customer: order.customerName ?? 'Walk-in customer',
      customerPhone: customerPhone,
      customerNumber: customerNumber,
      lines: lines,
      itemsTotal: MoneyUtils.formatBr(order.itemsTotal),
      workersPrice: MoneyUtils.formatBr(order.workersTotal),
      grandTotal: MoneyUtils.formatBr(order.grandTotal),
      paid: MoneyUtils.formatBr(order.itemsPaid + order.workersPaid),
      balance: MoneyUtils.formatBr(remainingMinor ?? order.balance),
    );
  }
}

Future<pw.Document> buildBulkOrderPrint({
  required BulkOrderPrintModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  final customerBits = [
    if ((model.customerNumber ?? '').trim().isNotEmpty)
      model.customerNumber!.trim(),
    if ((model.customerPhone ?? '').trim().isNotEmpty)
      model.customerPhone!.trim(),
  ].join(' · ');
  return buildPrintDocument(
    title: 'Bulk order',
    documentNumber: model.number,
    header: header,
    meta: [MapEntry('Date', formatPrintDate(model.date))],
    parties: [
      PrintParty('Customer', model.customer),
      if (customerBits.isNotEmpty) PrintParty('Number / phone', customerBits),
    ],
    sections: [
      PrintSection(
        table: PrintTableData(
          headers: const ['Qty', 'Item', 'Unit price', 'Total', 'Taken'],
          rightAligned: const {2, 3},
          rows: [
            for (final line in model.lines)
              [line.qty, line.item, line.unitPrice, line.total, '[  ]'],
          ],
        ),
      ),
      PrintSection(
        totals: [
          MapEntry('Items total', model.itemsTotal),
          MapEntry("Workers' price", model.workersPrice),
          MapEntry('GRAND TOTAL', model.grandTotal),
          MapEntry('Paid', model.paid),
          MapEntry('Balance', model.balance),
        ],
        boldTotals: const {'GRAND TOTAL'},
        signatures: const ['Prepared by', 'Checked by (owner)', 'Received by'],
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
