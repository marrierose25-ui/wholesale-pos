import 'dart:js_interop';
import 'dart:typed_data';

import 'package:printing/printing.dart';
import 'package:web/web.dart' as web;

import 'save_pdf.dart' show PdfNeedsTap;

/// True on an iPhone or iPad. An iPad says it is a Mac, but no Mac has a touch
/// screen.
bool get printsFromShareSheet {
  final nav = web.window.navigator;
  return nav.userAgent.contains('iPhone') ||
      nav.userAgent.contains('iPad') ||
      (nav.userAgent.contains('Macintosh') && nav.maxTouchPoints > 1);
}

Future<bool> savePdfFile(Uint8List bytes, String fileName) async {
  if (!printsFromShareSheet) {
    return Printing.sharePdf(bytes: bytes, filename: fileName);
  }
  final file = web.File(
    [bytes.toJS].toJS,
    fileName,
    web.FilePropertyBag(type: 'application/pdf'),
  );
  try {
    await web.window.navigator
        .share(web.ShareData(files: [file].toJS))
        .toDart;
    return true;
  } catch (error) {
    final text = '$error';
    if (text.contains('AbortError')) return false;
    if (text.contains('NotAllowedError')) throw const PdfNeedsTap();
    rethrow;
  }
}
