import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// The Response reads while the blob is written, so a big file can't wait on itself.
Future<List<int>> gunzip(List<int> bytes) async {
  final zipped = web.Blob([Uint8List.fromList(bytes).toJS].toJS);
  final stream = zipped.stream().pipeThrough(
    web.DecompressionStream('gzip') as web.ReadableWritablePair,
  );
  final buffer = await web.Response(stream).arrayBuffer().toDart;
  return buffer.toDart.asUint8List();
}
