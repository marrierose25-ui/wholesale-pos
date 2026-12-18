import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SqfliteSaleRepository repo;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repo = SqfliteSaleRepository(db);
    final now = '2026-12-17T09:00:00.000';
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'dev1',
      'name': 'Till',
      'platform': 'android',
    });
    await db.insert('shifts', {
      'id': 'sh1',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'st1',
      'name': 'Main',
      'code': 'MAIN',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'p1',
      'name': 'Sugar',
      'code': 'SUG',
      'unit': 'Karton',
      'selling_price_minor_units': 10000,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'si1',
      'store_id': 'st1',
      'product_id': 'p1',
      'on_hand_milliunits': 10000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('sales', {
      'id': 's1',
      'receipt_number': 'REC-1',
      'cashier_id': 'owner',
      'device_id': 'dev1',
      'shift_id': 'sh1',
      'payment_method': 'CASH',
      'subtotal_minor_units': 10000,
      'discount_minor_units': 0,
      'total_minor_units': 10000,
      'amount_paid_minor_units': 10000,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'created_at': now,
    });
    await db.insert('sale_items', {
      'id': 'si1',
      'sale_id': 's1',
      'product_id': 'p1',
      'stock_store_id': 'st1',
      'product_name_snapshot': 'Sugar',
      'unit_price_snapshot_minor_units': 10000,
      'quantity_text': '1',
      'billing_quantity_milliunits': 1000,
      'unit_factor_milliunits': 1000,
      'line_discount_minor_units': 0,
      'line_total_minor_units': 10000,
    });
    await db.insert('sale_payments', {
      'id': 'sp1',
      'sale_id': 's1',
      'method': 'CASH',
      'amount_minor_units': 10000,
      'created_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  SaleEdit edit({
    int expectedRevision = 0,
    int quantityMilliunits = 2000,
    int cash = 20000,
  }) => SaleEdit(
    saleId: 's1',
    expectedRevision: expectedRevision,
    kind: 'ITEMS',
    newLines: [
      SaleEditLine(
        productId: 'p1',
        unitIndex: 0,
        quantityMilliunits: quantityMilliunits,
        unitPriceMinorUnits: 10000,
      ),
    ],
    newPayments: SalePaymentSplit(cash: cash, bank: 0, loan: 0),
  );

  test('an edit rewrites lines, totals, payment deltas and stock', () async {
    await repo.editSale(edit(), userId: 'owner');

    final sale = await db.query('sales', where: 'id = ?', whereArgs: ['s1']);
    expect(sale.first['total_minor_units'], 20000);
    expect(sale.first['edit_count'], 1);
    expect(sale.first['edited_at'], isNotNull);

    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['si1'],
    );
    expect(stock.first['on_hand_milliunits'], 9000);

    final changes = await db.query('sale_payment_changes');
    expect(changes.length, 1);
    expect(changes.first['method'], 'CASH');
    expect(changes.first['delta_minor_units'], 10000);

    final revisions = await db.query('sale_revisions');
    expect(revisions.length, 1);
    expect(revisions.first['revision_no'], 1);
    expect(revisions.first['before_json'], contains('10000'));
    expect(revisions.first['after_json'], contains('20000'));

    final outbox = await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: ['sale_edit'],
    );
    expect(outbox.length, 1);
  });

  test('a stale revision is refused', () async {
    await expectLater(
      repo.editSale(edit(expectedRevision: 7), userId: 'owner'),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('changed on another device'),
        ),
      ),
    );
    final sale = await db.query('sales', where: 'id = ?', whereArgs: ['s1']);
    expect(sale.first['edit_count'], 0);
  });

  test('a voided sale cannot be edited', () async {
    await db.update(
      'sales',
      {'status': 'VOIDED'},
      where: 'id = ?',
      whereArgs: ['s1'],
    );
    await expectLater(
      repo.editSale(edit(), userId: 'owner'),
      throwsA(
        isA<Exception>().having(
          (e) => e.toString(),
          'message',
          contains('already voided'),
        ),
      ),
    );
  });

  test('an edit that would go below zero stock is refused', () async {
    await expectLater(
      repo.editSale(
        edit(quantityMilliunits: 20000, cash: 200000),
        userId: 'owner',
      ),
      throwsA(isA<Exception>()),
    );
    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['si1'],
    );
    expect(stock.first['on_hand_milliunits'], 10000);
  });
}
