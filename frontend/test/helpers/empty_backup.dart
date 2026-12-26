import 'package:pos_local_engine/pos_local_engine.dart';

/// A backup file of this version with nothing in it but [rows].
Map<String, dynamic> backupWith(Map<String, List<dynamic>> rows) => {
  'exported_at': DateTime.now().toIso8601String(),
  'version': LocalDatabase.schemaVersion,
  for (final table in DataExporter.tables) table: <dynamic>[],
  ...rows,
};
