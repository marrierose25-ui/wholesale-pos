import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_store.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';

import '../core/sync/round6_offline_week_test.dart' show playOfflineWeek;

/// Two devices of one shop and one real (local) server. Run it with
/// backend/supabase/tests/two_devices/run.sh; without that it is skipped.
void main() {
  final info = Platform.environment['TWO_DEVICES'];

  test('what one device writes, the other one has', () async {
    final shop = jsonDecode(File(info!).readAsStringSync()) as Map;
    final url = shop['url'] as String;
    expect(Uri.parse(url).host, '127.0.0.1', reason: 'local server only');
    final a = await _Device.open(url, shop['devices'][0] as Map);
    // B has a bad connection: half of its requests fail.
    final line = _BadLine();
    final b = await _Device.open(url, shop['devices'][1] as Map, line);

    // A works offline for a week, B is a new, empty device.
    await playOfflineWeek(a.db, closeDay: false);
    await a.sync();
    await b.sync();
    await a.sync();
    await _same(a, b, 'after the week');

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
    await _same(a, b, 'after both sold');
    // 52,200 + 500 + 1,000 sold, 100 on the faktur, less 50 to the workers
    // and 500 given back on the edited sale.
    expect((await _numbers(a.db))['drawer'], 5325000);
    expect(await _rows(b.db, 'sales'), hasLength(4));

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

/// Drops every other request on average, some before they reach the server
/// and some after the server has done the work.
class _BadLine extends http.BaseClient {
  final _inner = http.Client();
  final _random = Random(7);
  bool bad = true;
  int sent = 0, lost = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    sent++;
    final luck = bad ? _random.nextInt(4) : 3;
    if (luck == 0) {
      lost++;
      throw const SocketException('no connection');
    }
    final answer = await _inner.send(request);
    if (luck != 1) return answer;
    await answer.stream.drain<void>();
    lost++;
    throw const SocketException('connection lost');
  }
}

class _Device {
  final Database db;
  final SyncService service;
  final SqfliteSyncOutboxRepository outbox;
  final ActorGrantStore grants;
  _Device(this.db, this.service, this.outbox, this.grants);

  /// Wired like lib/main.dart.
  static Future<_Device> open(String url, Map shop, [http.Client? client]) async {
    // A file each: two in-memory databases would be one and the same.
    final dir = await Directory.systemTemp.createTemp('two_devices');
    addTearDown(() => dir.delete(recursive: true));
    final db = await LocalDatabase.openAt('${dir.path}/shop.db');
    addTearDown(db.close);
    final grants = ActorGrantStore(db)..currentUserId = 'owner-1';
    for (final MapEntry(:key, :value) in (shop['grants'] as Map).entries) {
      await grants.save(key as String, grant: value as String);
    }
    final backend = SyncGatewayBackend(
      fnUrl: url,
      client: client,
      licenseProvider: () async => shop['license'] as String,
      grantProvider: grants.grantsForEntry,
      userGrantProvider: () => grants.grantFor(grants.currentUserId!),
    );
    final outbox = SqfliteSyncOutboxRepository(db);
    final puller = CloudSyncPuller(
      backend: backend,
      db: db,
      currentUserId: () => grants.currentUserId,
    );
    return _Device(
      db,
      SyncService(outbox, backend, puller: puller),
      outbox,
      grants,
    );
  }

  /// Sync now, until nothing waits any more.
  Future<void> sync() async {
    for (var i = 0; i < 80; i++) {
      // The waiting time between two tries has passed.
      await db.update('sync_outbox', {'next_attempt_at': null});
      await service.syncNow(forcePull: true);
      if (i > 2 &&
          service.status.value.error == null &&
          (await outbox.pending()).isEmpty) {
        break;
      }
    }
    expect(service.status.value.error, isNull);
    final left = await db.query('sync_outbox', where: 'synced_at IS NULL');
    expect([
      for (final r in left)
        '${r['entity_type']} ${r['entity_id']} ${r['status']} ${r['last_error']}',
    ], isEmpty);
  }
}

/// Every business table holds the same rows on both devices.
Future<void> _same(_Device a, _Device b, String when) async {
  expect(await _numbers(b.db), await _numbers(a.db), reason: when);
  final names = [
    for (final r in await a.db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
    ))
      r['name'] as String,
  ];
  final differences = <String>[];
  for (final table in names) {
    if (_local.contains(table) || table.startsWith('sqlite_')) continue;
    final (x, y) = (await _rows(a.db, table), await _rows(b.db, table));
    for (final key in {...x.keys, ...y.keys}) {
      final (l, r) = (x[key], y[key]);
      if (l == null || r == null) {
        differences.add('$table $key only on ${l == null ? 'B' : 'A'}');
        continue;
      }
      for (final c in l.keys) {
        if (l[c] != r[c] && !_localColumns.contains('$table.$c')) {
          differences.add('$table.$c $key: A ${l[c]} | B ${r[c]}');
        }
      }
    }
  }
  // The settings show which cloud row a device still waits for.
  final waiting = await b.db.query(
    'settings',
    where: "key LIKE 'sync_orphan%'",
  );
  expect(waiting, isEmpty, reason: 'rows B could not place');
  expect(differences.join('\n'), '', reason: when);
}

/// One device's own bookkeeping, and the old purchase orders: no screen makes
/// or shows them any more, so no device asks for them.
const _local = {
  'sync_outbox',
  'settings',
  'counters',
  'devices',
  'audit_logs',
  'suppliers',
  'purchase_orders',
  'purchase_order_lines',
  // The server keeps one open shift per shop; the Register counts by day.
  'shifts',
};
const _localColumns = {
  'bulk_order_payments.shift_id',
  'cash_movements.shift_id',
  'sales.shift_id',
  'sales.synced_at',
  // A password never travels.
  'users.password_hash',
  'users.salt',
  'users.created_at',
  'users.updated_at',
  // An edit is dated by the server when it arrives.
  'direct_purchases.edited_at',
  'purchase_revisions.created_at',
  'purchase_revisions.old_lines_json',
  'purchase_revisions.new_lines_json',
  'sale_revisions.edited_at',
  'sale_revisions.before_json',
  'sale_revisions.after_json',
  'sale_payment_changes.created_at',
  'sale_payments.created_at',
  'sales.edited_at',
  'stock_movements.created_at',
  'stock_movements.occurred_at',
  'stock_operations.created_at',
  'stock_operations.posted_at',
  'workers_pay_entries.created_at',
  // The server words these itself.
  'workers_pay_entries.note',
  // No factor means one: 1000 thousandths.
  'sale_items.unit_factor_milliunits',
  'stock_movements.sale_id',
  // Rounded the other way in the last thousandth of a santim.
  'stock_movements.unit_cost_mm',
};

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
    'faktur cash': day.bulkOrderCash,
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

Future<Map<String, Map<String, Object?>>> _rows(
  Database db,
  String table,
) async {
  // The same stock row may be born on each device under an id of its own.
  if (table == 'store_inventory') {
    return {
      for (final r in await db.query(table))
        '${r['store_id']}/${r['product_id']}': {
          for (final c in const ['on_hand_milliunits', 'deleted_at']) c: r[c],
        },
    };
  }
  final keys = [
    for (final c in await db.rawQuery('PRAGMA table_info($table)'))
      if ((c['pk'] as int) > 0) c['name'] as String,
  ];
  return {
    for (final row in await db.query(table))
      keys.map((k) => row[k]).join('/'): {
        for (final MapEntry(:key, :value) in row.entries) key: _plain(value),
      },
  };
}

/// The same moment and the same JSON may be written in two ways.
Object? _plain(Object? v) {
  if (v is Uint8List) return base64Encode(v);
  if (v is! String) return v;
  if (RegExp(r'^\d{4}-\d\d-\d\d[T ]').hasMatch(v)) {
    return DateTime.tryParse(v)?.toUtc().millisecondsSinceEpoch ?? v;
  }
  return v;
}
