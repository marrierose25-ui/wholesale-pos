import 'package:pdf/widgets.dart' as pw;

import 'print_document.dart';

/// Generic table document used by every history list and report tab.
///
/// Templates never compute money: callers pass finished display strings.
Future<pw.Document> buildTablePrint({
  required String title,
  String? subtitle,
  required List<String> headers,
  required List<List<String>> rows,
  Set<int> rightAligned = const {},
  List<String>? totalsRow,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: title,
    header: header,
    meta: [
      if ((subtitle ?? '').trim().isNotEmpty)
        MapEntry('Period', subtitle!.trim()),
    ],
    sections: [
      PrintSection(
        table: PrintTableData(
          headers: headers,
          rows: rows,
          rightAligned: rightAligned,
          totalsRow: totalsRow,
        ),
      ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}

/// One table of a report-tab print: the section title, its columns and the
/// finished display rows. Empty rows print "No data" through the shared
/// document builder.
class ReportPrintSection {
  final String title;
  final List<String> columns;
  final List<List<String>> rows;

  const ReportPrintSection({
    required this.title,
    required this.columns,
    required this.rows,
  });
}

/// Print model for one Reports screen tab: its KPI tiles as a 2-column
/// key/value block followed by the tab's tables. Profit / cost columns are
/// present only when the tab itself was loaded for a user who can see costs.
class ReportTabPrintModel {
  final String title;
  final String? subtitle;
  final List<MapEntry<String, String>> tiles;
  final List<ReportPrintSection> sections;

  const ReportTabPrintModel({
    required this.title,
    this.subtitle,
    required this.tiles,
    required this.sections,
  });

  /// Every table column header in the print, in order.
  List<String> get allColumns => [
    for (final section in sections) ...section.columns,
  ];
}

Future<pw.Document> buildReportTabPrint({
  required ReportTabPrintModel model,
  PrintHeader? header,
  DateTime? generatedAt,
}) {
  return buildPrintDocument(
    title: model.title,
    header: header,
    meta: [
      if ((model.subtitle ?? '').trim().isNotEmpty)
        MapEntry('Period', model.subtitle!.trim()),
    ],
    sections: [
      if (model.tiles.isNotEmpty)
        PrintSection(
          table: PrintTableData(
            headers: const ['Summary', 'Value'],
            rightAligned: const {1},
            rows: [
              for (final tile in model.tiles) [tile.key, tile.value],
            ],
          ),
        ),
      for (final section in model.sections)
        PrintSection(
          heading: section.title,
          table: PrintTableData(
            headers: section.columns,
            rightAligned: {
              for (var i = 0; i < section.columns.length; i++)
                if (i > 0) i,
            },
            rows: section.rows,
          ),
        ),
    ],
    generatedAt: generatedAt ?? DateTime.now(),
  );
}
