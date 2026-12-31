import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart' show CloudApiClient;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/features/settings/web_backup.dart';

import '../core/sync/offline_week_test.dart' show playOfflineWeek;
import 'local_shop.dart';

/// Two devices of one shop and one real (local) server. Run it with
/// backend/supabase/tests/two_devices/run.sh; without that it is skipped.
void main() {
  final info = Platform.environment['TWO_DEVICES'];
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding answers every request itself; here they go to the server.
  HttpOverrides.global = null;

  test('what one device writes, the other one has', () async {
    final shop = jsonDecode(File(info!).readAsStringSync()) as Map;
    final url = shop['url'] as String;
    expect(Uri.parse(url).host, '127.0.0.1', reason: 'local server only');
    final a = await LocalDevice.open(url, shop['devices'][0] as Map);
    // B has a bad connection: half of its requests fail.
    final line = BadLine();
    final b = await LocalDevice.open(url, shop['devices'][1] as Map, line);

    Future<void> same(LocalDevice a, LocalDevice b, String when) async {
      expect(await _numbers(b.db), await _numbers(a.db), reason: when);
      expect((await shopDifferences(a, b)).join('\n'), '', reason: when);
    }

    // A works offline for a week, B is a new, empty device.
    await playOfflineWeek(a.db, closeDay: false);
    await a.sync();
    await b.sync();
    await a.sync();
    await same(a, b, 'after the week');

    // Both offline at once, on the same goods, the same faktur and the same
    // sale that A made.
    await _sell(a.db, 'a-day', 1);
    await _sell(b.db, 'b-day', 2);
    await SqfliteBulkOrderRepository(b.db).payFaktur(
      orderId: 'fd',
      cashMinor: 10000,
      bankMinor: 0,
      full: false,
      userId: 'owner-1',
    );
    await SqfliteWorkersPayRepository(a.db)
        .payWorkers(amountMinor: 5000, userId: 'owner-1');
    await SqfliteSaleRepository(b.db).editSale(
      SaleEdit(
        saleId: 'w1',
        expectedRevision: 1,
        kind: 'ITEMS',
        newLines: const [
          SaleEditLine(
            productId: 'rice',
            unitIndex: 0,
            quantityMilliunits: 2000,
            unitPriceMinorUnits: 50000,
          ),
        ],
        newPayments: const SalePaymentSplit(cash: 100000, bank: 0, loan: 0),
      ),
      userId: 'owner-1',
    );
    await b.sync();
    await a.sync();
    await b.sync();
    await same(a, b, 'after both sold');
    // 2,200 + 500 + 1,000 sold, less 50 to the workers and 500 given back on
    // the edited sale, and 20,000 of Salesman cash. The 100 marked on the faktur
    // stays out.
    expect((await _numbers(a.db))['drawer'], 2315000);
    expect(await shopRows(b.db, 'sales'), hasLength(5));

    // The bought prices of the Salesman leave with the owner.
    expect(await b.db.query('salesman_item_costs'), isNotEmpty);
    b.grants.currentUserId = 'seller-1';
    await b.sync();
    expect(await b.db.query('salesman_item_costs'), isEmpty);
    expect(await a.db.query('salesman_item_costs'), isNotEmpty);

    // The connection failed often enough to mean something, and a round
    // without news is one request.
    expect(line.lost, greaterThan(5));
    line.bad = false;
    await Future<void>.delayed(const Duration(seconds: 16));
    await b.sync();
    line.sent = 0;
    await b.service.syncNow(forcePull: true);
    expect(line.sent, 1);

    // The owner saves a backup in a browser; an empty device brings it back.
    final api = CloudApiClient(
      url: '$url/pos-api',
      activationCode: shop['code'] as String,
      deviceId: 'Browser',
    );
    final login = await api.call('login', {
      'activation_code': shop['code'],
      'username': 'owner',
      'password': shop['password'],
    });
    api.token = login['token'] as String;
    await a.sync();
    final c = await _restored(await WebBackup(api).read(), a);
    expect(await _numbers(c.db), await _numbers(a.db));
    // No backup holds a password, or which login is the training one.
    final noBackup = RegExp(r'^users\.(cloud_pw_|is_demo)');
    expect([
      for (final d in await shopDifferences(a, c))
        if (!noBackup.hasMatch(d)) d,
    ], isEmpty);
    expect(await c.db.query('salesman_item_costs'), isNotEmpty);

    // Once more while A goes on selling.
    var selling = true;
    final sales = () async {
      for (var i = 0; selling && i < 40; i++) {
        await _sell(a.db, 'busy-$i', 1);
        await a.sync();
      }
    }();
    final parts = await WebBackup(
      api,
      pause: const Duration(milliseconds: 50),
    ).read().whenComplete(() => selling = false);
    await sales;
    final d = await _restored(parts, a);
    final stock = await d.db.rawQuery('''
      SELECT (SELECT COUNT(*) FROM sales WHERE id LIKE 'busy-%') AS sales,
        (SELECT COUNT(*) FROM sale_payments WHERE sale_id LIKE 'busy-%') AS paid,
        (SELECT COUNT(*) FROM stock_movements WHERE sale_id LIKE 'busy-%') AS moves
    ''');
    expect(stock.single['paid'], stock.single['sales']);
    expect(stock.single['moves'], stock.single['sales']);
    expect((await _numbers(d.db))['reconciles'], isTrue);
  },
      skip: info == null ? 'needs two_devices/run.sh' : false,
      timeout: const Timeout(Duration(minutes: 2)));

  test('rights taken away while a phone was offline', () async {
    final shop = jsonDecode(File(info!).readAsStringSync()) as Map;
    final url = shop['url'] as String;
    expect(Uri.parse(url).host, '127.0.0.1', reason: 'local server only');
    final a = await LocalDevice.open(url, shop['devices'][0] as Map);
    final b = await LocalDevice.open(url, shop['devices'][1] as Map);
    await a.sync();
    await b.sync();
    b.grants.currentUserId = 'seller-1';

    // The owner takes two rights away; the phone does not know yet.
    // The signed-in person is one value for the whole app.
    SyncOutbox.signedInUserId = 'owner-1';
    final users = SqfliteUserRepository(a.db);
    final seller = (await a.db.query('users', where: "id = 'seller-1'")).single;
    await users.setUserPermissions('seller-1', [
      ...(jsonDecode(seller['permissions'] as String) as List).cast<String>(),
      'price_change:no',
      'sale_lower:no',
      'rights:2',
    ]);
    await a.sync();

    Future<(Object?, Object?)> counted() async => (
      (await a.db.query(
        'store_inventory',
        where: "product_id = 'rice' AND store_id IN "
            "(SELECT id FROM stores WHERE name = 'Main')",
      )).single['on_hand_milliunits'],
      (await _numbers(a.db))['cash sales'],
    );
    SyncOutbox.signedInUserId = 'owner-1';
    final (stockBefore, cashBefore) = await counted();

    SyncOutbox.signedInUserId = 'seller-1';
    // It sells 2 below the price, then makes that sale smaller.
    final store =
        (await b.db.query('stores', where: "name = 'Main'")).single['id']
            as String;
    final shift = await SqfliteShiftRepository(
      b.db,
    ).ensureActiveShift('seller-1');
    final sales = SqfliteSaleRepository(b.db);
    await sales.saveSale(
      Sale(
        id: 'cheap',
        receiptNumber: 'REC-cheap',
        cashierId: 'seller-1',
        deviceId: 'device-1',
        shiftId: shift.id,
        customerId: 'walk-in',
        subtotalMinorUnits: 80000,
        discountMinorUnits: 0,
        totalMinorUnits: 80000,
        amountPaidMinorUnits: 80000,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'item-cheap',
            saleId: 'cheap',
            productId: 'rice',
            stockStoreId: store,
            productNameSnapshot: 'rice',
            unitPriceSnapshotMinorUnits: 40000,
            quantityText: '2',
            billingQuantityMilliunits: 2000,
            unitFactorMilliunits: 1000,
            lineTotalMinorUnits: 80000,
          ),
        ],
        payments: [
          SalePayment(
            id: 'pay-cheap',
            saleId: 'cheap',
            method: 'CASH',
            amountMinorUnits: 80000,
            createdAt: DateTime.now(),
          ),
        ],
      ),
    );
    await sales.editSale(
      SaleEdit(
        saleId: 'cheap',
        expectedRevision: 0,
        kind: 'ITEMS',
        newLines: const [
          SaleEditLine(
            productId: 'rice',
            unitIndex: 0,
            quantityMilliunits: 1000,
            unitPriceMinorUnits: 40000,
          ),
        ],
        newPayments: const SalePaymentSplit(cash: 40000, bank: 0, loan: 0),
      ),
      userId: 'seller-1',
    );
    // Several rounds: the sale must still be there once.
    for (var i = 0; i < 4; i++) {
      await b.db.update('sync_outbox', {'next_attempt_at': null});
      await b.service.syncNow(forcePull: true);
    }
    await a.sync();

    // The sale happened, so it stays; making it smaller is refused.
    final refused = await b.db.query(
      'sync_outbox',
      where: "status = 'quarantined'",
    );
    expect(refused.single['last_error'], contains('You may not do this'));
    for (final device in [a, b]) {
      final row = (await device.db.query('sales', where: "id = 'cheap'")).single;
      expect(row['total_minor_units'], 80000);
    }
    // Two sacks left the shop and the money came in, once: also when the
    // phone sends the sale a second time.
    SyncOutbox.signedInUserId = 'owner-1';
    final kept = ((stockBefore as int) - 2000, (cashBefore as int) + 80000);
    expect(await counted(), kept);
    await _sendAgain(b, 'sale', 'cheap');
    await a.sync();
    expect(await counted(), kept);
    SyncOutbox.signedInUserId = null;
  },
      skip: info == null ? 'needs two_devices/run.sh' : false,
      timeout: const Timeout(Duration(minutes: 2)));

  test('a page taken away while a phone is signed in', () async {
    final shop = jsonDecode(File(info!).readAsStringSync()) as Map;
    final url = shop['url'] as String;
    expect(Uri.parse(url).host, '127.0.0.1', reason: 'local server only');
    final a = await LocalDevice.open(url, shop['devices'][0] as Map);
    final b = await LocalDevice.open(url, shop['devices'][1] as Map);
    await a.sync();
    await b.sync();
    b.grants.currentUserId = 'seller-1';

    SyncOutbox.signedInUserId = 'owner-1';
    await SqfliteCreditRepository(a.db).saveCustomer(
      PosCustomer(
        id: 'on-list',
        name: 'Listed',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
    );
    final users = SqfliteUserRepository(a.db);
    final start = (await users.getById('seller-1'))!.permissions;
    Future<User> seenByPhone(List<String> permissions) async {
      SyncOutbox.signedInUserId = 'owner-1';
      await users.setUserPermissions('seller-1', permissions);
      await a.sync();
      await b.sync();
      return (await SqfliteUserRepository(b.db).getById('seller-1'))!;
    }

    // POS taken away: POS and Customers are both gone.
    var me = await seenByPhone([
      for (final p in start)
        if (p != 'pos' && !p.startsWith('customers:')) p,
    ]);
    expect(rightPageOn(me, 'pos'), isFalse);
    expect(rightPageOn(me, 'customers'), isFalse);

    // Only the Customers switch off: selling still works, also to a customer
    // from the list and to a new one.
    me = await seenByPhone([
      for (final p in {...start, 'pos', 'rights:2'})
        if (!p.startsWith('customers:')) p,
      'customers:no',
    ]);
    expect(rightPageOn(me, 'pos'), isTrue);
    expect(rightPageOn(me, 'customers'), isFalse);
    expect(mayAddCustomer(me), isTrue);

    SyncOutbox.signedInUserId = 'seller-1';
    await SqfliteCreditRepository(b.db).saveCustomer(
      PosCustomer(
        id: 'walked-in',
        name: 'New person',
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
    );
    await _sell(b.db, 'to-listed', 1, by: 'seller-1', customer: 'on-list');
    await _sell(b.db, 'to-new', 1, by: 'seller-1', customer: 'walked-in');
    await b.sync();
    await _sendAgain(b, 'pos_customer', 'walked-in');
    await a.sync();
    expect(
      await a.db.query('pos_customers', where: "name = 'New person'"),
      hasLength(1),
    );
    for (final (sale, customer) in [
      ('to-listed', 'on-list'),
      ('to-new', 'walked-in'),
    ]) {
      final row = (await a.db.query('sales', where: "id = '$sale'")).single;
      expect(row['customer_id'], customer);
    }

    // As it was, for whatever runs after.
    SyncOutbox.signedInUserId = 'owner-1';
    await users.setUserPermissions('seller-1', [
      ...start,
      if (!start.any((p) => p.startsWith('customers:'))) 'customers:yes',
    ]);
    await a.sync();
    SyncOutbox.signedInUserId = null;
  },
      skip: info == null ? 'needs two_devices/run.sh' : false,
      timeout: const Timeout(Duration(minutes: 2)));
}

/// The device sends what it already sent once more.
Future<void> _sendAgain(LocalDevice d, String type, String id) async {
  final sent = await d.db.update(
    'sync_outbox',
    {'synced_at': null, 'status': 'pending'},
    where: 'entity_type = ? AND entity_id = ?',
    whereArgs: [type, id],
  );
  expect(sent, greaterThan(0), reason: '$type $id was never queued');
  await d.sync();
}

/// An empty device that brought back the file of a browser. Its owner has
/// another id than the owner in the file.
Future<LocalDevice> _restored(List<String> parts, LocalDevice like) async {
  final text = parts.join();
  for (final secret in ['pw_hash', 'pw_salt', 'license', 'activation', 'grant']) {
    expect(text, isNot(contains(secret)));
  }
  final dir = await Directory.systemTemp.createTemp('web_backup_proof');
  addTearDown(() => dir.delete(recursive: true));
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (_) async => dir.path,
      );
  final file = File('${dir.path}/web.json')..writeAsStringSync(text);
  final db = await LocalDatabase.openAt('${dir.path}/shop.db');
  addTearDown(db.close);
  await db.insert('users', {
    'id': 'someone-else',
    'username': '0911999999',
    'password_hash': 'x',
    'salt': 'y',
    'role': 'OWNER',
    'created_at': DateTime.now().toIso8601String(),
  });
  await DataImporter.importFromJson(
    db,
    file.path,
    requestingUserId: 'someone-else',
  );
  expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  return LocalDevice(db, like.service, like.outbox, like.grants);
}

