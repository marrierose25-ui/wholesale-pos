import 'package:pdf/widgets.dart' as pw;
import 'package:pos_contracts/pos_contracts.dart' show MoneyUtils;
import 'package:pos_core/register.dart';

import '../print_document.dart';
import '../print_format.dart';

/// What one Workers' pay print holds: the same rows the open window shows.
class WorkersPayPrintModel {
  final List<WorkersPayEntry> purchases;
  final List<WorkersPayEntry> fakturs;
  final List<WorkersPayEntry> paid;

  /// Set for one customer's print: their items instead of the customer list.
  final String? person;

  /// Only on the print of the whole window.
  final int? toPay;

  const WorkersPayPrintModel({
    this.purchases = const [],
    this.fakturs = const [],
    this.paid = const [],
    this.person,
    this.toPay,
  });

  /// Public so the test can read the exact rows and totals.
  List<PrintSection> get sections => [
    if (purchases.isNotEmpty) _items('Purchase', purchases),
    if (fakturs.isNotEmpty)
      if (person != null)
        _items('Faktur', fakturs)
      else
        _section('Faktur', const ['Customer', 'Amount'], [
          for (final p in workersPayByPerson(fakturs))
            [p.name, MoneyUtils.formatBr(p.total)],
        ], fakturs, 1),
    if (paid.isNotEmpty)
      _section('Already paid', const ['Date', 'Amount'], [
        for (final e in paid)
          [
            formatPrintDateTime(e.createdAt),
            MoneyUtils.formatBr(e.amountMinorUnits),
          ],
      ], paid, 1),
    if (toPay != null)
      PrintSection(
        totals: [MapEntry('To pay', MoneyUtils.formatBr(toPay!))],
        boldTotals: const {'To pay'},
      ),
  ];

  static PrintSection _items(String heading, List<WorkersPayEntry> entries) =>
      _section(
        heading,
        const ['Date', 'What', 'Item', 'Qty', 'Rate', 'Amount'],
        [
          for (final e in entries)
            [
              formatPrintDateTime(e.createdAt),
              e.description ?? '',
              e.item ?? '',
              if (e.quantityMilliunits case final qty?)
                '${formatQtyMilli(qty)} ${e.unit ?? ''}'.trim()
              else
                '',
              if (e.rateMinorUnits case final rate?)
                MoneyUtils.formatBr(rate)
              else
                '',
              MoneyUtils.formatBr(e.amountMinorUnits),
            ],
        ],
        entries,
        3,
      );

  static PrintSection _section(
    String heading,
    List<String> headers,
    List<List<String>> rows,
    List<WorkersPayEntry> entries,
    int firstNumber,
  ) => PrintSection(
    heading: heading,
    table: PrintTableData(
      headers: headers,
      rightAligned: {for (var i = firstNumber; i < headers.length; i++) i},
      rows: rows,
      totalsRow: [
        'Total',
        for (var i = 2; i < headers.length; i++) '',
        MoneyUtils.formatBr(workersPayTotal(entries)),
      ],
    ),
  );
}

Future<pw.Document> buildWorkersPayPrint({
  required WorkersPayPrintModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  final now = generatedAt ?? DateTime.now();
  return buildPrintDocument(
    title: "WORKERS' PAY",
    header: header,
    meta: [MapEntry('Date', formatPrintDateTime(now))],
    parties: [if (model.person != null) PrintParty('Customer', model.person!)],
    sections: model.sections,
    generatedAt: now,
  );
}
