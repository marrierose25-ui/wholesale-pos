import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:printing/printing.dart';

const printsFromShareSheet = false;

Future<bool> savePdfFile(Uint8List bytes, String fileName) async {
  if (defaultTargetPlatform == TargetPlatform.windows) {
    final location = await getSaveLocation(
      suggestedName: fileName,
      acceptedTypeGroups: const [
        XTypeGroup(label: 'PDF', extensions: ['pdf']),
      ],
    );
    if (location == null) return false;
    await XFile.fromData(
      bytes,
      mimeType: 'application/pdf',
      name: fileName,
    ).saveTo(location.path);
    return true;
  }
  await Printing.sharePdf(bytes: bytes, filename: fileName);
  return true;
}
