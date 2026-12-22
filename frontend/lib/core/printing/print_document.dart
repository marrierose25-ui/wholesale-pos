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

/// One entry of a parties box: a small grey capitalised label over a bold
/// value (e.g. "CUSTOMER" / "Abebe Kebede").
class PrintParty {
  final String label;
  final String value;

  const PrintParty(this.label, this.value);
}

/// One section of a document: optional heading, optional single line of text,
/// optional key/value totals block and optional table.
class PrintSection {
  final String? heading;
  final String? text;
  final PrintTableData? table;
  final List<MapEntry<String, String>>? totals;

  /// Totals labels rendered bold with a rule above (the final total).
  final Set<String> boldTotals;

  /// A parties box drawn before the section body.
  final List<PrintParty> parties;

  /// Text inside a dashed box (e.g. the collect-later reminder lines).
  final String? dashedText;

  /// Signature lines drawn under the section ("Prepared by", ...).
  final List<String> signatures;

  const PrintSection({
    this.heading,
    this.text,
    this.table,
    this.totals,
    this.boldTotals = const {},
    this.parties = const [],
    this.dashedText,
    this.signatures = const [],
  });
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
          border: pw.Border(
            top: pw.BorderSide(color: PdfColors.grey900, width: 0.8),
          ),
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
      horizontalInside: pw.BorderSide(color: PdfColors.grey300, width: 0.25),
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

/// A dashed rectangle used for collect-later reminders.
class _DashedBox extends pw.StatelessWidget {
  final pw.Widget child;

  _DashedBox({required this.child});

  @override
  pw.Widget build(pw.Context context) {
    return pw.CustomPaint(
      painter: (PdfGraphics canvas, PdfPoint size) {
        canvas
          ..setStrokeColor(PdfColors.grey800)
          ..setLineWidth(0.7)
          ..setLineDashPattern([3, 3]);
        final double w = size.x;
        final double h = size.y;
        canvas
          ..moveTo(0, 0)
          ..lineTo(w, 0)
          ..lineTo(w, h)
          ..lineTo(0, h)
          ..closePath()
          ..strokePath();
      },
      child: pw.Padding(padding: const pw.EdgeInsets.all(8), child: child),
    );
  }
}

List<pw.Widget> _totalsWidgets(PrintSection section) {
  final totals = section.totals ?? const <MapEntry<String, String>>[];
  return [
    for (final entry in totals)
      pw.Container(
        decoration: section.boldTotals.contains(entry.key)
            ? const pw.BoxDecoration(
                border: pw.Border(
                  top: pw.BorderSide(color: PdfColors.grey900, width: 0.8),
                ),
              )
            : null,
        padding: const pw.EdgeInsets.only(top: 3, bottom: 2),
        child: pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.end,
          children: [
            pw.SizedBox(
              width: 62 * PdfPageFormat.mm,
              child: pw.Text(
                entry.key,
                style: PrintFonts.textStyle(
                  fontSize: section.boldTotals.contains(entry.key) ? 10 : 9,
                  isBold: section.boldTotals.contains(entry.key),
                  color: PdfColors.grey900,
                ),
              ),
            ),
            pw.SizedBox(
              width: 42 * PdfPageFormat.mm,
              child: pw.Text(
                entry.value,
                textAlign: pw.TextAlign.right,
                style: PrintFonts.textStyle(
                  fontSize: section.boldTotals.contains(entry.key) ? 10 : 9,
                  isBold: true,
                  color: PdfColors.grey900,
                ),
              ),
            ),
          ],
        ),
      ),
  ];
}

List<pw.Widget> _partiesBox(List<PrintParty> parties) {
  if (parties.isEmpty) return const [];
  return [
    pw.Container(
      padding: const pw.EdgeInsets.all(8),
      decoration: pw.BoxDecoration(
        border: pw.Border.all(color: PdfColors.grey400, width: 0.5),
      ),
      child: pw.Wrap(
        spacing: 24,
        runSpacing: 6,
        children: [
          for (final party in parties)
            pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              mainAxisSize: pw.MainAxisSize.min,
              children: [
                pw.Text(
                  party.label.toUpperCase(),
                  style: PrintFonts.textStyle(
                    fontSize: 7,
                    isBold: true,
                    color: PdfColors.grey600,
                  ),
                ),
                pw.Text(
                  party.value,
                  style: PrintFonts.textStyle(
                    fontSize: 9.5,
                    isBold: true,
                    color: PdfColors.grey900,
                  ),
                ),
              ],
            ),
        ],
      ),
    ),
  ];
}

