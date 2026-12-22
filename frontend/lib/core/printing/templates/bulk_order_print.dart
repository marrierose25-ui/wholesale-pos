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
  final String unitPrice;
  final String total;

  const BulkOrderPrintLine({
    required this.qty,
    required this.item,
    required this.unitPrice,
    required this.total,
  });
}

/// Everything the faktur document prints, already priced and formatted.
/// Deliberately has no list-price, discount or cost fields. Round 5 C12:
/// carries the M7 statement figures (previous balance, grand, paid split by
/// method, remaining).
class BulkOrderPrintModel {
  final String number;
  final DateTime date;
  final String customer;
  final String? customerPhone;
  final String? customerNumber;
  final List<BulkOrderPrintLine> lines;
  final String itemsTotal;
  final String workersPrice;
  final int previousBalance;
  final String previousLabels;
  final String grandTotal;
  final String paid;
  final String paidCaption;
  final String remaining;

  const BulkOrderPrintModel({
    required this.number,
    required this.date,
    required this.customer,
    this.customerPhone,
    this.customerNumber,
    required this.lines,
    required this.itemsTotal,
    required this.workersPrice,
    this.previousBalance = 0,
    this.previousLabels = '',
    required this.grandTotal,
    required this.paid,
    this.paidCaption = '',
    required this.remaining,
  });

  /// Items table: No. | Item | Qty | Unit price | Total. Public for the same
  /// reason as [totals].
  List<List<String>> get rows => [
    for (final (i, line) in lines.indexed)
      ['${i + 1}', line.item, line.qty, line.unitPrice, line.total],
  ];

  /// Totals block printed under the items table. Kept public so the print
  /// test can assert the exact labels (including Previous balance).
  List<MapEntry<String, String>> get totals => [
    MapEntry('Items total', itemsTotal),
    MapEntry("Workers' price", workersPrice),
    if (previousBalance > 0)
      MapEntry(
        'Previous balance${previousLabels.isEmpty ? '' : ' ($previousLabels)'}',
        MoneyUtils.formatBr(previousBalance),
      ),
    MapEntry('Grand total (Br)', grandTotal),
    MapEntry(paidCaption.isEmpty ? 'Paid' : paidCaption, paid),
    MapEntry('Remaining', remaining),
  ];

  /// Cash / bank split of [statement.paid] (own payments + payments on older
  /// fakturs made at or after this faktur's creation).
  static ({int cash, int bank}) paidByMethod(
    BulkOrder order,
    List<BulkOrder> customerOrders,
  ) {
    var cash = 0;
    var bank = 0;
    void addPayment(BulkOrderPayment p) {
      final sign = p.isPayment ? 1 : -1;
      if (p.isCash) {
        cash += sign * p.amountMinorUnits;
      } else {
        bank += sign * p.amountMinorUnits;
      }
    }

    for (final p in order.payments) {
      addPayment(p);
    }
    final older = customerOrders.where((o) =>
        !o.isCancelled &&
        o.id != order.id &&
        o.customerId == order.customerId &&
        (o.createdAt.isBefore(order.createdAt) ||
            (o.createdAt == order.createdAt &&
                o.id.compareTo(order.id) < 0)));
    for (final o in older) {
      for (final p in o.payments) {
        if (!p.createdAt.isBefore(order.createdAt)) addPayment(p);
      }
    }
    return (cash: cash, bank: bank);
  }

  factory BulkOrderPrintModel.fromOrder(
    BulkOrder order, {
    String? customerPhone,
    String? customerNumber,
    int? remainingMinor,
    List<BulkOrder> customerOrders = const [],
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
    final previous = BulkOrderMath.previousBalance(order, customerOrders);
    final previousNumbers = BulkOrderMath.previousWithBalance(
      order,
      customerOrders,
    ).map((o) => o.numberLabel).join(', ');
    final statement = BulkOrderMath.statement(order, customerOrders);
    final byMethod = paidByMethod(order, customerOrders);
    final paidCaption = 'Paid (cash ${MoneyUtils.formatBr(byMethod.cash)} · '
        'bank ${MoneyUtils.formatBr(byMethod.bank)})';
    return BulkOrderPrintModel(
      number: order.numberLabel,
      date: order.createdAt,
      customer: order.customerName ?? 'Berari',
      customerPhone: customerPhone,
      customerNumber: customerNumber,
      lines: lines,
      itemsTotal: MoneyUtils.formatBr(order.itemsTotal),
      workersPrice: MoneyUtils.formatBr(order.workersTotal),
      previousBalance: previous,
      previousLabels: previousNumbers,
      grandTotal: MoneyUtils.formatBr(statement.grand),
      paid: MoneyUtils.formatBr(statement.paid),
      paidCaption: paidCaption,
      remaining: MoneyUtils.formatBr(remainingMinor ?? statement.remaining),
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
    documentNumber: model.number,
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
          headers: const ['No.', 'Item', 'Qty', 'Unit price', 'Total'],
          rightAligned: const {2, 3, 4},
          rows: model.rows,
        ),
      ),
      PrintSection(
        totals: model.totals,
        boldTotals: const {'Grand total (Br)'},
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
