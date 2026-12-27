import 'package:pos_contracts/pos_contracts.dart';
import 'package:sqflite/sqflite.dart';

/// Visible stock for one store/product pair = the cloud-authoritative
/// baseline (`cloud_on_hand_milliunits`) + this till's PENDING movements the
/// cloud has not sequenced yet + open rejected-sale reservations.
///
/// A projection below zero is shown as zero (the non-negative stock rule),
/// but never silently: the clamp is logged with the pair so a divergence
/// from the cloud can be traced (INV-04).
Future<void> recomputeProjectedStock(
  DatabaseExecutor txn,
  String storeId,
  String productId,
) async {
  final stock = await txn.query(
    'store_inventory',
    columns: const ['id', 'cloud_on_hand_milliunits'],
    where: 'store_id = ? AND product_id = ?',
    orderBy: 'deleted_at IS NOT NULL',
    whereArgs: [storeId, productId],
    limit: 1,
  );
  if (stock.isEmpty) {
    throw StateError('Cannot project stock for a missing stock association.');
  }
  final pending = await txn.rawQuery(
    '''
    SELECT COALESCE(SUM(
      CASE WHEN kind IN (
        'SALE_DEDUCTION', 'ADJUSTMENT_OUT', 'TRANSFER_OUT', 'STOCKTAKE_OUT')
        THEN -quantity_milliunits ELSE quantity_milliunits END
    ), 0) AS delta
    FROM stock_movements
    WHERE store_id = ? AND product_id = ?
      AND status = 'PENDING' AND cloud_seq IS NULL
    ''',
    [storeId, productId],
  );
  final conflicts = await txn.rawQuery(
    '''
    SELECT COALESCE(SUM(
      CASE WHEN kind = 'SALE_DEDUCTION'
        THEN -requested_milliunits ELSE 0 END
    ), 0) AS delta
    FROM inventory_sync_conflicts
    WHERE store_id = ? AND product_id = ? AND status = 'OPEN'
    ''',
    [storeId, productId],
  );
  int asInt(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);
  final projected =
      asInt(stock.single['cloud_on_hand_milliunits']) +
      asInt(pending.single['delta']) +
      asInt(conflicts.single['delta']);
  if (projected < 0) {
    AppLogger.warn(
      'Stock projection below zero for product $productId in store '
      '$storeId ($projected milliunits); showing 0. Local pending stock '
      'work exceeds what the cloud holds.',
    );
  }
  await txn.update(
    'store_inventory',
    {
      'on_hand_milliunits': projected < 0 ? 0 : projected,
      'updated_at': DateTime.now().toIso8601String(),
    },
    where: 'id = ?',
    whereArgs: [stock.single['id']],
  );
}

/// Sets every local, not-yet-sequenced movement of stock operation
/// [operationId] to [status] (`REJECTED` when the cloud refused the
/// operation, `PENDING` when it is offered again) and re-projects each
/// affected pair. Movements the cloud already sequenced are never touched.
Future<void> setStockOperationMovementsStatus(
  DatabaseExecutor txn,
  String operationId, {
  required String from,
  required String to,
}) async {
  final rows = await txn.query(
    'stock_movements',
    columns: const ['store_id', 'product_id'],
    where: 'operation_id = ? AND status = ? AND cloud_seq IS NULL',
    whereArgs: [operationId, from],
  );
  if (rows.isEmpty) return;
  await txn.update(
    'stock_movements',
    {'status': to},
    where: 'operation_id = ? AND status = ? AND cloud_seq IS NULL',
    whereArgs: [operationId, from],
  );
  final pairs = {
    for (final r in rows) '${r['store_id']}|${r['product_id']}',
  };
  for (final pair in pairs) {
    final parts = pair.split('|');
    await recomputeProjectedStock(txn, parts[0], parts[1]);
  }
}
