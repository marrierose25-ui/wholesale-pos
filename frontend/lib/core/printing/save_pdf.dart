import 'dart:typed_data';

import 'save_pdf_io.dart'
    if (dart.library.js_interop) 'save_pdf_web.dart'
    as impl;

/// Saves PDF bytes on Windows (save dialog) and shares them on Android/web.
/// Returns true when the file was written or shared, false when the user
/// cancelled the save dialog.
Future<bool> savePdfFile(Uint8List bytes, String fileName) =>
    impl.savePdfFile(bytes, fileName);
