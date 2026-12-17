import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';

import '../../core/theme/app_design.dart';
import 'print_document.dart';
import 'save_pdf.dart';

/// Builds the PDF for a print action. Called fresh for each action.
typedef PrintDocumentBuilder = Future<pw.Document> Function();

/// App-bar print button: opens a small menu with Print and Save PDF.
///
/// Print opens the system print dialog (which already offers Save as PDF on
/// Windows, Android and browsers). Save PDF writes through the platform saver
/// (Windows save dialog) or shares the PDF (Android/web).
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
      _showError(e);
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
    } catch (e) {
      _showError(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showError(Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(error.toString().replaceAll('Exception: ', '')),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      tooltip: widget.tooltip,
      enabled: !_busy,
      icon: _busy
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Icon(CupertinoIcons.printer, color: AppDesign.textHi),
      onSelected: (value) {
        if (value == 'print') {
          _print();
        } else if (value == 'save') {
          _savePdf();
        }
      },
      itemBuilder: (context) => const [
        PopupMenuItem(
          value: 'print',
          child: Text('Print'),
        ),
        PopupMenuItem(
          value: 'save',
          child: Text('Save PDF'),
        ),
      ],
    );
  }
}

/// Builds a filename `<Doc>_<part>_<yyyy-MM-dd>.pdf`.
String printFileName(String doc, String part, {DateTime? date}) {
  final d = date ?? DateTime.now();
  final safePart = sanitizePrintFileName(part);
  return sanitizePrintFileName('${doc}_${safePart}_${formatPrintDate(d)}.pdf');
}
