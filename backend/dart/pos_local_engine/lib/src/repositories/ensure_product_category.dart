import 'package:sqflite/sqflite.dart';

import '../sync/sync_outbox.dart';

Future<void> ensureProductCategory(DatabaseExecutor db, String? category) async {
  final name = category?.trim() ?? '';
  if (name.isEmpty) return;
  final existing = await db.rawQuery(
    'SELECT id FROM product_categories WHERE lower(name) = lower(?) LIMIT 1',
    [name],
  );
  if (existing.isNotEmpty) return;
  final now = DateTime.now().toUtc().toIso8601String();
  final row = {
    'id': 'category:${name.toLowerCase()}',
    'name': name, 'archived': 0, 'created_at': now, 'updated_at': now,
  };
  await db.insert('product_categories', row);
  await SyncOutbox.upsert(db, entityType: 'product_category',
    entityId: row['id'] as String, payload: {'product_category': row});
}
