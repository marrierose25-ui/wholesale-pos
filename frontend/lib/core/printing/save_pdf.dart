import 'dart:typed_data';

import 'save_pdf_io.dart'
    if (dart.library.js_interop) 'save_pdf_web.dart'
    as impl;

/// Saves PDF bytes on Windows (save dialog) and shares them on Android/web.
/// Returns true when the file was written or shared, false when the user
/// cancelled. Throws [PdfNeedsTap] when the browser wants a new press first.
Future<bool> savePdfFile(Uint8List bytes, String fileName) =>
    impl.savePdfFile(bytes, fileName);

/// True where only the share sheet prints: the web app on an iPhone or iPad.
/// Opened from the home screen it cannot show a PDF in a new page.
bool get printsFromShareSheet => impl.printsFromShareSheet;

/// Building the PDF took so long that the browser no longer counts the press.
class PdfNeedsTap implements Exception {
  const PdfNeedsTap();
}
