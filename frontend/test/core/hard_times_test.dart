// Whole weeks of real saves: a busy Windows runner's disk needs more than 30 s.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/feedback/friendly_error.dart';

import 'sync/offline_week_test.dart' show playOfflineWeek;

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

/// The bad days of a shop: the PC dies, or the power goes while it saves.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('hard_times');
    addTearDown(() => dir.delete(recursive: true));
    PathProviderPlatform.instance = _Paths(dir.path);
  });

  test('a backup file brings a whole week back on a new PC', () async {
    final old = await LocalDatabase.openAt('${dir.path}/old.db');
    addTearDown(old.close);
    await playOfflineWeek(old, closeDay: false);
    final file = await DataExporter.exportToJson(
      old,
      requestingUserId: 'owner-1',
    );

    // The new PC has an owner of its own from the first start.
    final fresh = await LocalDatabase.openAt('${dir.path}/new.db');
    addTearDown(fresh.close);
    await fresh.insert('users', {
      'id': 'new-owner',
      'username': 'newowner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': DateTime.now().toIso8601String(),
    });
    await DataImporter.importFromJson(
      fresh,
      file,
      requestingUserId: 'new-owner',
    );

    final differences = <String>[];
    for (final row in await old.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' ORDER BY name",
    )) {
      final table = row['name'] as String;
      if (_notBusiness.contains(table)) continue;
      final (a, b) = (await _rows(old, table), await _rows(fresh, table));
      for (final gone in a.difference(b)) {
        differences.add('$table lost $gone');
      }
      for (final extra in b.difference(a)) {
        differences.add('$table got $extra');
      }
    }
    expect(differences, isEmpty);
    expect(await fresh.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    expect(
      '${await SqfliteReportingRepository(fresh).getDashboardStats()}',
      '${await SqfliteReportingRepository(old).getDashboardStats()}',
    );
  });

  test('full storage says so and loses nothing', () async {
    final db = await LocalDatabase.openAt('${dir.path}/shop.db');
    addTearDown(db.close);
    await playOfflineWeek(db, closeDay: false);
    await db.update('store_inventory', {'on_hand_milliunits': 1000000000});
    final pages = Sqflite.firstIntValue(await db.rawQuery('PRAGMA page_count'))!;
    await db.rawQuery('PRAGMA max_page_count = ${pages + 60}');
    var done = 0;
    Object? error;
    while (error == null && done < 1000) {
      try {
        await _sell(db, 'cut-${done + 1}');
        done++;
      } catch (e) {
        error = e;
      }
    }
    expect(done, greaterThan(5));
    expect(friendlyError(error!), startsWith('The storage of this device is full'));
    expect(await _halfSales(db), isEmpty);
    expect(
      await db.query('sales', where: "id LIKE 'cut-%'"),
      hasLength(done),
    );

    // Room again: the same sale goes through.
    await db.rawQuery('PRAGMA max_page_count = ${pages + 6000}');
    await _sell(db, 'cut-${done + 1}');
    expect(await _halfSales(db), isEmpty);
  });

  test('a power cut never leaves half a sale', () async {
    final db = await LocalDatabase.openAt('${dir.path}/shop.db');
    addTearDown(db.close);
    await playOfflineWeek(db, closeDay: false);
    final before = (await db.query('sales')).length;
    await db.update('store_inventory', {'on_hand_milliunits': 1000000000});
    final live = File('${dir.path}/shop.db');
    var (done, halfway) = (0, 0);
    var selling = true;
    final seller = () async {
      while (selling) {
        final id = 'cut-${done + 1}';
        await _sell(db, id);
        done++;
      }
    }();

    // What the disk holds at sixty moments is what a power cut would leave.
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(Duration(milliseconds: 3 + i % 7));
      final cut = Directory('${dir.path}/cut$i')..createSync();
      // One moment, not two: read again when the save moved on meanwhile.
      while (true) {
        final (journal, shop) = (_read(live.path, '-journal'), _read(live.path));
        if (!listEquals(journal, _read(live.path, '-journal'))) continue;
        if (journal == null && !listEquals(shop, _read(live.path))) continue;
        File('${cut.path}/shop.db').writeAsBytesSync(shop!);
        if (journal == null) break;
        halfway++;
        File('${cut.path}/shop.db-journal').writeAsBytesSync(journal);
        break;
      }
    }
    // A backup while the shop sells is one moment too: it goes back in on a
    // new PC, where a line without its sale would be refused.
    final at = done;
    final backup = await DataExporter.exportToJson(
      db,
      requestingUserId: 'owner-1',
    );
    expect(done, greaterThan(at), reason: 'the shop sold meanwhile');
    selling = false;
    await seller;
    expect(done, greaterThan(5));
    final fresh = await LocalDatabase.openAt('${dir.path}/new.db');
    addTearDown(fresh.close);
    await playOfflineWeek(fresh, closeDay: false);
    await DataImporter.importFromJson(
      fresh,
      backup,
      requestingUserId: 'owner-1',
    );
    expect(
      await fresh.rawQuery('SELECT s.id FROM sales s WHERE NOT EXISTS '
          '(SELECT 1 FROM sale_items i WHERE i.sale_id = s.id)'),
      isEmpty,
    );
    expect(
      Sqflite.firstIntValue(
        await fresh.rawQuery("SELECT COUNT(*) FROM sales WHERE id LIKE 'cut-%'"),
      ),
      greaterThanOrEqualTo(at),
    );
    expect(halfway, greaterThan(5), reason: 'cut while saving');

    for (var i = 0; i < 60; i++) {
      final after = await databaseFactory.openDatabase(
        '${dir.path}/cut$i/shop.db',
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final health = await after.rawQuery('PRAGMA integrity_check');
      final sold = Sqflite.firstIntValue(
        await after.rawQuery('SELECT COUNT(*) FROM sales'),
      )!;
      final broken = await _halfSales(after);
      await after.close();
      expect(health.single.values.single, 'ok', reason: 'cut $i');
      expect(sold, greaterThanOrEqualTo(before), reason: 'cut $i');
      expect(broken, isEmpty, reason: 'cut $i');
    }
  });
}

