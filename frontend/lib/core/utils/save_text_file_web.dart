import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../printing/save_pdf.dart' show printsFromShareSheet;

Future<bool> saveTextFile(List<String> parts, String fileName) async {
  final file = web.File(
    [for (final part in parts) part.toJS].toJS,
    fileName,
    web.FilePropertyBag(type: 'application/json'),
  );
  if (printsFromShareSheet) {
    try {
      await web.window.navigator
          .share(web.ShareData(files: [file].toJS))
          .toDart;
      return true;
    } catch (error) {
      if ('$error'.contains('AbortError')) return false;
      rethrow;
    }
  }
  final url = web.URL.createObjectURL(file);
  web.HTMLAnchorElement()
    ..href = url
    ..download = fileName
    ..click();
  // The download still reads it for a moment.
  Future<void>.delayed(
    const Duration(minutes: 1),
    () => web.URL.revokeObjectURL(url),
  );
  return true;
}
