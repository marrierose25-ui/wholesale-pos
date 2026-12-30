import 'save_text_file_io.dart'
    if (dart.library.js_interop) 'save_text_file_web.dart'
    as impl;

/// Downloads a text file in a browser; shares it on an iPhone or iPad. Call it
/// straight from a press, or the browser refuses. False when it was cancelled.
Future<bool> saveTextFile(List<String> parts, String fileName) =>
    impl.saveTextFile(parts, fileName);
