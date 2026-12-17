import 'dart:convert';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:pos_core/pos_core.dart';

import 'print_fonts.dart';

/// Optional loader registered at the composition root so every document can
/// start with the saved shop header without threading the backend through UI.
Future<PrintHeader?> Function()? printHeaderLoader;

Future<PrintHeader> loadPrintHeader() async {
  try {
    return await printHeaderLoader?.call() ?? const PrintHeader();
  } catch (_) {
    return const PrintHeader();
  }
}

/// The shop header snapshot printed on every document.
class PrintHeader {
  final String? name;
  final String? phone;
  final String? address;
  final String? tin;
  final String? footerNote;
  final String? logoBase64;

  const PrintHeader({
    this.name,
    this.phone,
    this.address,
    this.tin,
    this.footerNote,
    this.logoBase64,
  });

  factory PrintHeader.fromProfile(ShopProfile? profile) => PrintHeader(
    name: profile?.name,
    phone: profile?.phone,
    address: profile?.address,
    tin: profile?.tin,
    footerNote: profile?.footerNote,
    logoBase64: profile?.logoBase64,
  );

  bool get hasHeaderBlock => [
    name,
    phone,
    address,
    tin,
    logoBase64,
  ].any((v) => (v ?? '').trim().isNotEmpty);
}

/// One printed table: headers, string rows, right-aligned columns, optional
/// totals row shown bold under the rows.
class PrintTableData {
  final List<String> headers;
  final List<List<String>> rows;
  final Set<int> rightAligned;
  final List<String>? totalsRow;

  const PrintTableData({
    required this.headers,
    required this.rows,
    this.rightAligned = const {},
    this.totalsRow,
  });
}

/// One section of a document: optional heading, optional single line of text,
/// optional key/value totals block and optional table.
class PrintSection {
  final String? heading;
  final String? text;
  final PrintTableData? table;
  final List<MapEntry<String, String>>? totals;

  const PrintSection({this.heading, this.text, this.table, this.totals});
}

String _two(int n) => n.toString().padLeft(2, '0');

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// `dd MMM yyyy HH:mm` in local time.
String formatPrintDateTime(DateTime value) {
  final d = value.toLocal();
  return '${_two(d.day)} ${_months[d.month - 1]} ${d.year} '
      '${_two(d.hour)}:${_two(d.minute)}';
}

/// `yyyy-MM-dd` for print meta lines and file names.
String formatPrintDate(DateTime value) {
  final d = value.toLocal();
  return '${d.year}-${_two(d.month)}-${_two(d.day)}';
}

/// Sanitised file name: keeps letters, digits, dash, underscore and dot.
String sanitizePrintFileName(String raw) {
  final cleaned = raw
      .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^_|_$'), '');
  return cleaned.isEmpty ? 'document' : cleaned;
}

pw.Widget _buildTable(PrintTableData table) {
  final headerStyle = PrintFonts.textStyle(
    fontSize: 8.5,
    isBold: true,
    color: PdfColors.grey900,
  );
  final cellStyle = PrintFonts.textStyle(fontSize: 8.5, color: PdfColors.grey900);

  pw.Widget cell(String text, int index, {pw.TextStyle? style}) {
    final align = table.rightAligned.contains(index)
        ? pw.TextAlign.right
        : pw.TextAlign.left;
    return pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 4, vertical: 3),
      child: pw.Text(
        text,
        textAlign: align,
        style: style ?? cellStyle,
      ),
    );
  }

  final rows = <pw.TableRow>[
    pw.TableRow(
      repeat: true,
      decoration: const pw.BoxDecoration(color: PdfColors.grey200),
      children: [
        for (var i = 0; i < table.headers.length; i++)
          cell(table.headers[i], i, style: headerStyle),
      ],
    ),
    for (final row in table.rows)
      pw.TableRow(
        children: [
          for (var i = 0; i < table.headers.length; i++)
            cell(i < row.length ? row[i] : '', i),
        ],
      ),
    if (table.totalsRow != null)
      pw.TableRow(
        decoration: const pw.BoxDecoration(
          border: pw.Border(top: pw.BorderSide(color: PdfColors.grey600, width: 0.5)),
        ),
        children: [
          for (var i = 0; i < table.headers.length; i++)
            cell(
              i < table.totalsRow!.length ? table.totalsRow![i] : '',
              i,
              style: PrintFonts.textStyle(
                fontSize: 8.5,
                isBold: true,
                color: PdfColors.grey900,
              ),
            ),
        ],
      ),
  ];

  return pw.Table(
    border: const pw.TableBorder(
      horizontalInside: pw.BorderSide(color: PdfColors.grey400, width: 0.25),
      bottom: pw.BorderSide(color: PdfColors.grey600, width: 0.5),
    ),
    columnWidths: {
      for (var i = 0; i < table.headers.length; i++)
        i: i == 0 && table.headers.length > 2
            ? const pw.FlexColumnWidth(1.2)
            : const pw.FlexColumnWidth(2),
    },
    children: rows,
  );
}

Future<pw.MemoryImage?> _decodeLogo(String? logoBase64) async {
  final text = (logoBase64 ?? '').trim();
  if (text.isEmpty) return null;
  try {
    final Uint8List bytes = base64Decode(text);
    return pw.MemoryImage(bytes);
  } catch (_) {
    return null;
  }
}

