import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Android brings its own SQLite: 3.9 on Android 7, 3.22 on Android 10, 3.32 on
/// Android 13. The tests run on a new one, so words that the old ones can not
/// read go unnoticed here and stop the app there (found Dec 26 2026).
void main() {
  final tooNew = {
    'ON CONFLICT ... DO (3.24, Android 11)': RegExp(
      r'ON CONFLICT\s*(\([^)]*\))?\s*DO\b',
    ),
    'RETURNING (3.35, Android 14)': RegExp(r'\bRETURNING\b'),
    'OVER () (3.28, Android 11)': RegExp(r'\bOVER\s*\('),
    'NULLS FIRST or LAST (3.30, Android 12)': RegExp(r'\bNULLS (FIRST|LAST)\b'),
    'RENAME COLUMN (3.25, Android 11)': RegExp(r'\bRENAME COLUMN\b'),
    'IIF () (3.32, Android 12)': RegExp(r'\bIIF\s*\('),
    'json functions (Android 14)': RegExp(r'\bjson_\w+\s*\('),
  };

  test('no SQL that an older Android can not read', () {
    final found = <String>[];
    for (final file in Directory(
      '../backend/dart/pos_local_engine/lib',
    ).listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final code = file
          .readAsLinesSync()
          .where((l) => !l.trimLeft().startsWith('//'))
          .join('\n');
      for (final MapEntry(key: what, value: words) in tooNew.entries) {
        if (words.hasMatch(code)) found.add('${file.path}: $what');
      }
    }
    expect(found, isEmpty);
  });
}
