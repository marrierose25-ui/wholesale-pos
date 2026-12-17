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

  Future<void> _print() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await Printing.layoutPdf(
        onLayout: (format) async {
          final doc = await widget.buildDocument();
          return doc.save();
        },
        name: widget.fileName,
      );
    } catch (e) {
      _showError('Could not print', e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _savePdf() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final doc = await widget.buildDocument();
      final bytes = await doc.save();
      await savePdfFile(bytes, widget.fileName);
      if (mounted) {
        await showResult(
          context,
          ok: true,
          title: 'PDF saved',
          detail: widget.fileName,
        );
      }
    } catch (e) {
      _showError('Could not save PDF', e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showError(String title, Object error) {
    if (!mounted) return;
    showResult(context, ok: false, title: title, detail: friendlyError(error));
  }

  @override
  Widget build(BuildContext context) {
    return RoundIconButton(
      tooltip: widget.tooltip,
      icon: CupertinoIcons.printer,
      onTap: _busy
          ? null
          : () => showMoreMenu(context, [
              MoreMenuItem(label: 'Print', onTap: _print),
              MoreMenuItem(label: 'Save PDF', onTap: _savePdf),
            ]),
    );
  }
}

/// Builds a filename `<Doc>_<part>_<yyyy-MM-dd>.pdf`.
String printFileName(String doc, String part, {DateTime? date}) {
  final d = date ?? DateTime.now();
  final safePart = sanitizePrintFileName(part);
  return sanitizePrintFileName('${doc}_${safePart}_${formatPrintDate(d)}.pdf');
}