/// The single document builder used by every template: A4 portrait, 15 mm
/// margins, optional shop header, title, meta block, sections, and a footer on
/// every page (footer note, generated timestamp, page x of y).
Future<pw.Document> buildPrintDocument({
  required String title,
  PrintHeader? header,
  List<MapEntry<String, String>> meta = const [],
  required List<PrintSection> sections,
  required DateTime generatedAt,
}) async {
  await PrintFonts.ensureLoaded();
  final doc = pw.Document(
    title: title,
    author: header?.name ?? '',
    creator: 'Wholesale POS',
  );
  final logo = await _decodeLogo(header?.logoBase64);
  final generatedText =
      'Generated ${formatPrintDateTime(generatedAt)}';

  final contactLine = [
    header?.phone,
    header?.address,
    header?.tin,
  ].map((v) => (v ?? '').trim()).where((v) => v.isNotEmpty).toList();

  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(15 * PdfPageFormat.mm),
      theme: PrintFonts.themeData(),
      footer: (context) => pw.Container(
        margin: const pw.EdgeInsets.only(top: 8),
        padding: const pw.EdgeInsets.only(top: 4),
        decoration: const pw.BoxDecoration(
          border: pw.Border(
            top: pw.BorderSide(color: PdfColors.grey400, width: 0.5),
          ),
        ),
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            if ((header?.footerNote ?? '').trim().isNotEmpty)
              pw.Text(
                header!.footerNote!.trim(),
                style: PrintFonts.textStyle(fontSize: 8, color: PdfColors.grey800),
              ),
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  generatedText,
                  style: PrintFonts.textStyle(fontSize: 7.5, color: PdfColors.grey700),
                ),
                pw.Text(
                  'Page ${context.pageNumber} of ${context.pagesCount}',
                  style: PrintFonts.textStyle(fontSize: 7.5, color: PdfColors.grey700),
                ),
              ],
            ),
          ],
        ),
      ),
      build: (context) {
        final widgets = <pw.Widget>[];
        if (header != null && header.hasHeaderBlock) {
          widgets.add(
            pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.center,
              children: [
                if (logo != null) ...[
                  pw.SizedBox(
                    width: 20 * PdfPageFormat.mm,
                    height: 20 * PdfPageFormat.mm,
                    child: pw.Image(logo, fit: pw.BoxFit.contain),
                  ),
                  pw.SizedBox(width: 10),
                ],
                pw.Expanded(
                  child: pw.Column(
                    crossAxisAlignment: pw.CrossAxisAlignment.start,
                    children: [
                      if ((header.name ?? '').trim().isNotEmpty)
                        pw.Text(
                          header.name!.trim(),
                          style: PrintFonts.textStyle(
                            fontSize: 16,
                            isBold: true,
                            color: PdfColors.grey900,
                          ),
                        ),
                      if (contactLine.isNotEmpty)
                        pw.Text(
                          contactLine.join(' · '),
                          style: PrintFonts.textStyle(
                            fontSize: 8.5,
                            color: PdfColors.grey800,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
          widgets.add(pw.SizedBox(height: 8));
          widgets.add(
            pw.Divider(color: PdfColors.grey500, thickness: 0.6, height: 8),
          );
        }
        widgets.add(
          pw.Text(
            title,
            style: PrintFonts.textStyle(
              fontSize: 14,
              isBold: true,
              color: PdfColors.grey900,
            ),
          ),
        );
        if (meta.isNotEmpty) {
          widgets.add(pw.SizedBox(height: 6));
          widgets.add(
            pw.Wrap(
              spacing: 18,
              runSpacing: 2,
              children: [
                for (final entry in meta)
                  pw.Text(
                    '${entry.key}: ${entry.value}',
                    style: PrintFonts.textStyle(
                      fontSize: 8.5,
                      color: PdfColors.grey800,
                    ),
                  ),
              ],
            ),
          );
        }
        for (final section in sections) {
          widgets.add(pw.SizedBox(height: 10));
          if ((section.heading ?? '').isNotEmpty) {
            widgets.add(
              pw.Text(
                section.heading!,
                style: PrintFonts.textStyle(
                  fontSize: 10.5,
                  isBold: true,
                  color: PdfColors.grey900,
                ),
              ),
            );
            widgets.add(pw.SizedBox(height: 4));
          }
          if ((section.text ?? '').isNotEmpty) {
            widgets.add(
              pw.Text(
                section.text!,
                style: PrintFonts.textStyle(fontSize: 9, color: PdfColors.grey800),
              ),
            );
          }
          if (section.totals != null && section.totals!.isNotEmpty) {
            for (final entry in section.totals!) {
              widgets.add(
                pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.end,
                  children: [
                    pw.SizedBox(
                      width: 55 * PdfPageFormat.mm,
                      child: pw.Text(
                        entry.key,
                        style: PrintFonts.textStyle(
                          fontSize: 9,
                          color: PdfColors.grey800,
                        ),
                      ),
                    ),
                    pw.SizedBox(
                      width: 40 * PdfPageFormat.mm,
                      child: pw.Text(
                        entry.value,
                        textAlign: pw.TextAlign.right,
                        style: PrintFonts.textStyle(
                          fontSize: 9,
                          isBold: true,
                          color: PdfColors.grey900,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }
          }
          if (section.table != null) {
            if (section.table!.rows.isEmpty) {
              widgets.add(
                pw.Text(
                  'No data',
                  style: PrintFonts.textStyle(fontSize: 8.5, color: PdfColors.grey700),
                ),
              );
            } else {
              widgets.add(_buildTable(section.table!));
            }
          }
        }
        return widgets;
      },
    ),
  );
  return doc;
}