List<pw.Widget> _signatureLines(List<String> signatures) {
  if (signatures.isEmpty) return const [];
  return [
    pw.SizedBox(height: 16),
    pw.Row(
      children: [
        for (var i = 0; i < signatures.length; i++) ...[
          if (i > 0) pw.SizedBox(width: 16),
          pw.Expanded(
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Container(
                  height: 14,
                  decoration: const pw.BoxDecoration(
                    border: pw.Border(
                      bottom: pw.BorderSide(color: PdfColors.grey800, width: 0.6),
                    ),
                  ),
                ),
                pw.SizedBox(height: 3),
                pw.Text(
                  signatures[i],
                  style: PrintFonts.textStyle(
                    fontSize: 8,
                    color: PdfColors.grey800,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    ),
  ];
}

/// The single document builder used by every template: optional page format
/// (A4 portrait by default), shared shop header, shared footer, parties box,
/// sections with tables and totals, and signature lines. Reads in black and
/// white.
Future<pw.Document> buildPrintDocument({
  required String title,
  String? documentNumber,
  PrintHeader? header,
  List<MapEntry<String, String>> meta = const [],
  List<PrintParty> parties = const [],
  required List<PrintSection> sections,
  List<String> signatures = const [],
  required DateTime generatedAt,
  PdfPageFormat pageFormat = PdfPageFormat.a4,
}) async {
  await PrintFonts.ensureLoaded();
  final doc = pw.Document(
    title: documentNumber == null ? title : '$title $documentNumber',
    author: header?.name ?? '',
    creator: 'Wholesale POS',
  );
  final logo = await _decodeLogo(header?.logoBase64);
  final printedText = 'Printed ${formatPrintDateTime(generatedAt)}';
  final shopName = (header?.name ?? '').trim().isEmpty
      ? 'Wholesale POS'
      : header!.name!.trim();
  final initial = shopName.isEmpty ? 'W' : shopName[0].toUpperCase();
  final contactLine = [
    header?.address,
    header?.phone,
    header?.tin,
  ].map((v) => (v ?? '').trim()).where((v) => v.isNotEmpty).toList();

  doc.addPage(
    pw.MultiPage(
      pageFormat: pageFormat,
      margin: const pw.EdgeInsets.all(15 * PdfPageFormat.mm),
      theme: PrintFonts.themeData(),
      footer: (context) => pw.Container(
        margin: const pw.EdgeInsets.only(top: 8),
        padding: const pw.EdgeInsets.only(top: 4),
        decoration: const pw.BoxDecoration(
          border: pw.Border(
            top: pw.BorderSide(color: PdfColors.grey500, width: 0.5),
          ),
        ),
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            if ((header?.footerNote ?? '').trim().isNotEmpty)
              pw.Padding(
                padding: const pw.EdgeInsets.only(bottom: 2),
                child: pw.Text(
                  header!.footerNote!.trim(),
                  style: PrintFonts.textStyle(
                    fontSize: 8,
                    color: PdfColors.grey800,
                  ),
                ),
              ),
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  printedText,
                  style: PrintFonts.textStyle(
                    fontSize: 7.5,
                    color: PdfColors.grey800,
                  ),
                ),
                pw.Text(
                  'Page ${context.pageNumber} of ${context.pagesCount}',
                  style: PrintFonts.textStyle(
                    fontSize: 7.5,
                    color: PdfColors.grey800,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      build: (context) {
        final widgets = <pw.Widget>[];
        // Shared header: logo box (or initial square) + shop name + contact
        // line on the left; document title in capitals, number and meta on
        // the right; a 2 px dark rule underneath.
        widgets.add(
          pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              if (logo != null)
                pw.SizedBox(
                  width: 15 * PdfPageFormat.mm,
                  height: 15 * PdfPageFormat.mm,
                  child: pw.Image(logo, fit: pw.BoxFit.contain),
                )
              else
                pw.Container(
                  width: 15 * PdfPageFormat.mm,
                  height: 15 * PdfPageFormat.mm,
                  alignment: pw.Alignment.center,
                  decoration: pw.BoxDecoration(
                    border: pw.Border.all(color: PdfColors.grey900, width: 0.8),
                  ),
                  child: pw.Text(
                    initial,
                    style: PrintFonts.textStyle(
                      fontSize: 16,
                      isBold: true,
                      color: PdfColors.grey900,
                    ),
                  ),
                ),
              pw.SizedBox(width: 10),
              pw.Expanded(
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      shopName,
                      style: PrintFonts.textStyle(
                        fontSize: 15,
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
              pw.SizedBox(width: 10),
              pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.end,
                children: [
                  pw.Text(
                    title.toUpperCase(),
                    textAlign: pw.TextAlign.right,
                    style: PrintFonts.textStyle(
                      fontSize: 13,
                      isBold: true,
                      color: PdfColors.grey900,
                    ),
                  ),
                  if ((documentNumber ?? '').trim().isNotEmpty)
                    pw.Text(
                      documentNumber!.trim(),
                      textAlign: pw.TextAlign.right,
                      style: PrintFonts.textStyle(
                        fontSize: 10,
                        isBold: true,
                        color: PdfColors.grey900,
                      ),
                    ),
                  for (final entry in meta.take(2))
                    pw.Text(
                      '${entry.key}: ${entry.value}',
                      textAlign: pw.TextAlign.right,
                      style: PrintFonts.textStyle(
                        fontSize: 8,
                        color: PdfColors.grey800,
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
        widgets.add(pw.SizedBox(height: 6));
        widgets.add(
          pw.Divider(color: PdfColors.grey900, thickness: 2, height: 2),
        );
        // Remaining meta lines (beyond the two under the title) go under the
        // rule.
        if (meta.length > 2) {
          widgets.add(pw.SizedBox(height: 5));
          widgets.add(
            pw.Wrap(
              spacing: 18,
              runSpacing: 2,
              children: [
                for (final entry in meta.skip(2))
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
        if (parties.isNotEmpty) {
          widgets.add(pw.SizedBox(height: 8));
          widgets.addAll(_partiesBox(parties));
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
          if (section.parties.isNotEmpty) {
            widgets.addAll(_partiesBox(section.parties));
            widgets.add(pw.SizedBox(height: 6));
          }
          if ((section.text ?? '').isNotEmpty) {
            widgets.add(
              pw.Text(
                section.text!,
                style: PrintFonts.textStyle(
                  fontSize: 9,
                  color: PdfColors.grey800,
                ),
              ),
            );
            widgets.add(pw.SizedBox(height: 3));
          }
          if ((section.dashedText ?? '').isNotEmpty) {
            widgets.add(
              _DashedBox(
                child: pw.Text(
                  section.dashedText!,
                  style: PrintFonts.textStyle(
                    fontSize: 8.5,
                    color: PdfColors.grey900,
                  ),
                ),
              ),
            );
            widgets.add(pw.SizedBox(height: 4));
          }
          if (section.table != null) {
            if (section.table!.rows.isEmpty) {
              widgets.add(
                pw.Text(
                  'No data',
                  style: PrintFonts.textStyle(
                    fontSize: 8.5,
                    color: PdfColors.grey700,
                  ),
                ),
              );
            } else {
              widgets.add(_buildTable(section.table!));
            }
          }
          if (section.totals != null && section.totals!.isNotEmpty) {
            widgets.add(pw.SizedBox(height: 6));
            widgets.addAll(_totalsWidgets(section));
          }
          if (section.signatures.isNotEmpty) {
            widgets.addAll(_signatureLines(section.signatures));
          }
        }
        if (signatures.isNotEmpty) widgets.addAll(_signatureLines(signatures));
        return widgets;
      },
    ),
  );
  return doc;
}
