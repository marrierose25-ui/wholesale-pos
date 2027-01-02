import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Faktur refunds of ቀሪ እቃ goods are listed in the leftover goods history,
/// grouped by refund, with only their payment parts and picked-up lines.
void main() {
  late Database db;
  late BulkOrderRepository bulk;
  late PickupRepository pickups;
  late ShiftRepository shifts;

  final now = DateTime.now();
  BulkOrderLine line(String id, int qty) => BulkOrderLine(
        id: id,
        orderId: 'bo-1',
        lineNo: id.endsWith('1') ? 1 : 2,
        productId: 'prod-1',
        productNameSnapshot: 'Flour',
        unitLabel: 'piece',
        unitFactorMilliunits: 1000,
        quantityMilliunits: qty,
        listPriceMinorUnits: 10000,
        unitPriceMinorUnits: 10000,
        workersPriceMinorUnits: 0,
        createdAt: now,
        updatedAt: now,
      );

  BulkOrder order() => BulkOrder(
        id: 'bo-1',
        customerId: 'c-1',
        storeId: 'store-1',
        createdBy: 'owner-1',
        createdAt: now,
        updatedAt: now,
        lines: [line('line-1', 2000), line('line-2', 1000)],
      );

  Future<void> later() async {
    await bulk.save(order: order(), userId: 'owner-1');
    await bulk.release('bo-1', userId: 'owner-1');
    await bulk.leaveForPickup(orderId: 'bo-1', userId: 'owner-1');
  }

  setUp(() async {
    sqfliteFfiInit();
    db = await LocalDatabase.openInMemory();
    bulk = SqfliteBulkOrderRepository(db);
    pickups = SqflitePickupRepository(db);
    shifts = SqfliteShiftRepository(db);
    final iso = now.toIso8601String();
    await db.insert('users', {
      'id': 'owner-1', 'username': 'owner', 'password_hash': 'x', 'salt': 'x',
      'role': 'OWNER', 'permissions': '[]', 'created_at': iso,
    });
    await db.insert('devices', {'id': 'd-1', 'name': 'PC', 'platform': 'Windows'});
    await db.insert('shifts', {
      'id': 'shift-1', 'cashier_id': 'owner-1',
      'opening_cash_minor_units': 100000, 'status': 'OPEN', 'opened_at': iso,
    });
    await db.insert('stores', {
      'id': 'store-1', 'name': 'Store', 'pos_direct_deduction': 1,
      'created_at': iso, 'updated_at': iso,
    });
    await db.insert('products', {
      'id': 'prod-1', 'name': 'Flour', 'code': 'FL', 'unit': 'piece',
      'selling_price_minor_units': 10000, 'bought_price_minor_units': 5000,
      'avg_cost_mm': 4000, 'is_active': 1, 'created_at': iso, 'updated_at': iso,
    });
    await db.insert('pos_customers', {
      'id': 'c-1', 'name': 'Abebe', 'created_at': iso, 'updated_at': iso,
    });
    await db.insert('bulk_customers', {
      'id': 'bc-1', 'customer_id': 'c-1', 'added_by': 'owner-1',
      'created_at': iso, 'updated_at': iso,
    });
    await db.insert('store_inventory', {
      'id': 'stock-1', 'store_id': 'store-1', 'product_id': 'prod-1',
      'on_hand_milliunits': 100000, 'reorder_milliunits': 0,
      'created_at': iso, 'updated_at': iso,
    });
  });

  tearDown(() async => db.close());

  test('two lines refunded together make one entry with two lines and cash', () async {
    await later();
    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 2000, 'line-2': 1000},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    final list = await pickups.listFakturRefunds(
      from: now.subtract(const Duration(days: 1)),
      to: now.add(const Duration(days: 1)),
    );
    expect(list, hasLength(1));
    final r = list.single;
    expect(r.isFaktur, isTrue);
    expect(r.receiptNumber, 'F-00001');
    expect(r.customerName, 'Abebe');
    expect(r.actorName, 'owner');
    expect(r.lines.map((l) => l.quantityMilliunits).toList(), [2000, 1000]);
    expect(r.parts.map((x) => (x.method, x.bankName, x.amountMinorUnits)).toList(),
        [('CASH', null, 30000)]);
    expect(r.refundMinorUnits, 30000);
    // Register gave 300 Br cash, stock went back by 3 units.
    expect((await shifts.getRegisterSnapshot(DateRange.today()))['balance'], 70000);
    final stock = (await db.query('store_inventory')).single;
    expect(stock['on_hand_milliunits'], 100000);
    final cancels = await db.query('bulk_order_cancels');
    expect(cancels, hasLength(2));
    expect(cancels.map((c) => c['group_id']).toSet(), hasLength(1));
    expect(cancels.every((c) => c['was_pickup'] == 1), isTrue);
    // Refund payments carry the same group id.
    final pays = await db.query('bulk_order_payments', where: "kind = 'REFUND'");
    expect(pays.single['group_id'], cancels.first['group_id']);
    // Outbox has cancel rows after the faktur itself.
    final outbox = await db.query('sync_outbox', orderBy: 'rowid');
    expect(outbox.map((e) => e['entity_type']).contains('bulk_order_cancel'), isTrue);
  });

  test('a bank refund before the Register opened is in its day', () async {
    await later();
    final shift = (await db.query('shifts')).single;
    await db.delete('shifts');
    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 2000},
      refundMethod: 'BANK',
      userId: 'owner-1',
    );
    await db.insert('shifts', shift);
    final day = await shifts.getRegisterDay(now, userId: 'owner-1');
    expect(day.bankRefunds, 20000);
    expect(day.drawerEnd, 100000);
  });

  test('cash and bank splits into two parts, REST and no money back show their note', () async {
    await later();
    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 1000},
      refundMethod: 'BOTH',
      refundCashMinor: 4000,
      bankName: 'CBE',
      userId: 'owner-1',
    );
    final from = now.subtract(const Duration(days: 1));
    final to = now.add(const Duration(days: 1));
    var r = (await pickups.listFakturRefunds(from: from, to: to)).single;
    expect(r.parts.map((p) => (p.method, p.bankName, p.amountMinorUnits)).toList(),
        [('CASH', null, 4000), ('BANK', 'CBE', 6000)]);
    expect(r.refundMinorUnits, 10000);

    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 500},
      refundMethod: 'REST',
      userId: 'owner-1',
    );
    r = (await pickups.listFakturRefunds(from: from, to: to)).firstWhere(
        (x) => x.note == 'Taken off the unpaid rest');
    expect(r.refundMinorUnits, 0);
    expect(r.lines.single.quantityMilliunits, 500);

    await db.insert('bulk_order_cancels', {
      'id': 'cancel-no-money', 'order_id': 'bo-1', 'line_id': 'line-2',
      'group_id': 'group-no-money', 'quantity_milliunits': 500,
      'was_pickup': 1, 'refund_method': '', 'created_by': 'owner-1',
      'created_at': now.toIso8601String(),
    });
    r = (await pickups.listFakturRefunds(from: from, to: to)).firstWhere(
        (x) => x.note == 'No money back');
    expect(r.refundMinorUnits, 0);
  });

  test('old refund without a group id shows date and money but never guesses items', () async {
    await later();
    await db.insert('bulk_order_payments', {
      'id': 'old-pay', 'order_id': 'bo-1', 'kind': 'REFUND', 'method': 'CASH',
      'amount_minor_units': 2500, 'items_part_minor_units': 0,
      'workers_part_minor_units': 0, 'created_by': 'owner-1',
      'created_at': now.toIso8601String(),
    });
    final list = await pickups.listFakturRefunds(
      from: now.subtract(const Duration(days: 1)),
      to: now.add(const Duration(days: 1)),
    );
    expect(list, hasLength(1));
    expect(list.single.lines, isEmpty);
    expect(list.single.note, 'Items were not recorded then');
    expect(list.single.refundMinorUnits, 2500);
  });

  test('backup includes the cancel ledger', () async {
    expect(DataExporter.tables, contains('bulk_order_cancels'));
    await later();
    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 1000},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    final temp = await Directory.systemTemp.createTemp('pos_faktur_backup');
    addTearDown(() => temp.delete(recursive: true));
    PathProviderPlatform.instance = _FakePathProvider(temp.path);
    final path = await DataExporter.exportToJson(db, requestingUserId: 'owner-1');
    expect(File(path).readAsStringSync(), contains('bulk_order_cancels'));
    final before = await db.query('bulk_order_cancels');
    final other = await LocalDatabase.openAt('${temp.path}/other.db');
    addTearDown(other.close);
    await other.insert('users', (await db.query('users')).single);
    await DataImporter.importFromJson(other, path, requestingUserId: 'owner-1');
    expect(await other.query('bulk_order_cancels'), before);
  });

  test('a faktur refund made here arrives on another device', () async {
    await later();
    await bulk.cancelLines(
      orderId: 'bo-1',
      quantitiesMilliunits: {'line-1': 1000},
      refundMethod: 'CASH',
      userId: 'owner-1',
    );
    final temp = await Directory.systemTemp.createTemp('pos_faktur_pull');
    addTearDown(() => temp.delete(recursive: true));
    final other = await LocalDatabase.openAt('${temp.path}/other.db');
    addTearDown(other.close);
    for (final table in ['users', 'stores', 'products', 'pos_customers']) {
      for (final row in await db.query(table)) {
        await other.insert(table, row, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
    }
    // Rows as the server sends them: customer_id is the shop.
    Future<List<Map<String, dynamic>>> sent(String table) async =>
        [for (final row in await db.query(table)) {...row}];
    await SyncPullApplier(other).apply(SyncPullResult(changes: {
      'bulk_orders': [
        for (final row in await sent('bulk_orders'))
          {...row, 'customer_id': 'shop', 'pos_customer_id': row['customer_id']},
      ],
      for (final table in [
        'bulk_order_lines', 'bulk_order_payments', 'bulk_order_cancels',
      ])
        table: await sent(table),
    }));
    Future<Object> seen(Database d) async => [
      for (final r in await SqflitePickupRepository(d).listFakturRefunds(
        from: now.subtract(const Duration(days: 1)),
        to: now.add(const Duration(days: 1)),
      ))
        (
          r.refundMinorUnits,
          [for (final l in r.lines) '${l.productName} ${l.quantityMilliunits}'].join(),
          [for (final part in r.parts) '${part.method} ${part.amountMinorUnits}'].join(),
        ).toString(),
    ];
    expect(await seen(other), await seen(db));
    expect(await seen(other), hasLength(1));
  });
}

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);
  final String documentsPath;
  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}
