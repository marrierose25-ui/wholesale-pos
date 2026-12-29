import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart'
    show MoneyUtils, PickupHistoryRow;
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

/// Sold minus handed over minus cancelled for each line of [sale], in the unit
/// the line was sold in. Lines with nothing left are not listed.
List<({String item, String qty})> saleRowsStillToCollect(
  Sale sale,
  List<PickupHistoryRow> pickups,
) {
  final rows = <({String item, String qty})>[];
  for (final item in sale.items) {
    final gone = pickups
        .where((p) => p.saleItemId == item.id)
        .fold<int>(0, (sum, p) => sum + p.quantityMilliunits);
    final left = (item.stockQuantityMilliunits ?? 0) - gone;
    if (left <= 0) continue;
    final factor = item.unitFactorMilliunits ?? 1000;
    // quantity_text is "10 carton": the unit is what follows the number.
    final unit = item.quantityText.trim().replaceFirst(
      RegExp(r'^[\d.,]+\s*'),
      '',
    );
    final qty = MoneyUtils.milliunitsToString(
      (left * 1000 + factor ~/ 2) ~/ factor,
    );
    rows.add((
      item: item.productNameSnapshot,
      qty: unit.isEmpty ? qty : '$qty $unit',
    ));
  }
  return rows;
}

class SaleReceiptModel {
  final String receiptNumber;
  final DateTime date;
  final String? customerName;
  final List<SaleReceiptLineModel> lines;
  final String total;
  final String amountPaid;
  final String change;
  final int changeMinorUnits;
  final Map<String, String> tenders;

  /// The bank the bank part went into.
  /// Name and amount of each bank payment.
  final List<(String?, String)> banks;

  /// R3 print: "Edited {date}" under the number for an edited sale.
  final DateTime? editedAt;

  /// ቀሪ እቃ: what is still to be collected, see [saleRowsStillToCollect].
  final List<({String item, String qty})> collectLater;

  /// True for Home/Giveaway free sales.
  final bool isGiveaway;

  /// Home/Giveaway goods the person still paid something for.
  final bool isPaidGiveaway;

  /// Optional reason for Home/Giveaway sales.
  final String? freeReason;

  const SaleReceiptModel({
    required this.receiptNumber,
    required this.date,
    this.customerName,
    required this.lines,
    required this.total,
    required this.amountPaid,
    required this.change,
    this.changeMinorUnits = 0,
    required this.tenders,
    this.banks = const [],
    this.editedAt,
    this.collectLater = const [],
    this.isGiveaway = false,
    this.isPaidGiveaway = false,
    this.freeReason,
  });

  factory SaleReceiptModel.fromSale(
    Sale sale, {
    List<({String item, String qty})> collectLater = const [],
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
    var banks = const <(String?, String)>[];
    if (sale.payments.isNotEmpty) {
      final sums = <String, int>{};
      for (final payment in sale.payments) {
        sums[payment.method] =
            (sums[payment.method] ?? 0) + payment.amountMinorUnits;
      }
      tenders.addAll(
        sums.map((k, v) => MapEntry(k, MoneyUtils.formatBr(v))),
      );
      banks = [
        for (final p in sale.payments)
          if (p.method == 'BANK')
            (p.bankName, MoneyUtils.formatBr(p.amountMinorUnits)),
      ];
    } else if (sale.paymentMethod != 'MIXED') {
      tenders[sale.paymentMethod] = MoneyUtils.formatBr(sale.totalMinorUnits);
    }
    final isGiveaway = sale.customerId == 'giveaway' ||
        (customerName ?? sale.customerName ?? '').trim() == 'Home/Giveaway';
    final freeReason = isGiveaway && sale.items.isNotEmpty
        ? sale.items.first.notes?.trim()
        : null;
    return SaleReceiptModel(
      receiptNumber: sale.receiptNumber,
      date: sale.createdAt,
      customerName: customerName ?? sale.customerName,
      lines: lines,
      total: MoneyUtils.formatBr(sale.totalMinorUnits),
      amountPaid: MoneyUtils.formatBr(sale.amountPaidMinorUnits),
      change: MoneyUtils.formatBr(sale.changeMinorUnits),
      changeMinorUnits: sale.changeMinorUnits,
      tenders: tenders,
      banks: banks,
      editedAt: editedAt ?? sale.editedAt,
      collectLater: collectLater,
      isGiveaway: isGiveaway,
      isPaidGiveaway: isGiveaway && sale.totalMinorUnits > 0,
      freeReason: (freeReason ?? '').isEmpty ? null : freeReason,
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
    MapEntry('Total (Br)', model.total),
    if (!model.isGiveaway || model.isPaidGiveaway) ...[
      if (model.tenders.containsKey('CASH'))
        MapEntry('Paid in cash', model.tenders['CASH']!),
      if (model.banks.isEmpty && model.tenders.containsKey('BANK'))
        MapEntry('Paid by bank', model.tenders['BANK']!),
      for (final (name, amount) in model.banks)
        MapEntry(
          name == null ? 'Paid by bank' : 'Paid by bank ($name)',
          amount,
        ),
      if (model.tenders.containsKey('LOAN'))
        MapEntry('Loan', model.tenders['LOAN']!),
      if (model.changeMinorUnits > 0)
        MapEntry('Change', model.change),
    ],
  ];
  return buildPrintDocument(
    title: model.isGiveaway ? 'Home/Giveaway' : 'Sales receipt',
    documentNumber: model.receiptNumber,
    header: header,
    meta: [
      MapEntry('Date', formatPrintDateTime(model.date)),
      if (model.editedAt != null)
        MapEntry('Edited', formatPrintDateTime(model.editedAt!)),
      if (model.isGiveaway && (model.freeReason ?? '').isNotEmpty)
        MapEntry(
          model.isPaidGiveaway ? 'Reason' : 'Free',
          model.freeReason!,
        ),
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
          headers: const ['No.', 'Item', 'Qty', 'Unit price', 'Total'],
          rightAligned: const {2, 3, 4},
          rows: [
            for (final (i, line) in model.lines.indexed)
              ['${i + 1}', line.item, line.qty, line.unitPrice, line.total],
          ],
        ),
      ),
      PrintSection(totals: totals, boldTotals: const {'Total (Br)', 'Loan'}),
      if (model.collectLater.isNotEmpty)
        PrintSection(
          heading: 'ቀሪ እቃ',
          table: PrintTableData(
            headers: const ['Item', 'Qty'],
            rightAligned: const {1},
            rows: [
              for (final row in model.collectLater) [row.item, row.qty],
            ],
          ),
        ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
