import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;
import 'package:pos_core/pos_core.dart';

import '../print_document.dart';
import '../print_format.dart';

/// One printed faktur line. Final price only: no list price, no discount,
/// no cost and no take ticks.
class BulkOrderPrintLine {
  final String qty;
  final String item;

  /// Paid for but not collected yet; empty when nothing waits.
  final String left;
  final String unitPrice;
  final String total;

  const BulkOrderPrintLine({
    required this.qty,
    required this.item,
    this.left = '',
    required this.unitPrice,
    required this.total,
  });
}

/// Everything the faktur document prints, already priced and formatted.
/// Deliberately excludes list prices, discounts and costs.
class BulkOrderPrintModel {
  final String number;
  final DateTime date;
  final String customer;
  final String? customerPhone;
  final String? customerNumber;
  final List<BulkOrderPrintLine> lines;
  final String workersPrice;
  final int frontBalance;
  final String grandTotal;
  final String paid;
  final bool showPaid;
  final String remaining;

  const BulkOrderPrintModel({
    required this.number,
    required this.date,
    required this.customer,
    this.customerPhone,
    this.customerNumber,
    required this.lines,
    required this.workersPrice,
    this.frontBalance = 0,
    required this.grandTotal,
    required this.paid,
    this.showPaid = true,
    required this.remaining,
  });

  /// The ቀሪ እቃ column prints only when some of the goods still wait.
  bool get showLeft => lines.any((line) => line.left.isNotEmpty);

  List<String> get headers => [
    'No.',
    'Item',
    if (showLeft) 'ቀሪ እቃ',
    'Qty',
    'Unit price',
    'Total',
  ];

  /// Items table, one cell per header. Public for the same reason as [totals].
  List<List<String>> get rows => [
    for (final (i, line) in lines.indexed)
      [
        '${i + 1}',
        line.item,
        if (showLeft) line.left,
        line.qty,
        line.unitPrice,
        line.total,
      ],
  ];

  /// Totals block printed under the items table. Kept public so the print
  /// test can assert the exact labels (including የፊት ቀሪ).
  List<MapEntry<String, String>> get totals => [
    MapEntry("Workers' price", workersPrice),
    MapEntry('የፊት ቀሪ', MoneyUtils.formatBr(frontBalance)),
    MapEntry('Total (Br)', grandTotal),
    if (showPaid) MapEntry('Paid', paid),
    MapEntry('Remaining', remaining),
  ];

  factory BulkOrderPrintModel.fromOrder(
    BulkOrder order, {
    String? customerPhone,
    String? customerNumber,
  }) {
    final lines = <BulkOrderPrintLine>[];
    for (final line in order.lines) {
      if (line.isDeleted) continue;
      final active = BulkOrderMath.activeQty(line);
      if (active <= 0) continue;
      final qty = line.unitLabel == null
          ? formatQtyMilli(active)
          : '${formatQtyMilli(active)} ${line.unitLabel}';
      final left = BulkOrderMath.leftForPickup(line, order.takes);
      lines.add(
        BulkOrderPrintLine(
          qty: qty,
          item: line.productNameSnapshot,
          left: left > 0 ? formatQtyMilli(left) : '',
          unitPrice: MoneyUtils.formatBr(line.unitPriceMinorUnits),
          total: MoneyUtils.formatBr(BulkOrderMath.lineItemsTotal(line)),
        ),
      );
    }
    final totals = order.totals;
    return BulkOrderPrintModel(
      number: order.numberLabel,
      date: order.createdAt,
      customer: order.customerName ?? 'Berari',
      customerPhone: customerPhone,
      customerNumber: customerNumber,
      lines: lines,
      workersPrice: MoneyUtils.formatBr(order.workersTotal),
      frontBalance: totals.frontTotal,
      grandTotal: MoneyUtils.formatBr(totals.grandTotal),
      paid: MoneyUtils.formatBr(totals.paid),
      showPaid: totals.paid > 0,
      remaining: MoneyUtils.formatBr(totals.balance),
    );
  }
}

Future<pw.Document> buildBulkOrderPrint({
  required BulkOrderPrintModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: 'FAKTUR',

    header: header,
    meta: [MapEntry('Date', formatPrintDateTime(model.date))],
    parties: [
      PrintParty('Customer', model.customer),
      if ((model.customerPhone ?? '').trim().isNotEmpty)
        PrintParty('Phone', model.customerPhone!.trim()),
    ],
    sections: [
      PrintSection(
        table: PrintTableData(
          headers: model.headers,
          rightAligned: {
            for (var i = 2; i < model.headers.length; i++) i,
          },
          rows: model.rows,
        ),
      ),
      PrintSection(
        totals: model.totals,
        boldTotals: const {'Total (Br)', 'Remaining'},
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
