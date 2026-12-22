import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

import 'shop_logo_picker_io.dart'
    if (dart.library.js_interop) 'shop_logo_picker_web.dart'
    as impl;

/// Maximum logo payload accepted after resize (200 KB of base64).
const int shopLogoMaxBytes = 200 * 1024;

/// Picks an image, resizes it to at most 512 px on the long side and returns
/// base64 PNG bytes. Returns null when the user cancels. Throws an [Exception]
/// when the resized PNG is larger than [shopLogoMaxBytes].
Future<String?> pickShopLogo() async {
  final Uint8List? raw = await impl.pickShopLogoBytes();
  if (raw == null) return null;
  final decoded = img.decodeImage(raw);
  if (decoded == null) throw Exception('Could not read that image.');
  final oriented = img.bakeOrientation(decoded);
  const maxSide = 512;
  final int w = oriented.width;
  final int h = oriented.height;
  img.Image resized;
  if (w <= maxSide && h <= maxSide) {
    resized = oriented;
  } else if (w >= h) {
    resized = img.copyResize(oriented, width: maxSide);
  } else {
    resized = img.copyResize(oriented, height: maxSide);
  }
  final png = Uint8List.fromList(img.encodePng(resized));
  final base64Png = base64Encode(png);
  if (base64Png.length > shopLogoMaxBytes) {
    throw Exception('Logo is larger than 200 KB after resizing.');
  }
  return base64Png;
}

/// Whether the platform picker offers the camera (unused here; logo comes from
/// files or the gallery).
bool get shopLogoUsesCamera =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
