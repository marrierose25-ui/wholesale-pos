import 'dart:convert';

import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'package:pos_contracts/pos_contracts.dart';

import 'stock_projection.dart';
import 'sync_pull_applier.dart';

/// Throwing away a change the cloud refused. It never leaves this device half
/// there: either everything it did is taken back, or it stays.
const _unsafe = "This can't be taken back safely. Fix the cause and press Retry.";
const _onlyHere =
    'This record exists only on this device. Fix the cause and press Retry.';

/// Already taken back when the cloud refused it (see `undoRefused`).
const _takenBack = {
  SyncEntities.saleEdit,
  SyncEntities.purchaseEdit,
  SyncEntities.bulkOrderReserve,
  SyncEntities.salePickup,
  SyncEntities.bulkOrderPayment,
  SyncEntities.bulkOrderCancel,
  SyncEntities.bulkOrderTake,
  SyncEntities.picklistItem,
  SyncEntities.stockOperation,
  SyncEntities.salesmanReturn,
  'purchase_void',
};

/// Records the cloud may already hold in an older form.
const _records = {
  SyncEntities.product,
  SyncEntities.posCustomer,
  SyncEntities.store,
  SyncEntities.user,
  SyncEntities.shopProfile,
  SyncEntities.productCategory,
  SyncEntities.supplier,
  SyncEntities.productImage,
  SyncEntities.storeInventory,
  SyncEntities.bulkCustomer,
  SyncEntities.bulkCustomerPrice,
  SyncEntities.fakturCity,
  SyncEntities.picklist,
};

/// The setting that remembers the cloud has this record. Sent entries are
/// pruned from the outbox, so it cannot be asked.
String onCloudKey(String type, Object? id) => 'sent:$type:$id';

Future<bool> _onCloud(DatabaseExecutor db, String type, String id) async {
  final kept = await db.query(
    'settings',
    where: 'key = ?',
    whereArgs: [onCloudKey(type, id)],
  );
  if (kept.isNotEmpty) return true;
  final sent = await db.query(
    'sync_outbox',
    columns: ['id'],
    where: 'entity_type = ? AND entity_id = ? AND synced_at IS NOT NULL',
    whereArgs: [type, id],
    limit: 1,
  );
  return sent.isNotEmpty;
}

Future<List<String>> _ids(
  DatabaseExecutor db,
  String table,
  String column,
  String value,
) async => [
  for (final r in await db.query(
    table,
    columns: ['id'],
    where: '$column = ?',
    whereArgs: [value],
  ))
    r['id'] as String,
];

/// Whether the refused entry [row] can be thrown away, and the question to ask
/// (or why not).
Future<DiscardPreview> previewRefused(
  DatabaseExecutor db,
  Map<String, Object?> row,
) async {
  final type = row['entity_type'] as String;
  final id = row['entity_id'] as String;
  if (_takenBack.contains(type) || await _isFakturEdit(row)) {
    return const DiscardPreview.allowed(
      'This change was already taken back on this device. '
      'It will be removed from this list.',
    );
  }
  if (_records.contains(type)) {
    return await _onCloud(db, type, id)
        ? const DiscardPreview.allowed('This change will not be sent.')
        : const DiscardPreview.refused(_onlyHere);
  }
  if (type == SyncEntities.cashMovement) {
    final moved = await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: [id],
    );
    final amount = moved.isEmpty
        ? ''
        : ' of ${MoneyUtils.formatBr(moved.first['amount_minor_units'] as int)}';
    return DiscardPreview.allowed(
      'A Register entry$amount will be removed from this device.',
    );
  }
  if (type == SyncEntities.sale && !await _onCloud(db, type, id)) {
    final sale = await db.query('sales', where: 'id = ?', whereArgs: [id]);
    if (sale.isEmpty) {
      return const DiscardPreview.allowed('This entry will be removed.');
    }
    final number = sale.first['receipt_number'];
    final total = MoneyUtils.formatBr(sale.first['total_minor_units'] as int);
    final also = <String>[];
    for (final (table, one, many) in const [
      ('sale_revisions', 'edit', 'edits'),
      ('picklists', 'Warehouse list', 'Warehouse lists'),
      ('sale_pickups', 'hand-over', 'hand-overs'),
      ('void_requests', 'void request', 'void requests'),
    ]) {
      final n = (await _ids(db, table, 'sale_id', id)).length;
      if (n > 0) also.add('$n ${n == 1 ? one : many}');
    }
    return DiscardPreview.allowed(
      'Sale $number, $total, will be removed from this device. Its goods go '
      'back to stock and its money leaves the Register.'
      '${also.isEmpty ? '' : ' Also removed: ${also.join(', ')}.'}',
    );
  }
  return const DiscardPreview.refused(_unsafe);
}

Future<bool> _isFakturEdit(Map<String, Object?> row) async =>
    row['entity_type'] == SyncEntities.bulkOrder &&
    (jsonDecode(row['payload'] as String) as Map)['base_lines'] is List;

