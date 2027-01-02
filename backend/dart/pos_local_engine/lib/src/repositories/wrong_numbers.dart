import 'package:sqflite/sqflite.dart';

/// The records on this device that do not add up, one sentence each, at most
/// 100 of a kind. The server asks the same of its own records (`pos_wrong_numbers`).
Future<List<String>> findWrongNumbers(DatabaseExecutor db) async {
  String money(Object? cents) => ((cents as num) / 100).toStringAsFixed(2);
  String amount(Object? milli) =>
      '${(milli as num) / 1000}'.replaceFirst(RegExp(r'\.0$'), '');
  Future<List<String>> ask(
    String sql,
    String Function(Map<String, Object?> r) line,
  ) async => [for (final r in await db.rawQuery('$sql LIMIT 100')) line(r)];
  const sold =
      '(i.billing_quantity_milliunits '
      '* COALESCE(i.unit_factor_milliunits, 1000) + 500) / 1000';
  const inSmall =
      "(CASE WHEN p.unit = SUBSTR(i.quantity_text, INSTR(i.quantity_text, ' ') "
      '+ 1) THEN COALESCE(i.unit_factor_milliunits, 1000) ELSE 1000 END)';
  return [
    ...await ask(
      '''
      SELECT s.receipt_number AS nr, s.total_minor_units AS total,
             SUM(i.line_total_minor_units) AS other
        FROM sales s JOIN sale_items i ON i.sale_id = s.id
       GROUP BY s.id
      -- A discount is in the lines, or only on the sale.
      HAVING other NOT IN (total, total + s.discount_minor_units)''',
      (r) => 'Sale ${r['nr']}: its items make ${money(r['other'])}, '
          'the sale says ${money(r['total'])}.',
    ),
    ...await ask(
      '''
      SELECT s.receipt_number AS nr, s.total_minor_units AS total,
             SUM(p.amount_minor_units) AS other
        FROM sales s JOIN sale_payments p ON p.sale_id = s.id
       GROUP BY s.id HAVING other <> total''',
      (r) => 'Sale ${r['nr']}: ${money(r['other'])} was paid, '
          'the sale says ${money(r['total'])}.',
    ),
    ...await ask(
      '''
      SELECT s.receipt_number AS nr, i.product_name_snapshot AS name,
             $sold AS sold, k.gone
        FROM (SELECT sale_item_id, SUM(CASE WHEN kind = 'UNDO_PICKUP'
                     THEN -quantity_milliunits ELSE quantity_milliunits END)
                     AS gone
                FROM sale_pickups GROUP BY sale_item_id) k
        JOIN sale_items i ON i.id = k.sale_item_id
        JOIN sales s ON s.id = i.sale_id
       WHERE k.gone > $sold''',
      (r) => 'Sale ${r['nr']}, ${r['name']}: ${amount(r['gone'])} left '
          'ቀሪ እቃ, only ${amount(r['sold'])} were sold.',
    ),
    // More was given before the sale shrank, or its store uses no lists now:
    // both are right.
    ...await ask(
      '''
      SELECT nr, name, sold, asked FROM (
        SELECT s.receipt_number AS nr, i.product_name_snapshot AS name,
               i.stock_store_id AS store, $sold AS sold,
               MAX(l.status = 'PENDING') AS waiting,
               SUM(p.requested_qty * $inSmall / p.qty_scale) AS asked,
               SUM(p.taken_qty * $inSmall / p.qty_scale) AS given
          FROM picklists l
          JOIN sales s ON s.id = l.sale_id
          JOIN picklist_items p ON p.picklist_id = l.id AND p.deleted_at IS NULL
          JOIN sale_items i ON i.sale_id = s.id
               AND i.id IN (p.sale_item_id, REPLACE(p.id, 'auto:', ''))
         WHERE l.deleted_at IS NULL AND s.status <> 'VOIDED'
           AND s.collect_later = 0
         GROUP BY i.id)
       WHERE waiting = 1 AND asked <> sold
         AND NOT (given = asked AND asked > sold)
         AND NOT EXISTS (SELECT 1 FROM stores WHERE id = store
               AND NOT (auto_picklist AND pos_direct_deduction))''',
      (r) => 'Sale ${r['nr']}, ${r['name']}: Warehouse gets '
          '${amount(r['asked'])}, sold were ${amount(r['sold'])} '
          '(smallest unit).',
    ),
    // The same sum as recomputeProjectedStock.
    ...await ask(
      '''
      SELECT * FROM (
        SELECT p.name AS name, t.name AS store, i.on_hand_milliunits AS now,
               MAX(0, i.cloud_on_hand_milliunits + COALESCE((
                 SELECT SUM(CASE WHEN m.kind IN ('SALE_DEDUCTION',
                     'ADJUSTMENT_OUT', 'TRANSFER_OUT', 'STOCKTAKE_OUT')
                   THEN -m.quantity_milliunits ELSE m.quantity_milliunits END)
                   FROM stock_movements m
                  WHERE m.store_id = i.store_id AND m.product_id = i.product_id
                    AND m.status = 'PENDING' AND m.cloud_seq IS NULL), 0)
               - COALESCE((SELECT SUM(c.requested_milliunits)
                   FROM inventory_sync_conflicts c
                  WHERE c.store_id = i.store_id AND c.product_id = i.product_id
                    AND c.status = 'OPEN' AND c.kind = 'SALE_DEDUCTION'), 0))
               AS other
          FROM store_inventory i
          JOIN products p ON p.id = i.product_id
          JOIN stores t ON t.id = i.store_id
         WHERE i.deleted_at IS NULL)
       WHERE now <> other''',
      (r) => '${r['name']} in ${r['store']}: the stock says '
          '${amount(r['now'])}, what went in and out makes '
          '${amount(r['other'])}.',
    ),
  ];
}
