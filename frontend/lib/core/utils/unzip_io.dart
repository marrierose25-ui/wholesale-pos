import 'dart:io' show gzip;

Future<List<int>> gunzip(List<int> bytes) async => gzip.decode(bytes);
