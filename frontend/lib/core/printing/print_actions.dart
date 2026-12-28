import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../feedback/feedback.dart';
import '../theme/ui_kit/ui_kit.dart';
import 'print_document.dart';
import 'save_pdf.dart';

/// Builds the PDF for a print action. Called fresh for each action.
typedef PrintDocumentBuilder = Future<pw.Document> Function();

/// App-bar print button: opens the shared anchored menu with Print and Save
/// PDF. Print opens the system print dialog; Save PDF writes through the
/// platform saver (Windows save dialog) or shares the PDF (Android/web).
class PrintActions extends StatefulWidget {
  final PrintDocumentBuilder buildDocument;
  final String fileName;
  final String tooltip;

  const PrintActions({
    super.key,
    required this.buildDocument,
    required this.fileName,
    this.tooltip = 'Print',
  });

  @override
  State<PrintActions> createState() => _PrintActionsState();
}

class _PrintActionsState extends State<PrintActions> {
  bool _busy = false;

  Future<void> _run(
    Future<void> Function(BuildContext, PrintDocumentBuilder, String) job,
  ) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await job(context, widget.buildDocument, widget.fileName);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return RoundIconButton(
      tooltip: widget.tooltip,
      icon: CupertinoIcons.printer,
      onTap: _busy
          ? null
          : () => showMoreMenu(context, [
              MoreMenuItem(label: 'Print', onTap: () => _run(printDocument)),
              MoreMenuItem(
                label: 'Save as PDF',
                onTap: () => _run(savePdfDocument),
              ),
            ]),
    );
  }
}

/// Opens the print dialog, or the share sheet where that is what prints.
Future<void> printPdf(
  BuildContext context,
  Future<Uint8List> Function() build,
  String fileName,
) async {
  if (!printsFromShareSheet) {
    await Printing.layoutPdf(onLayout: (_) => build(), name: fileName);
    return;
  }
  final bytes = await build();
  if (context.mounted) await savePdf(context, bytes, fileName);
}

/// [savePdfFile], asking for one more press when the browser wants it. False
/// when the person cancelled.
Future<bool> savePdf(
  BuildContext context,
  Uint8List bytes,
  String fileName,
) async {
  try {
    return await savePdfFile(bytes, fileName);
  } on PdfNeedsTap {
    if (!context.mounted) return false;
    final open = await confirmAction(
      context,
      title: 'The PDF is ready',
      message: fileName,
      confirmLabel: 'Open',
    );
    return open && await savePdfFile(bytes, fileName);
  }
}

/// Sends the document to the system print dialog (Windows / Android /
/// browser). A failure shows the ✗ card with the plain reason.
Future<void> printDocument(
  BuildContext context,
  PrintDocumentBuilder buildDocument,
  String fileName,
) async {
  try {
    await printPdf(
      context,
      () async => (await buildDocument()).save(),
      fileName,
    );
  } catch (e) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Could not print',
        detail: friendlyError(e),
      );
    }
  }
}

/// Saves the document as a PDF file, then shows ✓ "PDF saved" or ✗.
Future<void> savePdfDocument(
  BuildContext context,
  PrintDocumentBuilder buildDocument,
  String fileName,
) async {
  try {
    final doc = await buildDocument();
    final bytes = await doc.save();
    if (!context.mounted) return;
    final saved = await savePdf(context, bytes, fileName);
    if (saved && context.mounted) {
      await showResult(context, ok: true, title: 'PDF saved', detail: fileName);
    }
  } catch (e) {
    if (context.mounted) {
      await showResult(
        context,
        ok: false,
        title: 'Could not save PDF',
        detail: friendlyError(e),
      );
    }
  }
}

/// Builds a filename `<Doc>_<part>_<yyyy-MM-dd>.pdf`.
String printFileName(String doc, String part, {DateTime? date}) {
  final d = date ?? DateTime.now();
  final safePart = sanitizePrintFileName(part);
  if (safePart == 'document') {
    return sanitizePrintFileName('${doc}_${formatPrintDate(d)}.pdf');
  }
  return sanitizePrintFileName('${doc}_${safePart}_${formatPrintDate(d)}.pdf');
}
