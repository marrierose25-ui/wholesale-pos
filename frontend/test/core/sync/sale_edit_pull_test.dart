import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// R3-B: a sale edited on another device reaches this one through the pulled
/// sale_revisions feed. Device B's copy of the sale is rewritten from the
/// revision's after_json — new lines, new payments, recomputed totals, the
/// Edited stamp — while the stock difference is NOT posted again here (it
/// arrives through the pulled stock movements the server already recorded).
void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'd-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'sh-1',
      'cashier_id': 'owner-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Flour',
      'code': 'FL',
      'unit': 'piece',
      'selling_price_minor_units': 10000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'inv-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 10000,
      'reorder_milliunits': 0,
      'created_at': now,
      'updated_at': now,
    });
    // A completed one-unit sale, as device A created it before the edit.
    await db.insert('sales', {
      'id': 'sale-1',
      'receipt_number': 'REC-1',
      'cashier_id': 'owner-1',
      'device_id': 'd-1',
      'shift_id': 'sh-1',
      'payment_method': 'CASH',
      'subtotal_minor_units': 10000,
      'discount_minor_units': 0,
      'total_minor_units': 10000,
      'amount_paid_minor_units': 10000,
      'change_minor_units': 0,
      'status': 'COMPLETED',
      'edit_count': 0,
      'created_at': now,
    });
    await db.insert('sale_items', {
      'id': 'item-1',
      'sale_id': 'sale-1',
      'product_id': 'prod-1',
      'stock_store_id': 'store-1',
      'product_name_snapshot': 'Flour',
      'unit_price_snapshot_minor_units': 10000,
      'quantity_text': '1',
      'billing_quantity_milliunits': 1000,
      'unit_factor_milliunits': 1000,
      'line_discount_minor_units': 0,
      'line_total_minor_units': 10000,
    });
    await db.insert('sale_payments', {
      'id': 'pay-1',
      'sale_id': 'sale-1',
      'method': 'CASH',
      'amount_minor_units': 10000,
      'created_at': now,
    });
  });

  tearDown(() async => db.close());

  Map<String, Object?> revisionRow() => {
    'id': 'rev-1',
    'sale_id': 'sale-1',
    'revision_no': 1,
    'edited_by': 'owner-1',
    'edited_at': '2026-12-17T12:00:00+00:00',
    'kind': 'ITEMS',
    'note': 'customer returned half',
    // PostgREST hands jsonb over decoded — not as TEXT.
    'before_json': {
      'lines': [
        {
          'id': 'item-1',
          'product_id': 'prod-1',
          'billing_quantity_milliunits': 1000,
          'unit_price_snapshot_minor_units': 10000,
        },
      ],
      'payments': [
        {'method': 'CASH', 'amount_minor_units': 10000},
      ],
      'totals': {'subtotal': 10000, 'discount': 0, 'total': 10000},
    },
    'after_json': {
      'lines': [
        {
          'id': 'item-2',
          'sale_id': 'sale-1',
          'product_id': 'prod-1',
          'stock_store_id': 'store-1',
          'product_name_snapshot': 'Flour',
          'unit_price_snapshot_minor_units': 10000,
          'quantity_text': '0.5',
          'billing_quantity_milliunits': 500,
          'unit_factor_milliunits': 1000,
          'line_discount_minor_units': 0,
          'line_total_minor_units': 5000,
          'unit_cost_mm': null,
        },
      ],
      'payments': [
        {
          'id': 'pay-2',
          'sale_id': 'sale-1',
          'method': 'CASH',
          'amount_minor_units': 5000,
          'created_at': '2026-12-17T12:00:00+00:00',
        },
      ],
      'totals': {'subtotal': 5000, 'discount': 0, 'total': 5000},
    },
  };

  Map<String, Object?> changeRow() => {
    'id': 'chg-1',
    'sale_id': 'sale-1',
    'revision_id': 'rev-1',
    'method': 'CASH',
    'delta_minor_units': -5000,
    'created_at': '2026-12-17T12:00:00+00:00',
    'user_id': 'owner-1',
  };

  SyncPullResult page() => SyncPullResult(
    changes: {
      'sale_revisions': [revisionRow()],
      'sale_payment_changes': [changeRow()],
    },
  );

  test('two cash rows an older version left become the cloud\'s one', () async {
    await db.insert('sale_payments', {
      'id': 'cloud-pay',
      'sale_id': 'sale-1',
      'method': 'CASH',
      'amount_minor_units': 10000,
      'created_at': '2026-12-17T10:00:00',
    });
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'sale_payments': [
            {
              'id': 'cloud-pay',
              'sale_id': 'sale-1',
              'method': 'CASH',
              'amount_minor_units': 10000,
              'created_at': '2026-12-17T10:00:00+00:00',
            },
          ],
        },
      ),
    );
    expect((await db.query('sale_payments')).single['id'], 'cloud-pay');
  });

  test('a pulled rewrite replaces lines, payments and totals', () async {
    final report = await SyncPullApplier(db).apply(page());
    // One revision row + one payment-change row.
    expect(report.saleRevisions, 2);

    final items = await db.query(
      'sale_items',
      where: 'sale_id = ?',
      whereArgs: ['sale-1'],
    );
    expect(items, hasLength(1));
    expect(items.single['id'], 'item-2');
    expect(items.single['billing_quantity_milliunits'], 500);
    expect(items.single['line_total_minor_units'], 5000);

    final payments = await db.query(
      'sale_payments',
      where: 'sale_id = ?',
      whereArgs: ['sale-1'],
    );
    expect(payments, hasLength(1));
    expect(payments.single['id'], 'pay-2');
    expect(payments.single['amount_minor_units'], 5000);

    final sale = await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: ['sale-1'],
      limit: 1,
    );
    expect(sale.single['total_minor_units'], 5000);
    expect(sale.single['amount_paid_minor_units'], 5000);
    expect(sale.single['payment_method'], 'CASH');
    expect(sale.single['edit_count'], 1);
    expect(sale.single['edited_at'], isNotNull);

    // The ledger rows landed too.
    expect(
      await db.query('sale_revisions', where: 'id = ?', whereArgs: ['rev-1']),
      hasLength(1),
    );
    expect(
      await db.query(
        'sale_payment_changes',
        where: 'id = ?',
        whereArgs: ['chg-1'],
      ),
      hasLength(1),
    );

    // No stock double-posting: the inventory row is untouched by the
    // rewrite — the adjustment arrives through the pulled stock movements.
    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['inv-1'],
      limit: 1,
    );
    expect(stock.single['on_hand_milliunits'], 10000);
  });

  test('a replayed page changes nothing', () async {
    await SyncPullApplier(db).apply(page());
    await SyncPullApplier(db).apply(page());

    expect(
      await db.query('sale_revisions', where: 'id = ?', whereArgs: ['rev-1']),
      hasLength(1),
    );
    final sale = await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: ['sale-1'],
      limit: 1,
    );
    expect(sale.single['edit_count'], 1);
    expect(sale.single['total_minor_units'], 5000);
    final stock = await db.query(
      'store_inventory',
      where: 'id = ?',
      whereArgs: ['inv-1'],
      limit: 1,
    );
    expect(stock.single['on_hand_milliunits'], 10000);
  });

  test('a revision the device already has is skipped, not rewound', () async {
    // Device B made revision 1 itself: its edit_count is already 1, so a
    // delayed pull of the same revision must not rewrite anything.
    await db.update(
      'sales',
      {'edit_count': 1, 'edited_at': '2026-12-17T12:00:00+00:00'},
      where: 'id = ?',
      whereArgs: ['sale-1'],
    );
    final report = await SyncPullApplier(db).apply(page());
    // Changed (Dec 2026): a sale pulled after its edit already counts the
    // edit, so the revision itself was lost. Now it lands beside its payment
    // change (2); the lines and totals still stay as they are.
    expect(report.saleRevisions, 2);

    final items = await db.query(
      'sale_items',
      where: 'sale_id = ?',
      whereArgs: ['sale-1'],
    );
    expect(items.single['id'], 'item-1');
    expect(items.single['billing_quantity_milliunits'], 1000);
    final sale = await db.query(
      'sales',
      where: 'id = ?',
      whereArgs: ['sale-1'],
      limit: 1,
    );
    expect(sale.single['total_minor_units'], 10000);
  });

  test('an approved void on a pulled cash movement lands as data', () async {
    final page = SyncPullResult(
      changes: {
        'cash_movements': [
          {
            'id': 'cm-1',
            'shift_id': 'sh-1',
            'type': 'DEPOSIT',
            'amount_minor_units': 2000,
            'reason': 'owner deposit',
            'created_at': '2026-12-17T10:00:00+00:00',
            'user_id': 'owner-1',
            'void_status': 'APPROVED',
            'void_reason': 'wrong note',
            'void_requested_by': 'owner-1',
            'void_requested_at': '2026-12-17T11:00:00+00:00',
            'voided_by': 'owner-1',
            'voided_at': '2026-12-17T11:05:00+00:00',
          },
        ],
      },
    );
    await SyncPullApplier(db).apply(page);
    final row = await db.query(
      'cash_movements',
      where: 'id = ?',
      whereArgs: ['cm-1'],
      limit: 1,
    );
    expect(row.single['void_status'], 'APPROVED');
    expect(row.single['voided_by'], 'owner-1');
    expect(row.single['amount_minor_units'], 2000);
  });
}
