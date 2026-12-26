import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';

/// After a few years the lists are long. Old Android tablets allow 999 values
/// in one query, and a query per row makes a page take many seconds.
void main() {
  const n = 1100;

  test('1100 fakturs and items load whole, each with its own lines', () async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    const now = '2026-01-01T08:00:00.000Z';
    final batch = db.batch()
      ..insert('stores', {
        'id': 's',
        'name': 'Store',
        'created_at': now,
        'updated_at': now,
      })
      ..insert('pos_customers', {
        'id': 'c',
        'name': 'Almaz',
        'created_at': now,
        'updated_at': now,
      })
      ..insert('bulk_customers', {
        'id': 'b',
        'added_by': 'x',
        'customer_id': 'c',
        'created_at': now,
        'updated_at': now,
      });
    for (var i = 0; i < n; i++) {
      batch
        ..insert('products', {
          'id': 'p$i',
          'name': 'Item $i',
          'code': 'C$i',
          'unit': 'pc',
          'selling_price_minor_units': 100,
          'created_at': now,
          'updated_at': now,
        })
        ..insert('store_inventory', {
          'id': 'i$i',
          'store_id': 's',
          'product_id': 'p$i',
          'on_hand_milliunits': 0,
          'reorder_milliunits': 1000,
          'created_at': now,
          'updated_at': now,
        })
        ..insert('bulk_orders', {
          'id': 'o$i',
          'order_no': i + 1,
          'customer_id': 'c',
          'store_id': 's',
          'status': 'OPEN',
          'archived_at': i < 100 ? now : null,
          'created_by': 'x',
          'created_at': now,
          'updated_at': now,
        });
      for (var k = 1; k <= 2; k++) {
        batch.insert('bulk_order_lines', {
          'id': 'l$i-$k',
          'order_id': 'o$i',
          'line_no': k,
          'product_id': 'p$i',
          'product_name_snapshot': 'Item $i',
          'unit_label': 'pc',
          'unit_factor_milliunits': 1000,
          'quantity_milliunits': 1000,
          'list_price_minor_units': i,
          'unit_price_minor_units': i,
          'created_at': now,
          'updated_at': now,
        });
      }
    }
    await batch.commit(noResult: true);

    final fakturs = SqfliteBulkOrderRepository(db);
    final all = await fakturs.list();
    expect(all, hasLength(n));
    for (final o in all) {
      expect(o.lines.map((l) => l.id), ['l${o.id.substring(1)}-1', 'l${o.id.substring(1)}-2']);
      expect(o.customerName, 'Almaz');
    }
    expect((await fakturs.listBulkCustomers()).single.openOrders, n - 100);
    expect(
      await SqfliteStockOperationsRepository(db).getLowStock(),
      hasLength(n),
    );
  });
}
