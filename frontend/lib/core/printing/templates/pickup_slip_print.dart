import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart';

import '../print_document.dart';
import '../print_format.dart';

class PickupSlipLine {
  final String item;
  final String qty;

  const PickupSlipLine({required this.item, required this.qty});
}

/// ቀሪ እቃ slip: what was collected this time and what is still waiting.
/// It never names the person who recorded the pickup.
class PickupSlipModel {
  final String receiptNumber;
  final String customerName;
  final DateTime date;
  final List<PickupSlipLine> collected;
  final List<PickupSlipLine> waiting;

  const PickupSlipModel({
    required this.receiptNumber,
    required this.customerName,
    required this.date,
    required this.collected,
    required this.waiting,
  });

  factory PickupSlipModel.fromOrder(
    WaitingPickupOrder order, {
    Map<String, int> collectedMilliunits = const {},
    Map<String, String>? itemNames,
  }) {
    final names = <String, String>{
      for (final line in order.lines) line.saleItemId: line.productName,
      ...?itemNames,
    };
    final collected = <PickupSlipLine>[];
    for (final entry in collectedMilliunits.entries) {
      if (entry.value <= 0) continue;
      collected.add(
        PickupSlipLine(
          item: names[entry.key] ?? entry.key,
          qty: [
            for (final l in order.lines)
              if (l.saleItemId == entry.key) l.qtyText(entry.value),
          ].firstOrNull ?? formatQtyMilli(entry.value),
        ),
      );
    }
    final waiting = <PickupSlipLine>[];
    for (final line in order.lines) {
      if (line.waitingMilliunits <= 0) continue;
      waiting.add(
        PickupSlipLine(
          item: line.productName,
          qty: line.qtyText(line.waitingMilliunits),
        ),
      );
    }
    return PickupSlipModel(
      receiptNumber: order.receiptNumber,
      customerName: order.customerName,
      date: order.saleDate,
      collected: collected,
      waiting: waiting,
    );
  }
}

Future<pw.Document> buildPickupSlipPrint({
  required PickupSlipModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: 'ቀሪ እቃ slip',
    documentNumber: model.receiptNumber,
    header: header,
    pageFormat: PdfPageFormat.a5,
    meta: [MapEntry('Date', formatPrintDate(model.date))],
    parties: [PrintParty('Customer', model.customerName)],
    sections: [
      PrintSection(
        heading: 'Collected this time',
        table: PrintTableData(
          headers: const ['Item', 'Qty'],
          rightAligned: const {1},
          rows: [
            for (final line in model.collected) [line.item, line.qty],
          ],
        ),
      ),
      PrintSection(
        heading: 'Still waiting',
        table: PrintTableData(
          headers: const ['Item', 'Qty'],
          rightAligned: const {1},
          rows: [
            for (final line in model.waiting) [line.item, line.qty],
          ],
        ),
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
