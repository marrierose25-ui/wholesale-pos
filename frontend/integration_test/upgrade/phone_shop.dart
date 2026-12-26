import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/main.dart' as app;

/// Two steps of the check that an update keeps everything (run.sh here and
/// the CI job `android-update`).
///
/// - before: the OLD app (old_shop.dart.txt, which only compiles with the old
///   code) makes a shop with a week of work and writes down every row and every
///   number.
/// - `check`: the NEW app, installed over it, opens the same data and must find
///   the same rows and numbers.
/// - `sell`: sells without a pause until Android kills it. Each start first
///   checks that every sale it finds is whole.
///
/// The real app starts after `check`.
const step = String.fromEnvironment('STEP');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final dir = await getApplicationSupportDirectory();
  // Read by the script with adb logcat.
  void say(String words) => debugPrint('SHOP $words');
  try {
    final db = await openApplicationDatabase();
    if (step == 'sell') {
      await _sellForever(db, say);
      return;
    }
    final note = File('${dir.path}/old_shop.json');
    final lost = compareShops(
      jsonDecode(await note.readAsString()) as Map<String, dynamic>,
      jsonDecode(jsonEncode(await readShop(db))) as Map<String, dynamic>,
    );
    lost.forEach(say);
    say(lost.isEmpty ? 'KEPT' : 'FAILED');
    await db.close();
  } catch (e, s) {
    say('FAILED $e');
    debugPrint('$s');
    return;
  }
  await app.main();
}

/// Every table, and what the screens show.
Future<Map<String, Object?>> readShop(Database db) async {
  final now = DateTime.now();
  final day = await SqfliteShiftRepository(
    db,
  ).getRegisterDay(DateTime(now.year, now.month, now.day), userId: 'owner-1');
  return {
    'numbers': {
      'drawer': day.drawerEnd,
      'reconciles': day.reconciles,
      'cash sales': day.cashSales,
      'faktur cash': day.bulkOrderCash,
      'workers': await SqfliteWorkersPayRepository(db).balance(),
      'fakturs': {
        for (final o in await SqfliteBulkOrderRepository(db).list())
          o.id: o.totals.balance,
      },
    },
    for (final t in await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' AND name <> 'android_metadata'",
    ))
      '${t['name']}': await db.query('${t['name']}', orderBy: 'rowid'),
  };
}

/// What [after] lost or changed. New tables, columns and rows are fine.
List<String> compareShops(
  Map<String, dynamic> before,
  Map<String, dynamic> after,
) {
  final lost = <String>[];
  for (final MapEntry(key: table, value: old) in before.entries) {
    // The app keeps no photos any more.
    if (table == 'product_images') continue;
    if (old is Map) {
      if (jsonEncode(old) != jsonEncode(after[table])) {
        lost.add('$table: $old is now ${after[table]}');
      }
      continue;
    }
    final now = [...(after[table] as List? ?? const [])];
    for (final row in old as List) {
      final i = now.indexWhere(
        (r) => (row as Map).entries.every((c) => (r as Map)[c.key] == c.value),
      );
      if (i < 0) {
        lost.add('$table: $row');
      } else {
        now.removeAt(i);
      }
    }
  }
  return lost;
}

Future<void> _sellForever(Database db, void Function(String) say) async {
  Future<int> count(String sql) async =>
      Sqflite.firstIntValue(await db.rawQuery(sql))!;
  final broken = <String, int>{
    'sales without goods': await count(
      'SELECT COUNT(*) FROM sales s WHERE NOT EXISTS '
      '(SELECT 1 FROM sale_items i WHERE i.sale_id = s.id)',
    ),
    'sales without payment': await count(
      'SELECT COUNT(*) FROM sales s WHERE NOT EXISTS '
      '(SELECT 1 FROM sale_payments p WHERE p.sale_id = s.id)',
    ),
    'sales not on the way to the cloud': await count(
      "SELECT COUNT(*) FROM sales s WHERE s.id LIKE 'kill-%' AND NOT EXISTS "
      '(SELECT 1 FROM sync_outbox o WHERE o.entity_id = s.id)',
    ),
    'wrong references': (await db.rawQuery('PRAGMA foreign_key_check')).length,
  };
  final whole = (await db.rawQuery('PRAGMA integrity_check'))
      .single
      .values
      .single;
  final sold = await count("SELECT COUNT(*) FROM sales WHERE id LIKE 'kill-%'");
  if (await LocalDatabase.getSetting(db, 'kill_test_start') == null) {
    await db.update(
      'store_inventory',
      {'on_hand_milliunits': 1000000000},
      where: "product_id = 'sugar'",
    );
  }
  final left = await count(
    'SELECT SUM(on_hand_milliunits) FROM store_inventory '
    "WHERE product_id = 'sugar'",
  );
  // Every sale is one bag.
  final first = await LocalDatabase.getSetting(db, 'kill_test_start');
  if (first == null) {
    await LocalDatabase.setSetting(db, 'kill_test_start', '$left');
  } else {
    broken['bags missing'] = int.parse(first) - sold * 1000 - left;
  }
  final wrong = {
    for (final e in broken.entries)
      if (e.value != 0) e.key: e.value,
  };
  say(
    wrong.isEmpty && whole == 'ok'
        ? 'WHOLE $sold'
        : 'FAILED after $sold sales: $wrong $whole',
  );
  final store =
      (await db.query(
            'store_inventory',
            where: "product_id = 'sugar'",
            orderBy: 'on_hand_milliunits DESC',
          )).first['store_id']
          as String;
  final shift = (await SqfliteShiftRepository(db).ensureActiveShift('owner-1'));
  for (var i = sold; ; i++) {
    await SqfliteSaleRepository(db)
        .saveSale(_oneBag('kill-$i', store: store, shiftId: shift.id));
  }
}

Sale _oneBag(String id, {required String store, required String shiftId}) =>
    Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: 'owner-1',
      deviceId: 'device-1',
      shiftId: shiftId,
      customerId: 'walk-in',
      subtotalMinorUnits: 100000,
      discountMinorUnits: 0,
      totalMinorUnits: 100000,
      amountPaidMinorUnits: 100000,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: [
        SaleItem(
          id: 'item-$id',
          saleId: id,
          productId: 'sugar',
          stockStoreId: store,
          productNameSnapshot: 'sugar',
          unitPriceSnapshotMinorUnits: 100000,
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 100000,
          takeNowBillingMilliunits: 1000,
        ),
      ],
      payments: [
        SalePayment(
          id: 'pay-$id',
          saleId: id,
          method: 'CASH',
          amountMinorUnits: 100000,
          createdAt: DateTime.now(),
        ),
      ],
    );
