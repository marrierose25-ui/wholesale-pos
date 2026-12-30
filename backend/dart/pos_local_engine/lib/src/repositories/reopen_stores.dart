import 'package:sqflite/sqflite.dart';

import 'stock_posting.dart';

/// Restore stores referenced by a sale before returning or editing its goods.
Future<void> reopenStoresOfSale(
  DatabaseExecutor txn,
  String saleId,
  String actorId,
) async {
  final stores = await txn.rawQuery(
    '''
    SELECT DISTINCT s.id, s.name, s.deleted_at FROM stores s JOIN (
      SELECT stock_store_id AS id FROM sale_items WHERE sale_id = ?
      UNION SELECT store_id AS id FROM stock_movements WHERE sale_id = ?
    ) used ON used.id = s.id WHERE s.deleted_at IS NOT NULL
  ''',
    [saleId, saleId],
  );
  for (final store in stores) {
    final id = store['id'] as String;
    var name = store['name'] as String;
    final conflict = await txn.query(
      'stores',
      columns: ['id'],
      where: 'LOWER(TRIM(name)) = LOWER(TRIM(?)) AND deleted_at IS NULL',
      whereArgs: [name],
      limit: 1,
    );
    if (conflict.isNotEmpty)
      name = '$name ${id.substring(0, id.length < 4 ? id.length : 4)}';
    final now = DateTime.now().toIso8601String();
    await txn.update(
      'stores',
      {'name': name, 'deleted_at': null, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [id],
    );
    await txn.update(
      'store_inventory',
      {'deleted_at': null, 'updated_at': now},
      where: 'store_id = ? AND deleted_at = ?',
      whereArgs: [id, store['deleted_at']],
    );
    await StockPosting().audit(
      txn,
      actorId,
      'STORE_REOPENED',
      'Store "$name" is back, because goods of an old sale came back to it.',
    );
  }
}
