import 'package:sqflite/sqflite.dart';

/// The child rows of many [parents], grouped by [column], in the order [sql]
/// gives them. [sql] gets the `?, ?` list for its `IN (...)`.
///
/// One query per 500 parents, never one per parent: after three years a list
/// holds thousands, and one by one they took the page half a minute. 500 also
/// stays under the 999 values old Android versions allow in one query.
Future<Map<Object?, List<Map<String, Object?>>>> rowsByParent(
  DatabaseExecutor db,
  Iterable<Object?> parents, {
  required String column,
  required String Function(String marks) sql,
}) async {
  final all = parents.toList();
  final grouped = <Object?, List<Map<String, Object?>>>{};
  for (var i = 0; i < all.length; i += 500) {
    final part = all.skip(i).take(500).toList();
    final marks = List.filled(part.length, '?').join(',');
    for (final row in await db.rawQuery(sql(marks), part)) {
      (grouped[row[column]] ??= []).add(row);
    }
  }
  return grouped;
}
