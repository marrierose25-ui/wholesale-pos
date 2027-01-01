import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

class _TempDocuments extends PathProviderPlatform {
  @override
  Future<String?> getApplicationDocumentsPath() async =>
      Directory.systemTemp.path;
}

/// The client's example, step by step, on the tablet's database.
void main() {
  late Database db;
  late SqfliteSalesmanRepository repo;
  int br(int birr) => birr * 100;

  Matcher says(String text) =>
      throwsA(predicate((e) => '$e'.contains(text), 'says "$text"'));

  Future<void> addUser(String id, String role, String rights) =>
      db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'x',
        'role': role,
        'permissions': rights,
        'is_active': 1,
        'created_at': DateTime.now().toIso8601String(),
      });

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repo = SqfliteSalesmanRepository(db);
    await addUser('owner', 'OWNER', '[]');
    await addUser('seller', 'CASHIER', '["salesman"]');
    await addUser('store', 'CASHIER', '["warehouse","bulk_orders_take"]');
    await addUser('other', 'CASHIER', '["pos"]');
    await db.insert('shifts', {
      'id': 'shift',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'opened_at': DateTime.now().toIso8601String(),
      'status': 'OPEN',
    });
  });
  tearDown(() => db.close());

  Future<String> load(String name, int bought, int selling, {int qty = 400}) =>
      repo.saveItem(
        name: name,
        unit: 'carton',
        boughtPriceMinorUnits: br(bought),
        sellingPriceMinorUnits: br(selling),
        quantityMilliunits: qty * 1000,
        userId: 'owner',
      );
  Future<String> sell(
    String item,
    int qty,
    int price, {
    String customer = 'Omer',
    String by = 'seller',
    String? edit,
  }) => repo.saveSale(
    saleId: edit,
    itemId: item,
    customerName: customer,
    quantityMilliunits: qty * 1000,
    unitPriceMinorUnits: br(price),
    userId: by,
  );
  Future<void> pay(String sale, {int cash = 0, int bank = 0}) => repo.pay(
    sale,
    cashMinor: br(cash),
    bankMinor: br(bank),
    userId: 'owner',
  );
  Future<SalesmanBook> book([String user = 'owner']) => repo.book(userId: user);
  Future<int> toGive() async => (await repo.toGive(userId: 'store')).length;

  Future<Map<String, Object?>> restOfTheShop() async => {
    for (final t in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'salesman%' "
      "AND name NOT IN ('audit_logs', 'sync_outbox')",
    ))
      t['name'] as String: '${await db.query(t['name'] as String)}',
  };

  test("the client's example, and no other table changes", () async {
    final before = await restOfTheShop();
    final sosi = await load('Sosi', 900, 1000);
    final first = await sell(sosi, 50, 1000);
    var b = await book();
    expect(b.sale(first).total, br(50000));
    expect(b.sale(first).numberLabel, 'S-00001');
    expect(b.totalsOf(b.item(sosi)).profitMinor, br(5000));
    expect(b.leftOf(b.item(sosi)), 350000);
    expect(await toGive(), 0);
    await repo.release(first, userId: 'owner');
    expect(await toGive(), 1);
    await repo.cancel(first, userId: 'owner');
    b = await book();
    expect(b.leftOf(b.item(sosi)), 400000);
    expect(await toGive(), 0);
    expect(b.all.salesMinor, 0);
    expect(b.all.profitMinor, 0);

    final second = await sell(sosi, 50, 1000, customer: ' omer ');
    await expectLater(
      repo.give(second, userId: 'store'),
      says('not released'),
    );
    await repo.release(second, userId: 'owner');
    await repo.give(second, userId: 'store');
    await expectLater(
      repo.cancel(second, userId: 'owner'),
      says('already given'),
    );
    await pay(second, cash: 20000);
    b = await book();
    expect(b.customers, hasLength(1));
    expect(b.sale(second).remaining, br(30000));
    expect(b.sale(second).isHistory, isFalse);
    await expectLater(pay(second, bank: 30001), says('Only 30,000 Br'));
    await pay(second, bank: 30000);
    expect((await book()).sale(second).isDone, isTrue);

    final sosi2 = await load('sosi', 920, 1050);
    b = await book();
    expect(b.item(sosi2).name, 'Sosi 2');
    expect(b.leftOf(b.item(sosi)), 350000);
    await repo.adjustItem(
      itemId: sosi2,
      deltaMilliunits: -20000,
      reason: 'megazen',
      userId: 'owner',
    );
    b = await book();
    expect(b.leftOf(b.item(sosi2)), 380000);
    expect(b.all.salesMinor, br(50000));
    expect(b.all.profitMinor, br(5000));

    final third = await sell(sosi2, 20, 1050);
    await pay(third, cash: 11000);
    b = await book();
    expect(b.all.salesMinor, br(71000));
    expect(b.all.profitMinor, br(7600));
    expect(b.all.stockValueMinor, br(646200));
    expect(b.notPaidMinor, br(10000));
    expect(b.notPaidCount, 1);
    expect(b.received('CASH'), br(31000));
    expect(b.received('BANK'), br(30000));

    // Paid, then cancelled: it leaves every number.
    await repo.cancel(third, userId: 'owner');
    b = await book();
    expect(b.received('CASH'), br(20000));
    expect(b.notPaidMinor, 0);
    expect(b.sale(third).paid, br(11000));

    await repo.saveItem(
      id: sosi,
      name: 'Sosi',
      unit: 'carton',
      boughtPriceMinorUnits: br(950),
      sellingPriceMinorUnits: br(1000),
      quantityMilliunits: 400000,
      userId: 'owner',
    );
    b = await book();
    expect(b.totalsOf(b.item(sosi)).profitMinor, br(2500));
    expect(await restOfTheShop(), before);
  });

  test('edits and closed sales', () async {
    final sosi = await load('Sosi', 900, 1000);
    final sale = await sell(sosi, 50, 1000);
    await pay(sale, cash: 20000);
    await expectLater(
      sell(sosi, 401, 1000, by: 'owner', edit: sale),
      says('Only 400 carton left'),
    );
    await expectLater(
      sell(sosi, 19, 1000, by: 'owner', edit: sale),
      says('already paid'),
    );
    await sell(sosi, 400, 1000, by: 'owner', edit: sale, customer: 'Ali');
    final b = await book();
    expect(b.sale(sale).customerName, 'Ali');
    expect(b.leftOf(b.item(sosi)), 0);
    await expectLater(sell(sosi, 1, 1000), says('Only 0 carton left'));
    await repo.release(sale, userId: 'owner');
    await repo.give(sale, userId: 'store');
    await expectLater(
      sell(sosi, 30, 1000, by: 'owner', edit: sale),
      says('already given'),
    );
    Future<String> editItem({String unit = 'carton', int qty = 400}) =>
        repo.saveItem(
          id: sosi,
          name: 'Sosi A',
          unit: unit,
          boughtPriceMinorUnits: null,
          sellingPriceMinorUnits: br(1100),
          quantityMilliunits: qty * 1000,
          userId: 'owner',
        );
    await expectLater(editItem(unit: 'kg'), says('unit cannot change'));
    await expectLater(editItem(qty: 399), says('already sold'));
    await editItem(qty: 410);
    final after = await book();
    expect(after.item(sosi).name, 'Sosi A');
    expect(after.costs[sosi], br(900));
    await expectLater(
      repo.adjustItem(
        itemId: sosi,
        deltaMilliunits: -11000,
        reason: 'x',
        userId: 'owner',
      ),
      says('Only 10 carton left'),
    );
    await expectLater(
      repo.adjustItem(
        itemId: sosi,
        deltaMilliunits: 1000,
        reason: ' ',
        userId: 'owner',
      ),
      says('reason'),
    );
    final again = await load('SOSI', 1, 2);
    expect((await book()).item(again).name, 'Sosi 2');
  });

  test('a payment by a seller waits for the owner', () async {
    Future<int> drawer() async => (await SqfliteShiftRepository(db)
        .getRegisterSnapshot(DateRange.today()))['balance']!;
    final sosi = await load('Sosi', 900, 1000);
    final sale = await sell(sosi, 50, 1000);
    Future<void> ask(int cash, int bank) => repo.pay(
      sale,
      cashMinor: br(cash),
      bankMinor: br(bank),
      bankName: 'CBE',
      userId: 'seller',
    );
    await repo.release(sale, userId: 'seller');
    await ask(20000, 10000);
    var s = (await book()).sale(sale);
    expect((s.paid, s.waiting, s.payable), (0, br(30000), br(20000)));
    expect((await book()).received('CASH'), 0);
    expect(await drawer(), 0);
    await expectLater(ask(20001, 0), says('Only 20,000 Br'));
    await expectLater(pay(sale, cash: 20001), says('Only 20,000 Br'));

    final [cash, bank] = s.waitingPayments.toList()
      ..sort((a, b) => b.method.compareTo(a.method));
    await expectLater(
      repo.approvePayment(cash, userId: 'seller'),
      says('You may not do this: Say yes or no to requests.'),
    );
    await repo.approvePayment(cash, userId: 'owner');
    await repo.rejectPayment(bank, userId: 'owner');
    // The first answer stands.
    await expectLater(
      repo.approvePayment(bank, userId: 'owner'),
      says('already decided'),
    );
    await expectLater(
      repo.rejectPayment(cash, userId: 'owner'),
      says('already decided'),
    );
    s = (await book()).sale(sale);
    expect((s.paid, s.waiting, s.payable), (br(20000), 0, br(30000)));
    expect(await drawer(), br(20000));

    // The owner's own money counts at once, and only its cash is in the drawer.
    await pay(sale, cash: 5000, bank: 25000);
    expect((await book()).sale(sale).isPaid, isTrue);
    expect(await drawer(), br(25000));
    // Cancelled: the cash goes back out.
    await repo.cancel(sale, userId: 'owner');
    expect(await drawer(), 0);
  });

  test('cash needs an open drawer, bank money does not', () async {
    final sale = await sell(await load('Sosi', 900, 1000), 50, 1000);
    await db.update('shifts', {'status': 'CLOSED'});
    await expectLater(pay(sale, cash: 1), says('Open the Register once'));
    await pay(sale, bank: 1);
    expect((await book()).sale(sale).paid, br(1));
  });

  test('a seller sees no cost and does only the first step', () async {
    final sosi = await load('Sosi', 900, 1000);
    final sale = await sell(sosi, 50, 1000);
    final seen = await book('seller');
    expect(seen.costs, isEmpty);
    expect(seen.totalsOf(seen.items.single).profitMinor, isNull);
    for (final refused in [
      () => repo.cancel(sale, userId: 'seller'),
      () => sell(sosi, 10, 1000, edit: sale),
      () => repo.adjustItem(
        itemId: sosi,
        deltaMilliunits: 1000,
        reason: 'x',
        userId: 'seller',
      ),
      () => repo.saveItem(
        name: 'X',
        unit: 'kg',
        boughtPriceMinorUnits: 1,
        sellingPriceMinorUnits: 1,
        quantityMilliunits: 1,
        userId: 'seller',
      ),
    ]) {
      await expectLater(refused(), says('You may not do this'));
    }
    await repo.release(sale, userId: 'owner');
    await expectLater(repo.give(sale, userId: 'seller'), says('You may not do this'));
    await expectLater(book('other'), says('access'));
    await expectLater(book('store'), says('access'));

    // No text a cashier may read carries the bought price.
    for (final row in await db.query('audit_logs')) {
      expect(row['details'], isNot(contains('900')));
    }
    for (final row in await db.query('sync_outbox')) {
      final type = row['entity_type'] as String;
      if (!type.startsWith('salesman') ||
          type == SyncEntities.salesmanItemCost) {
        continue;
      }
      expect(row['payload'], isNot(contains('bought')));
      expect(row['payload'], contains('actor_id'));
    }

    // The bought price stays until it is sent, then leaves the device.
    await repo.forgetCosts();
    expect((await book()).costs, isNotEmpty);
    await db.update('sync_outbox', {'synced_at': 'x'});
    await repo.forgetCosts();
    expect((await book()).costs, isEmpty);
  });

  test('undo give: waits in the Warehouse again, the money stays', () async {
    final item = await load('Sosi', 900, 100);
    final sale = await sell(item, 10, 100);
    await repo.release(sale, userId: 'owner');
    await expectLater(
      repo.undoGive(sale, userId: 'owner'),
      says('The goods are not given yet.'),
    );
    await repo.give(sale, userId: 'store');
    await pay(sale, cash: 600);
    await expectLater(
      repo.undoGive(sale, userId: 'store'),
      says('You may not do this'),
    );
    await repo.undoGive(sale, userId: 'owner');
    var s = (await book()).sale(sale);
    expect(s.givenAt, isNull);
    expect(s.paid, br(600));
    expect(await toGive(), 1);
    final row = (await db.query('salesman_sales')).single;
    expect(row['given_by'], isNull);
    expect(row['give_undone_by'], 'owner');
    expect(row['give_undone_at'], isNotNull);
    expect(
      (await db.query(
        'audit_logs',
        where: "action = 'SALESMAN_GIVE_UNDONE'",
      )).single['details'],
      contains('10 carton of Sosi'),
    );

    await repo.give(sale, userId: 'store');
    expect(await toGive(), 0);
    await repo.returnGoods(
      sale,
      quantityMilliunits: 1000,
      reason: 'broken',
      refund: RefundWay.cash,
      userId: 'owner',
    );
    await expectLater(
      repo.undoGive(sale, userId: 'owner'),
      says('Some of these goods came back already.'),
    );
  });

  test('cancel with money back, undo a payment, return goods', () async {
    Future<int> drawer() async => (await SqfliteShiftRepository(db)
        .getRegisterSnapshot(DateRange.today()))['balance']!;
    Future<String> given() async {
      final item = await load('Sosi', 900, 100);
      final sale = await sell(item, 10, 100);
      await repo.release(sale, userId: 'owner');
      await repo.give(sale, userId: 'store');
      return sale;
    }

    // Not given yet, paid 600 cash, cancelled by cash: the Register is whole
    // and the 10 units are back.
    var item = await load('Sosi', 900, 100);
    var sale = await sell(item, 10, 100);
    await pay(sale, cash: 600);
    expect(await drawer(), br(600));
    await repo.cancel(sale, refund: RefundWay.cash, userId: 'owner');
    expect(await drawer(), 0);
    var b = await book();
    expect(b.leftOf(b.item(item)), 400000);
    expect(b.sale(sale).refundCashMinorUnits, br(600));
    expect(b.sale(sale).refundBankMinorUnits, 0);

    // A given sale still cannot be cancelled.
    final given1 = await given();
    await expectLater(
      repo.cancel(given1, refund: RefundWay.cash, userId: 'owner'),
      says('already given'),
    );

    // Paid 600, undone: 1,000 Br owed again and the cash leaves today.
    final given2 = await given();
    await pay(given2, cash: 600);
    var s = (await book()).sale(given2);
    await repo.undoPayment(s.payments.single, userId: 'owner');
    s = (await book()).sale(given2);
    expect(s.remaining, br(1000));
    expect(s.payments.single.undoneAt, isNotNull);
    expect(await drawer(), 0);
    await expectLater(
      repo.undoPayment(s.payments.single, userId: 'owner'),
      says('Only a payment that counts'),
    );
    await expectLater(
      repo.undoPayment(s.payments.single, userId: 'seller'),
      says('You may not do this'),
    );

    // Paid 1,000, return 3: 300 back, nothing owed, 3 units back.
    final given3 = await given();
    await pay(given3, cash: 1000);
    await repo.returnGoods(
      given3,
      quantityMilliunits: 3000,
      reason: 'broken',
      refund: RefundWay.cash,
      userId: 'owner',
    );
    b = await book();
    s = b.sale(given3);
    expect(s.remaining, 0);
    expect(s.returns.single.cashMinorUnits, br(300));
    expect(s.returnedMilliunits, 3000);
    expect(b.leftOf(b.item(s.itemId)), 393000);
    expect(await drawer(), br(700));

    // Paid 600, return 3: nothing comes back, 100 Br still owed.
    final given4 = await given();
    await pay(given4, cash: 600);
    await repo.returnGoods(
      given4,
      quantityMilliunits: 3000,
      reason: 'broken',
      userId: 'owner',
    );
    s = (await book()).sale(given4);
    expect(s.remaining, br(100));
    expect(s.returns.single.cashMinorUnits + s.returns.single.bankMinorUnits, 0);

    // Paid 600, return 5: 100 back, nothing owed. The payment cannot be
    // undone any more: that money already went back.
    final given5 = await given();
    await pay(given5, cash: 600);
    await repo.returnGoods(
      given5,
      quantityMilliunits: 5000,
      reason: 'broken',
      refund: RefundWay.cash,
      userId: 'owner',
    );
    s = (await book()).sale(given5);
    expect(s.remaining, 0);
    expect(s.returns.single.cashMinorUnits, br(100));
    // 600 + 1,000 + 600 + 600 in; 600 + 600 + 300 + 100 out.
    expect(await drawer(), br(1800));
    await expectLater(
      repo.undoPayment(s.payments.single, userId: 'owner'),
      says('Money was already given back'),
    );

    // More than the customer has, or after part came back.
    await expectLater(
      repo.returnGoods(
        given5,
        quantityMilliunits: 11000,
        reason: 'x',
        userId: 'owner',
      ),
      says('The customer has only 5 carton.'),
    );
    // 6 after 5 were returned: only 5 are left.
    await expectLater(
      repo.returnGoods(
        given5,
        quantityMilliunits: 6000,
        reason: 'x',
        userId: 'owner',
      ),
      says('The customer has only 5 carton.'),
    );
    await expectLater(
      repo.returnGoods(
        given3,
        quantityMilliunits: 1000,
        reason: ' ',
        userId: 'owner',
      ),
      says('reason'),
    );
    await expectLater(
      repo.returnGoods(
        given3,
        quantityMilliunits: 1000,
        reason: 'x',
        userId: 'seller',
      ),
      says('You may not do this'),
    );
    // Money back needs the way chosen.
    final given6 = await given();
    await pay(given6, cash: 1000);
    await expectLater(
      repo.returnGoods(
        given6,
        quantityMilliunits: 3000,
        reason: 'x',
        userId: 'owner',
      ),
      says('Choose how to give the money back'),
    );

    // The return travels as its own append-only record.
    final outbox = await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [SyncEntities.salesmanReturn],
    );
    expect(outbox, isNotEmpty);
    expect(outbox.first['payload'], contains('salesman_return'));
  });

  test('a payment of a cancelled sale cannot be undone', () async {
    Future<int> drawer() async =>
        (await SqfliteShiftRepository(db)
            .getRegisterSnapshot(DateRange.today()))['balance']!;
    final other = await sell(await load('Other', 1, 1000), 1, 1000);
    await pay(other, cash: 1000);
    final sale = await sell(await load('Sosi', 900, 100), 10, 100);
    await pay(sale, cash: 600);
    await repo.cancel(sale, refund: RefundWay.cash, userId: 'owner');
    expect(await drawer(), br(1000));
    await expectLater(
      repo.undoPayment(
        (await book()).sale(sale).payments.single,
        userId: 'owner',
      ),
      says('This sale is cancelled'),
    );
    expect(await drawer(), br(1000));
  });

  test('a return the cloud refused is taken back', () async {
    final sale = await sell(await load('Sosi', 900, 100), 10, 100);
    await repo.release(sale, userId: 'owner');
    await repo.give(sale, userId: 'store');
    await pay(sale, cash: 1000);
    await repo.returnGoods(
      sale,
      quantityMilliunits: 3000,
      reason: 'broken',
      refund: RefundWay.cash,
      userId: 'owner',
    );
    final entry = (await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [SyncEntities.salesmanReturn],
    )).single;
    await SqfliteSyncOutboxRepository(db).markQuarantined({
      entry['id'] as String: 'These goods were already taken back.',
    });
    final s = (await book()).sale(sale);
    expect(s.returns, isEmpty);
    expect(s.remaining, 0);
    final day = await SqfliteShiftRepository(db)
        .getRegisterSnapshot(DateRange.today());
    expect(day['balance'], br(1000));
  });

  test('a backup brings every Salesman row back', () async {
    final sosi = await load('Sosi', 900, 1000);
    final sale = await sell(sosi, 50, 1000);
    await pay(sale, cash: 100, bank: 200);
    await repo.adjustItem(
      itemId: sosi,
      deltaMilliunits: -1000,
      reason: 'x',
      userId: 'owner',
    );
    Future<Map<String, Object?>> rows(Database d) async => {
      for (final t in LocalDatabase.salesmanTables) t: '${await d.query(t)}',
    };
    PathProviderPlatform.instance = _TempDocuments();
    final path = await DataExporter.exportToJson(
      db,
      requestingUserId: 'owner',
    );
    addTearDown(() => File(path).delete());
    final before = await rows(db);
    // Restored over a device that has other Salesman rows.
    await sell(sosi, 1, 1000, customer: 'Ali');
    await DataImporter.importFromJson(db, path, requestingUserId: 'owner');
    expect(await rows(db), before);
  });
}
