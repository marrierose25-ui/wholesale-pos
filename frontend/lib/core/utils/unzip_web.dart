import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

Future<List<int>> gunzip(List<int> bytes) async {
  final stream = web.DecompressionStream('gzip');
  final writer = stream.writable.getWriter();
  await writer.write(Uint8List.fromList(bytes).toJS).toDart;
  await writer.close().toDart;
  final reader = stream.readable.getReader() as web.ReadableStreamDefaultReader;
  final chunks = <int>[];
  while (true) {
    final result = await reader.read().toDart;
    if (result.done) break;
    final value = result.value;
    if (value != null) {
      chunks.addAll((value as JSUint8Array).toDart);
    }
  }
  return chunks;
}
