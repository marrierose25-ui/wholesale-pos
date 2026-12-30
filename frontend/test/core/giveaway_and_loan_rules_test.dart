import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/sale_fixtures.dart';

/// Who may do what, and what is refused, on the tablet's database.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteBulkOrderRepository bulk;
  late SqfliteReportingRepository reporting;
  late String shiftId;
  int br(int birr) => birr * 100;
  final now = DateTime.now();
  final today = DateRange(
    start: DateTime(now.year, now.month, now.day),
    end: DateTime(now.year, now.month, now.day + 1),
  );

  Matcher says(String text) =>
      throwsA(predicate((e) => '$e'.contains(text), 'says "$text"'));

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    bulk = SqfliteBulkOrderRepository(db);
    reporting = SqfliteReportingRepository(db);
    final stamp = now.toIso8601String();
    for (final (id, role, can) in [
      ('owner', 'OWNER', '[]'),
      ('seller', 'CASHIER', '["pos","bulk_orders","bulk_orders_take"]'),
      ('helper', 'CASHIER', '["pickups"]'),
    ]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'x',
        'role': role,
        'permissions': can,
        'is_active': 1,
        'created_at': stamp,
      });
    }
    await db.insert('devices', {'id': 'd', 'name': 'PC', 'platform': 'w'});
    await seedSellableStock(
      db,
      storeId: 's',
      productId: 'zeyt',
      productName: 'zeyt',
      unit: 'carton',
      sellingPriceMinorUnits: br(2100),
    );
    await db.update('products', {
      'avg_cost_mm': br(1050) * 1000,
      'workers_price_minor_units': br(5),
    });
    await db.insert('pos_customers', {
      'id': 'aymen',
      'name': 'Aymen',
      'created_at': stamp,
      'updated_at': stamp,
    });
    final city = await bulk.saveCity(name: 'Jigjiga', userId: 'owner');
    await bulk.addBulkCustomer('aymen', cityId: city.id, userId: 'owner');
    final shifts = SqfliteShiftRepository(db);
    shiftId = (await shifts.ensureActiveShift('owner')).id;
  });
  Future<void> addCashIn([int amount = 100000]) async {
    await db.insert('cash_movements', {
      'id': 'cash-in-item3',
      'shift_id': shiftId,
      'user_id': 'owner',
      'type': 'DEPOSIT',
      'amount_minor_units': amount,
      'reason': 'Cash in',
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  tearDown(() => db.close());

  Sale sale(
    String id, {
    String customer = 'giveaway',
    int qty = 3,
    int price = 0,
    String? reason = 'home',
    Map<String, int> paid = const {},
    bool later = false,
  }) => Sale(
    id: id,
    receiptNumber: 'REC-$id',
    cashierId: 'owner',
    deviceId: 'd',
    shiftId: shiftId,
    customerId: customer,
    collectLater: later,
    paymentMethod: paid.length == 1 ? paid.keys.single : 'CASH',
    subtotalMinorUnits: br(qty * price),
    discountMinorUnits: 0,
    totalMinorUnits: br(qty * price),
    amountPaidMinorUnits: br(qty * price),
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      SaleItem(
        id: 'i-$id',
        saleId: id,
        productId: 'zeyt',
        stockStoreId: 's',
        productNameSnapshot: 'zeyt',
        unitPriceSnapshotMinorUnits: br(price),
        quantityText: '$qty carton',
        billingQuantityMilliunits: qty * 1000,
        lineTotalMinorUnits: br(qty * price),
        takeNowBillingMilliunits: later ? 0 : qty * 1000,
        notes: reason,
      ),
    ],
    payments: [
      for (final p in paid.entries)
        SalePayment(
          id: 'p-$id-${p.key}',
          saleId: id,
          method: p.key,
          amountMinorUnits: br(p.value),
          createdAt: DateTime.now(),
        ),
    ],
  );

  Future<int> stock() async =>
      ((await db.query('store_inventory')).single['on_hand_milliunits'] as num)
          .toInt();

  Future<ProfitSummary> profit() => reporting.profitSummary(
    from: today.start,
    to: today.end,
    userId: 'owner',
  );

  Future<void> faktur(String id, {int qty = 10, int front = 0}) => bulk.save(
    order: BulkOrder(
      id: id,
      customerId: 'aymen',
      storeId: 's',
      createdBy: 'seller',
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
      frontBalance: br(front),
      lines: [
        BulkOrderLine(
          id: '$id-l',
          orderId: id,
          lineNo: 1,
          productId: 'zeyt',
          productNameSnapshot: 'zeyt',
          unitFactorMilliunits: 1000,
          quantityMilliunits: qty * 1000,
          listPriceMinorUnits: br(2100),
          unitPriceMinorUnits: br(2100),
          workersPriceMinorUnits: br(5),
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ],
    ),
    userId: 'seller',
  );

  Future<void> pay(String id, int cents, {String by = 'owner'}) =>
      bulk.payFaktur(
        orderId: id,
        cashMinor: 0,
        bankMinor: cents,
        full: false,
        userId: by,
      );

  group('G: Home/Giveaway', () {
    test('goods leave at their cost, no money moves, a void undoes it', () async {
      final start = await stock();
      await sales.saveSale(sale('g'));
      expect(await stock(), start - 3000);
      final p = await profit();
      expect(p.revenueMinor, 0);
      expect(p.costMinor, 0);
      expect(p.giveawayCostMinor, br(3150));
      expect(p.netProfitMinor, -br(3150));
      final stats = await reporting.getDashboardStats(
        userId: 'owner',
        period: today,
      );
      expect(stats['cash_revenue'], 0);
      await sales.voidSale('g', 'owner', 'mistake');
      expect(await stock(), start);
      expect((await profit()).netProfitMinor, 0);
    });

    test('money paid on top counts like any other money', () async {
      final start = await stock();
      await sales.saveSale(sale('g', price: 700, paid: {'BANK': 2100}));
      expect(await stock(), start - 3000);
      final p = await profit();
      expect(p.revenueMinor, br(2100));
      expect(p.netProfitMinor, br(2100) - br(3150));
      await sales.voidSale('g', 'owner', 'mistake');
      expect(await stock(), start);
      expect((await profit()).netProfitMinor, 0);
    });

    test('no reason, a loan or ቀሪ እቃ are refused', () async {
      for (final bad in [
        sale('a', reason: ' '),
        sale('c', price: 10, paid: {'LOAN': 30}),
        sale('d', later: true),
      ]) {
        await expectLater(sales.saveSale(bad), throwsException);
      }
      await expectLater(
        sales.saveSale(sale('e', customer: 'walk-in')),
        says('Only Home/Giveaway can have a zero price.'),
      );
      expect(await db.query('sales'), isEmpty);
      final city = (await bulk.listCities()).single;
      await expectLater(
        bulk.addBulkCustomer('giveaway', cityId: city.id, userId: 'owner'),
        throwsException,
      );
    });

    test('it cannot be edited, and another sale cannot become free', () async {
      await sales.saveSale(sale('g'));
      await sales.saveSale(
        sale('n', customer: 'walk-in', price: 2100, paid: {'CASH': 6300}),
      );
      SaleEdit edit(String id, int price) => SaleEdit(
        saleId: id,
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: [
          SaleEditLine(
            productId: 'zeyt',
            unitIndex: 0,
            quantityMilliunits: 2000,
            unitPriceMinorUnits: br(price),
          ),
        ],
        newPayments: SalePaymentSplit(cash: br(price * 2), bank: 0, loan: 0),
      );
      await expectLater(
        sales.editSale(edit('g', 2100), userId: 'owner'),
        says('Home/Giveaway can not be edited.'),
      );
      await expectLater(
        sales.editSale(edit('n', 0), userId: 'owner'),
        says('Only Home/Giveaway can have a zero price.'),
      );
    });
  });

  test('E-fix11: a bank sale refunded by cash, everywhere the same', () async {
    await addCashIn(1000000);
    await sales.saveSale(
      sale(
        's',
        customer: 'aymen',
        qty: 5,
        price: 4000,
        paid: {'BANK': 20000},
        later: true,
      ),
    );
    await SqflitePickupRepository(db).cancelRemainder(
      saleId: 's',
      cancelMilliunits: {'i-s': 1000},
      refundMethod: 'CASH',
      userId: 'owner',
    );
    final stats = await reporting.getDashboardStats(
      userId: 'owner',
      period: today,
    );
    expect(stats['revenue'], br(16000));
    expect(stats['bank_revenue'], br(20000));
    expect(stats['cash_revenue'], -br(4000));
    final p = await profit();
    expect(p.revenueMinor, br(16000));
    expect(p.costMinor, br(4 * 1050));
    final item = (await reporting.itemProfit(
      from: today.start,
      to: today.end,
      limit: 5,
      sort: ItemProfitSort.values.first,
      userId: 'owner',
    )).single;
    expect(item.revenueMinor, br(16000));
    expect(item.qtyMilliunits, 4000);
  });

  group('Fakturs', () {
    test('a seller releases and archives, nothing more', () async {
      await faktur('f', front: 100);
      await bulk.release('f', userId: 'seller');
      await expectLater(bulk.unrelease('f', userId: 'seller'), throwsException);
      await expectLater(
        pay('f', br(10), by: 'seller'),
        throwsException,
      );
      await expectLater(
        bulk.setRestMoved('f', true, userId: 'seller'),
        throwsException,
      );
      await expectLater(faktur('f', qty: 9), throwsException);
      await expectLater(
        bulk.archive('f', userId: 'seller'),
        says('Give everything or send it to ቀሪ እቃ first.'),
      );
      await bulk.take(
        lineId: 'f-l',
        quantityMilliunits: 6000,
        userId: 'seller',
      );
      await bulk.leaveForPickup(orderId: 'f', userId: 'seller');
      // What is paid is only a note: history does not ask for the rest.
      await pay('f', br(150));
      await bulk.archive('f', userId: 'seller');

      // E-fix10: history is closed, except for its ቀሪ እቃ goods.
      for (final write in [
        () => bulk.untake(
          lineId: 'f-l',
          quantityMilliunits: 1000,
          userId: 'owner',
        ),
        () => bulk.leaveForPickup(orderId: 'f', userId: 'seller'),
        () => bulk.unrelease('f', userId: 'owner'),
      ]) {
        await expectLater(write(), says('This faktur is in history.'));
      }
      await bulk.take(
        lineId: 'f-l',
        quantityMilliunits: 1000,
        userId: 'helper',
      );
      expect((await bulk.get('f')).archivedAt, isNotNull);
    });

    test('one cent too much is refused, the other faktur stays', () async {
      await faktur('old');
      await faktur('new', front: 500);
      await expectLater(pay('new', br(21550) + 1), throwsException);
      await pay('new', br(21550));
      expect((await bulk.get('new')).balance, 0);
      expect((await bulk.get('old')).balance, br(21050));
    });

    test('the choice of refund follows what is unpaid', () async {
      await faktur('f');
      await pay('f', br(20000));
      await bulk.release('f', userId: 'seller');
      await bulk.leaveForPickup(orderId: 'f', userId: 'seller');
      Future<void> cancel(String? how, {String by = 'helper'}) =>
          bulk.cancelLines(
            orderId: 'f',
            quantitiesMilliunits: {'f-l': 1000},
            refundMethod: how,
            userId: by,
          );
      await expectLater(cancel(null), says('Choose how to give the money back'));
      // 2,105 is cancelled, only 1,050 is unpaid.
      await expectLater(cancel('REST'), says('is unpaid'));
      await cancel('BANK');
      final after = await bulk.get('f');
      expect(after.totals.paid, br(17895));
      expect(after.balance, br(1050));
      expect(await stock(), 100000 - 9000);
    });

    test('E-fix9, R6: the log names the faktur, the customer, the rest', () async {
      await faktur('f');
      await pay('f', br(1050));
      await bulk.setRestMoved('f', true, userId: 'owner');
      await bulk.setRestMoved('f', false, userId: 'owner');
      final log = {
        for (final r in await db.query('audit_logs'))
          r['action'] as String: r['details'] as String,
      };
      final label = (await bulk.get('f')).numberLabel;
      for (final action in [
        'FAKTUR_PAYMENT',
        'FAKTUR_REST_MOVED',
        'FAKTUR_REST_UNDONE',
      ]) {
        expect(log[action], allOf(contains(label), contains('Aymen')));
      }
      expect(log['FAKTUR_PAYMENT'], contains('1,050'));
      expect(log['FAKTUR_REST_MOVED'], contains('20,000'));
    });

    test('E-fix6: a pickups cashier only reaches ቀሪ እቃ', () async {
      await faktur('f');
      await bulk.release('f', userId: 'seller');
      await expectLater(
        bulk.take(lineId: 'f-l', quantityMilliunits: 1000, userId: 'helper'),
        throwsException,
      );
      await expectLater(bulk.unrelease('f', userId: 'helper'), throwsException);
      await bulk.leaveForPickup(orderId: 'f', userId: 'seller');
      await bulk.take(
        lineId: 'f-l',
        quantityMilliunits: 1000,
        userId: 'helper',
      );
      expect(await stock(), 90000);
    });
  });
}