/// Throws the refused entry [row] away. Call [previewRefused] first.
Future<void> discardRefused(
  Transaction txn,
  Map<String, Object?> row,
  String userId,
) async {
  final type = row['entity_type'] as String;
  final id = row['entity_id'] as String;
  var what = '${type.replaceAll('_', ' ')} $id';
  if (type == SyncEntities.cashMovement) {
    final moved = await txn.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (moved.isNotEmpty) {
      what =
          'Register entry of '
          '${MoneyUtils.formatBr(moved.first['amount_minor_units'] as int)}';
    }
    await _delete(txn, 'cash_movement_photos', 'movement_id = ?', [id]);
    await _delete(txn, 'workers_pay_entries', 'id = ?', ['wp:pay:$id']);
    await _delete(txn, 'cash_movements', 'id = ?', [id]);
    await _delete(txn, 'sync_outbox', 'entity_id = ?', [id]);
  } else if (type == SyncEntities.sale && !await _onCloud(txn, type, id)) {
    final sale = await txn.query('sales', where: 'id = ?', whereArgs: [id]);
    if (sale.isNotEmpty) {
      what =
          'sale ${sale.first['receipt_number']}, '
          '${MoneyUtils.formatBr(sale.first['total_minor_units'] as int)}';
      await _removeSale(txn, id);
    }
    await _delete(txn, 'sync_outbox', 'entity_id = ?', [id]);
  }
  await _delete(txn, 'sync_outbox', 'id = ?', [row['id']]);
  await txn.insert('audit_logs', {
    'id': const Uuid().v4(),
    'user_id': userId,
    'action': 'SYNC_RECORD_DISCARDED',
    'details': 'Threw away a refused change: $what.',
    'created_at': DateTime.now().toIso8601String(),
  });
}

/// A sale the cloud never had, with everything that hangs on it.
Future<void> _removeSale(Transaction txn, String saleId) async {
  final lists = await _ids(txn, 'picklists', 'sale_id', saleId);
  final revisions = await _ids(txn, 'sale_revisions', 'sale_id', saleId);
  final parts = <String>{
    ...revisions,
    ...lists,
    for (final list in lists)
      ...await _ids(txn, 'picklist_items', 'picklist_id', list),
    ...await _ids(txn, 'sale_pickups', 'sale_id', saleId),
    ...await _ids(txn, 'void_requests', 'sale_id', saleId),
  };
  // A give between two stores and a ቀሪ እቃ refund move stock without naming
  // the sale: they name the list line or the refund.
  final operations = <String>{
    for (final part in parts)
      ...await _ids(txn, 'stock_operations', 'source_id', part),
  };
  final moved = [
    ...await txn.query(
      'stock_movements',
      where: 'sale_id = ?',
      whereArgs: [saleId],
    ),
    for (final operation in operations)
      ...await txn.query(
        'stock_movements',
        where: 'operation_id = ? AND sale_id IS NULL',
        whereArgs: [operation],
      ),
  ];
  operations.addAll([
    for (final m in moved)
      if (m['operation_id'] != null) m['operation_id'] as String,
  ]);

  for (final list in lists) {
    await _delete(txn, 'picklist_items', 'picklist_id = ?', [list]);
  }
  await _delete(txn, 'picklists', 'sale_id = ?', [saleId]);
  for (final table in const [
    'sale_pickups',
    'sale_payment_changes',
    'sale_revisions',
    'void_requests',
  ]) {
    await _delete(txn, table, 'sale_id = ?', [saleId]);
  }
  for (final refund in [saleId, ...revisions]) {
    await _delete(txn, 'credit_repayments', 'id = ?', ['refund:$refund']);
  }
  await _delete(txn, 'inventory_stock_adjustments', 'sale_id = ?', [saleId]);
  await _delete(txn, 'inventory_sync_conflicts', 'sale_id = ?', [saleId]);
  await _delete(txn, 'stock_movements', 'sale_id = ?', [saleId]);
  for (final id in operations) {
    await _delete(txn, 'stock_movements', 'operation_id = ?', [id]);
    await _delete(txn, 'stock_operations', 'id = ?', [id]);
  }
  for (final table in const ['sale_payments', 'sale_items']) {
    await _delete(txn, table, 'sale_id = ?', [saleId]);
  }
  await _delete(txn, 'sales', 'id = ?', [saleId]);
  for (final id in {...parts, ...operations}) {
    await _delete(txn, 'sync_outbox', 'entity_id = ?', [id]);
  }

  for (final (store, product) in {
    for (final m in moved)
      (m['store_id'] as String, m['product_id'] as String),
  }) {
    await recomputeProjectedStock(txn, store, product);
  }
  // The average cost comes back with the cloud's products.
  await _delete(txn, 'settings', 'key = ?', [
    CloudSyncPuller.cursorKeyFor('products'),
  ]);
}

/// Some of these tables refuse deletes; the guard is put back at once.
Future<void> _delete(
  Transaction txn,
  String table,
  String where,
  List<Object?> args,
) async {
  final guards = await txn.query(
    'sqlite_master',
    columns: ['name', 'sql'],
    where: "type = 'trigger' AND tbl_name = ? AND sql LIKE '%BEFORE DELETE%'",
    whereArgs: [table],
  );
  for (final g in guards) {
    await txn.execute('DROP TRIGGER ${g['name']}');
  }
  await txn.delete(table, where: where, whereArgs: args);
  for (final g in guards) {
    await txn.execute(g['sql'] as String);
  }
}
