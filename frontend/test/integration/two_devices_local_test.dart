import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

import '../core/sync/offline_week_test.dart' show playOfflineWeek;
import 'local_shop.dart';

/// Two devices of one shop and one real (local) server. Run it with
/// backend/supabase/tests/two_devices/run.sh; without that it is skipped.
void main() {
  final info = Platform.environment['TWO_DEVICES'];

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
  },
      skip: info == null ? 'needs two_devices/run.sh' : false,
      timeout: const Timeout(Duration(minutes: 2)));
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

Future<void> _sell(Database db, String id, int qty) async {
  final store =
      (await db.query('stores', where: "name = 'Main'")).single['id'] as String;
  final money = 50000 * qty;
  await SqfliteSaleRepository(db).saveSale(
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: 'owner-1',
      deviceId: 'device-1',
      shiftId: (await SqfliteShiftRepository(db).ensureActiveShift('owner-1'))
          .id,
      customerId: 'walk-in',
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