/// One sale of 500.00 cash.
Future<void> _sell(Database db, String id) async {
  final shift = (await db.query('shifts', where: "status = 'OPEN'")).first;
  final store = (await db.query('sale_items')).first['stock_store_id'];
  await SqfliteSaleRepository(db).saveSale(
    Sale(
      id: id,
      receiptNumber: 'CUT-$id',
      cashierId: 'owner-1',
      deviceId: 'device-1',
      shiftId: shift['id'] as String,
      customerId: 'walk-in',
      paymentMethod: 'CASH',
      subtotalMinorUnits: 50000,
      discountMinorUnits: 0,
      totalMinorUnits: 50000,
      amountPaidMinorUnits: 50000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: '$id-1',
          saleId: id,
          productId: 'rice',
          stockStoreId: store! as String,
          productNameSnapshot: 'rice',
          unitPriceSnapshotMinorUnits: 50000,
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 50000,
          takeNowBillingMilliunits: 1000,
        ),
      ],
    ),
  );
}

/// Sales without their line, their goods or their message to the cloud.
Future<List<Object?>> _halfSales(Database db) => db.rawQuery('''
  SELECT s.id FROM sales s WHERE s.id LIKE 'cut-%' AND (
    NOT EXISTS (SELECT 1 FROM sale_items i WHERE i.sale_id = s.id) OR
    NOT EXISTS (SELECT 1 FROM stock_movements m WHERE m.sale_id = s.id) OR
    NOT EXISTS (SELECT 1 FROM sync_outbox o WHERE o.entity_id = s.id))
''');

Uint8List? _read(String path, [String end = '']) {
  try {
    return File('$path$end').readAsBytesSync();
  } on FileSystemException {
    return null;
  }
}

/// Belongs to one device, or is rebuilt when the app starts.
const _notBusiness = {
  'sync_outbox',
  'settings',
  'counters',
  'devices',
  'audit_logs',
  'users',
};

Future<Set<String>> _rows(Database db, String table) async => {
  for (final row in await db.query(table))
    jsonEncode({
      for (final MapEntry(:key, :value) in row.entries)
        key: value is Uint8List ? base64Encode(value) : value,
    }),
};
