import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SaleRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    // Round 5 B1: a new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
    repository = SqfliteSaleRepository(db);

    await db.insert('users', {
      'id': 'user-1',
      'username': 'abebe',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': DateTime.now().toIso8601String(),
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': DateTime.now().toIso8601String(),
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
    // CR-06: a loan needs a live debtor, so the shared fixture carries one.
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': DateTime.now().toIso8601String(),
    });
  });

  tearDown(() async {
    await db.close();
  });

  Sale buildSale({
    required String id,
    required String receiptNumber,
    required List<SaleItem> items,
    required String paymentMethod,
    required int amountPaid,
    int change = 0,
    List<SalePayment> payments = const [],
    int totalMinorUnits = 5000,
    String? customerId,
  }) {
    return Sale(
      id: id,
      receiptNumber: receiptNumber,
      cashierId: 'user-1',
      deviceId: 'device-1',
      shiftId: 'shift-1',
      customerId: customerId,
      paymentMethod: paymentMethod,
      subtotalMinorUnits: totalMinorUnits,
      discountMinorUnits: 0,
      totalMinorUnits: totalMinorUnits,
      amountPaidMinorUnits: amountPaid,
      changeMinorUnits: change,
      createdAt: DateTime.now(),
      items: items,
      payments: payments,
    );
  }

  List<SaleItem> oneItem(String saleId) => [
    sellableSaleItem(
      id: 'item-$saleId',
      saleId: saleId,
      unitPriceMinorUnits: 5000,
    ),
  ];

  SalePayment pay(
    String saleId,
    String method,
    int amount, {
    String? id,
  }) =>
      SalePayment(
        id: id ?? 'pay-$saleId-$method',
        saleId: saleId,
        method: method,
        amountMinorUnits: amount,
        createdAt: DateTime.now(),
      );

  test('mixed CASH+BANK+LOAN sale persists payment rows and derives MIXED',
      () async {
    final sale = buildSale(
      id: 'sale-mixed',
      receiptNumber: 'REC-MIX',
      paymentMethod: 'MIXED',
      amountPaid: 3000,
      items: oneItem('sale-mixed'),
      customerId: 'cust-1',
      payments: [
        pay('sale-mixed', 'CASH', 2000),
        pay('sale-mixed', 'BANK', 1000),
        pay('sale-mixed', 'LOAN', 2000),
      ],
    );
    await repository.saveSale(sale);

    final rows = await db.query(
      'sale_payments',
      where: 'sale_id = ?',
      whereArgs: ['sale-mixed'],
      orderBy: 'method',
    );
    expect(rows.length, 3);
    expect(
      rows.map((r) => r['method']).toSet(),
      {'CASH', 'BANK', 'LOAN'},
    );

    final sales = await repository.getSales();
    final saved = sales.singleWhere((s) => s.id == 'sale-mixed');
    expect(saved.paymentMethod, 'MIXED');
    expect(saved.payments.length, 3);
    expect(
      saved.payments.fold<int>(0, (s, p) => s + p.amountMinorUnits),
      saved.totalMinorUnits,
    );
  });

  test('pure loan sale records a single LOAN payment row', () async {
    final sale = buildSale(
      id: 'sale-loan',
      receiptNumber: 'REC-LOAN',
      paymentMethod: 'LOAN',
      amountPaid: 5000,
      items: oneItem('sale-loan'),
      payments: [pay('sale-loan', 'LOAN', 5000)],
      customerId: 'cust-1',
    );
    await repository.saveSale(sale);

    final rows = await db.query('sale_payments');
    expect(rows.length, 1);
    expect(rows.single['method'], 'LOAN');
  });

  test('rejects payments that do not sum to the sale total', () async {
    final sale = buildSale(
      id: 'sale-bad-sum',
      receiptNumber: 'REC-BAD',
      paymentMethod: 'MIXED',
      amountPaid: 3000,
      items: oneItem('sale-bad-sum'),
      customerId: 'cust-1',
      payments: [
        pay('sale-bad-sum', 'CASH', 2000),
        pay('sale-bad-sum', 'LOAN', 2000), // sums to 4000 != 5000
      ],
    );
    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_payments'), isEmpty);
  });

  test('rejects cash+bank collected above the total', () async {
    final sale = buildSale(
      id: 'sale-over',
      receiptNumber: 'REC-OVER',
      paymentMethod: 'MIXED',
      amountPaid: 6000,
      items: oneItem('sale-over'),
      customerId: 'cust-1',
      payments: [
        pay('sale-over', 'CASH', 4000),
        pay('sale-over', 'BANK', 2000),
        pay('sale-over', 'LOAN', 1000), // sums to 7000 != 5000 anyway
      ],
    );
    await expectLater(repository.saveSale(sale), throwsException);
  });

  test('rejects duplicate methods and foreign sale ids in payments',
      () async {
    final dup = buildSale(
      id: 'sale-dup',
      receiptNumber: 'REC-DUP',
      paymentMethod: 'MIXED',
      amountPaid: 3000,
      items: oneItem('sale-dup'),
      payments: [
        pay('sale-dup', 'CASH', 2000),
        pay('sale-dup', 'CASH', 1000),
        pay('sale-dup', 'LOAN', 2000),
      ],
    );
    await expectLater(repository.saveSale(dup), throwsException);

    final foreign = buildSale(
      id: 'sale-foreign',
      receiptNumber: 'REC-FGN',
      paymentMethod: 'MIXED',
      amountPaid: 3000,
      items: oneItem('sale-foreign'),
      payments: [
        pay('other-sale', 'CASH', 3000),
        pay('other-sale', 'LOAN', 2000),
      ],
    );
    await expectLater(repository.saveSale(foreign), throwsException);
  });

  test('legacy sale without payment rows still saves via flat fields',
      () async {
    final sale = buildSale(
      id: 'sale-legacy',
      receiptNumber: 'REC-LEG',
      paymentMethod: 'CASH',
      amountPaid: 6000,
      change: 1000,
      items: oneItem('sale-legacy'),
    );
    await repository.saveSale(sale);
    final sales = await repository.getSales();
    final saved = sales.singleWhere((s) => s.id == 'sale-legacy');
    expect(saved.payments, isEmpty);
    expect(saved.paymentMethod, 'CASH');
  });

  test('outbox payload carries the payment split', () async {
    final sale = buildSale(
      id: 'sale-sync',
      receiptNumber: 'REC-SYNC',
      paymentMethod: 'MIXED',
      amountPaid: 2000,
      items: oneItem('sale-sync'),
      customerId: 'cust-1',
      payments: [
        pay('sale-sync', 'CASH', 2000),
        pay('sale-sync', 'LOAN', 3000),
      ],
    );
    await repository.saveSale(sale);

    final outbox = await db.query('sync_outbox');
    expect(outbox, isNotEmpty);
    final payload = outbox.first['payload'] as String;
    expect(payload, contains('"payments"'));
    expect(payload, contains('"method"'));
  });

  test('reporting splits revenue by tender, not header method', () async {
    // Mixed sale: 2000 cash + 3000 loan on a 5000 total.
    await repository.saveSale(
      buildSale(
        id: 'sale-r1',
        receiptNumber: 'REC-R1',
        paymentMethod: 'MIXED',
        amountPaid: 2000,
        items: oneItem('sale-r1'),
        customerId: 'cust-1',
        payments: [
          pay('sale-r1', 'CASH', 2000),
          pay('sale-r1', 'LOAN', 3000),
        ],
      ),
    );
    // Legacy cash sale with no payment rows: must still count as cash.
    await repository.saveSale(
      buildSale(
        id: 'sale-r2',
        receiptNumber: 'REC-R2',
        paymentMethod: 'CASH',
        amountPaid: 5000,
        items: oneItem('sale-r2'),
      ),
    );

    final reporting = SqfliteReportingRepository(db);
    final stats = await reporting.getDashboardStats();
    // Cash collected = 2000 (mixed) + 5000 (legacy) = 7000.
    // Round 4: A11 revenue includes credit; collected cash stays 7000.
    expect(stats['cash_revenue'], 7000);
    expect(stats['revenue'], 10000);
    expect(stats['sales_count'], 2);
  });

  // CR-06: a mixed sale must carry its split, and any loan needs a debtor.
  test('rejects a MIXED sale with no payment rows', () async {
    final sale = buildSale(
      id: 'sale-mixed-empty',
      receiptNumber: 'REC-MIX-EMPTY',
      paymentMethod: 'MIXED',
      amountPaid: 0,
      items: oneItem('sale-mixed-empty'),
    );
    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_payments'), isEmpty);
    expect(await db.query('sync_outbox'), isEmpty);
  });

  test('rejects a LOAN sale with no customer', () async {
    final sale = buildSale(
      id: 'sale-loan-nocust',
      receiptNumber: 'REC-LOAN-NOCUST',
      paymentMethod: 'LOAN',
      amountPaid: 5000,
      items: oneItem('sale-loan-nocust'),
      payments: [pay('sale-loan-nocust', 'LOAN', 5000)],
    );
    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_payments'), isEmpty);
    expect(await db.query('sync_outbox'), isEmpty);
  });

  test('rejects a LOAN sale naming a deleted customer', () async {
    await db.update(
      'pos_customers',
      {'deleted_at': DateTime.now().toIso8601String()},
      where: 'id = ?',
      whereArgs: ['cust-1'],
    );
    final sale = buildSale(
      id: 'sale-loan-deleted',
      receiptNumber: 'REC-LOAN-DEL',
      paymentMethod: 'LOAN',
      amountPaid: 5000,
      items: oneItem('sale-loan-deleted'),
      payments: [pay('sale-loan-deleted', 'LOAN', 5000)],
      customerId: 'cust-1',
    );
    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
  });

  test('rejects a MIXED sale whose loan part has no customer', () async {
    final sale = buildSale(
      id: 'sale-mixed-nocust',
      receiptNumber: 'REC-MIX-NOCUST',
      paymentMethod: 'MIXED',
      amountPaid: 3000,
      items: oneItem('sale-mixed-nocust'),
      payments: [
        pay('sale-mixed-nocust', 'CASH', 3000),
        pay('sale-mixed-nocust', 'LOAN', 2000),
      ],
    );
    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
  });
}
