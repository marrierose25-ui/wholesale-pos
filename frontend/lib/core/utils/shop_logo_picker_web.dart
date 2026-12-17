import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';

Future<Uint8List?> pickShopLogoBytes() async {
  final file = await openFile(
    acceptedTypeGroups: const [
      XTypeGroup(label: 'Images', extensions: ['jpg', 'jpeg', 'png', 'webp']),
    ],
  );
  if (file == null) return null;
  return file.readAsBytes();
}