/// What the screens show on [db].
Future<Map<String, Object?>> _numbers(Database db) async {
  final now = DateTime.now();
  final day = await SqfliteShiftRepository(
    db,
  ).getRegisterDay(DateTime(now.year, now.month, now.day), userId: 'owner-1');
  final book = await SqfliteSalesmanRepository(db).book(userId: 'owner-1');
  return {
    'drawer': day.drawerEnd,
    'reconciles': day.reconciles,
    'cash sales': day.cashSales,
    'workers paid': day.workersPaid,
    'workers': await SqfliteWorkersPayRepository(db).balance(),
    'dashboard': '${await SqfliteReportingRepository(db).getDashboardStats()}',
    'fakturs': {
      for (final o in await SqfliteBulkOrderRepository(db).list())
        o.id: o.totals.balance,
    }.toString(),
    'salesman': [
      book.all.leftMilliunits,
      book.all.profitMinor,
      book.received('CASH'),
      book.received('BANK'),
    ].toString(),
  };
}

Future<void> _sell(
  Database db,
  String id,
  int qty, {
  String by = 'owner-1',
  String customer = 'walk-in',
}) async {
  final store =
      (await db.query('stores', where: "name = 'Main'")).single['id'] as String;
  final money = 50000 * qty;
  await SqfliteSaleRepository(db).saveSale(
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: by,
      deviceId: 'device-1',
      shiftId: (await SqfliteShiftRepository(db).ensureActiveShift(by))
          .id,
      customerId: customer,
      subtotalMinorUnits: money,
      discountMinorUnits: 0,
      totalMinorUnits: money,
      amountPaidMinorUnits: money,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'rice',
          stockStoreId: store,
          productNameSnapshot: 'rice',
          unitPriceSnapshotMinorUnits: 50000,
          quantityText: '$qty',
          billingQuantityMilliunits: qty * 1000,
          lineTotalMinorUnits: money,
          takeNowBillingMilliunits: qty * 1000,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-$id',
          saleId: id,
          method: 'CASH',
          amountMinorUnits: money,
          createdAt: DateTime.now(),
        ),
      ],
    ),
  );
}
