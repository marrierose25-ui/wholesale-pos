import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_store.dart';
import 'package:wholesale_pos_app/core/sync/owner_action_reconciler.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';

/// Shared by the tests that run against one real, local server (see
/// backend/supabase/tests/two_devices/run.sh).

/// Drops every other request on average, some before they reach the server
/// and some after the server has done the work.
class BadLine extends http.BaseClient {
  final _inner = http.Client();
  final Random _random;
  BadLine([int seed = 7]) : _random = Random(seed);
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

class LocalDevice {
  final Database db;
  final SyncService service;
  final SqfliteSyncOutboxRepository outbox;
  final ActorGrantStore grants;
  LocalDevice(this.db, this.service, this.outbox, this.grants);

  /// Wired like lib/main.dart.
  static Future<LocalDevice> open(String url, Map shop, [http.Client? client]) async {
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
    return LocalDevice(
      db,
      SyncService(
        outbox,
        backend,
        puller: puller,
        // A new one each time: no minute of waiting between two tries.
        releaseVoids: () => OwnerActionReconciler(
          db: db,
          api: CloudApiClient(url: '$url/pos-api', client: client),
          activationCode: '',
        ).releaseWithGrants(
          license: () async => shop['license'] as String,
          grantFor: grants.grantFor,
        ),
      ),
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

/// Every business table must hold the same rows on both devices.
Future<List<String>> shopDifferences(LocalDevice a, LocalDevice b) async {
  final names = [
    for (final r in await a.db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
    ))
      r['name'] as String,
  ];
  final differences = <String>[];
  for (final table in names) {
    if (_local.contains(table) || table.startsWith('sqlite_')) continue;
    final (x, y) = (await shopRows(a.db, table), await shopRows(b.db, table));
    // A stock operation the server refused stays on its own device, for the
    // owner to see, and counts nowhere.
    if (table == 'stock_movements') {
      for (final rows in [x, y]) {
        rows.removeWhere(
          (_, r) => r['status'] == 'REJECTED' && r['operation_id'] != null,
        );
      }
    }
    if (table == 'stock_operations') {
      for (final (db, rows, other) in [(a.db, x, y), (b.db, y, x)]) {
        for (final r in await db.query(
          'sync_outbox',
          where: "entity_type = 'stock_operation' AND status = 'quarantined'",
        )) {
          if (!other.containsKey(r['entity_id'])) rows.remove(r['entity_id']);
        }
      }
    }
    for (final key in {...x.keys, ...y.keys}) {
      final (l, r) = (x[key], y[key]);
      // Every device makes these two itself, on the day it is installed.
      if (table == 'pos_customers' && {'walk-in', 'giveaway'}.contains(key)) {
        continue;
      }
      if (l == null || r == null) {
        differences.add('$table $key only on ${l == null ? 'B' : 'A'}');
        continue;
      }
      for (final c in l.keys) {
        // Two tills without a connection give the same receipt number; the
        // copy from the other one gets its device's name behind it.
        if (table == 'sales' && c == 'receipt_number') {
          l[c] = '${l[c]}'.split('#').first;
          r[c] = '${r[c]}'.split('#').first;
        }
        // Goods that were never there: who and at what cost is only known
        // on the device that sold them.
        if (table == 'stock_movements' &&
            l['status'] == 'REJECTED' &&
            const {'created_by', 'unit_cost_mm'}.contains(c)) {
          continue;
        }
        if (l[c] != r[c] && !_localColumns.contains('$table.$c')) {
          differences.add('$table.$c $key: A ${l[c]} | B ${r[c]}');
        }
      }
    }
  }
  // The settings show which cloud row a device still waits for.
  for (final r in await b.db.query(
    'settings',
    where: "key LIKE 'sync_orphan%'",
  )) {
    differences.add('B could not place ${r['key']}: ${r['value']}');
  }
  return differences;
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
  'sale_pickups.shift_id',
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
  // Known from the start, or only that a sale edit dropped the line.
  'stock_movements.operation_id',
  // A decision is dated by the server.
  'void_requests.decided_at',
  'cash_movements.voided_at',
};

Future<Map<String, Map<String, Object?>>> shopRows(
  Database db,
  String table,
) async {
  // The same stock row may be born on each device under an id of its own.
  if (table == 'store_inventory') {
    return {
      for (final r in await db.query(table))
        '${r['store_id']}/${r['product_id']}': {
          for (final c in const [
            'on_hand_milliunits',
            'reorder_milliunits',
            'deleted_at',
          ])
            c: r[c],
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
