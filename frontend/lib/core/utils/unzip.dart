import 'unzip_web.dart' if (dart.library.io) 'unzip_io.dart' as impl;

Future<List<int>> gunzip(List<int> bytes) => impl.gunzip(bytes);
