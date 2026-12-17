import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:image_picker/image_picker.dart';

import 'shop_logo_picker.dart' show shopLogoUsesCamera;

Future<Uint8List?> pickShopLogoBytes() async {
  if (shopLogoUsesCamera) {
    final picked = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: 1024,
      maxHeight: 1024,
    );
    if (picked == null) return null;
    return picked.readAsBytes();
  }
  final file = await openFile(
    acceptedTypeGroups: const [
      XTypeGroup(label: 'Images', extensions: ['jpg', 'jpeg', 'png', 'webp']),
    ],
  );
  if (file == null) return null;
  return file.readAsBytes();
}
