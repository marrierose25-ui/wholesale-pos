import 'unzip_io.dart' if (dart.library.js_interop) 'unzip_web.dart' as impl;

Future<List<int>> gunzip(List<int> bytes) => impl.gunzip(bytes);
