import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.documentsPath);

  final String documentsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

/// Round 5 B1: Berari is the fixed walk-in customer (seeded, always named
/// Berari, never renamed or deleted, never on credit; cash sales still work).
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteCreditRepository credit;
  final now = DateTime.now().toIso8601String();

  Future<void> seedBase(Database target) async {
    await target.insert('users', {
      'id': 'user-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await target.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await target.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    credit = SqfliteCreditRepository(db);
    await seedBase(db);
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
  });

  tearDown(() async => db.close());

  Sale sale({required String id, required String method}) => Sale(
    id: id,
    receiptNumber: 'REC-$id',
    cashierId: 'user-1',
    deviceId: 'device-1',
    shiftId: 'shift-1',
    customerId: 'walk-in',
    customerName: 'Walk-in Customer',
    paymentMethod: method,
    subtotalMinorUnits: 1000,
    discountMinorUnits: 0,
    totalMinorUnits: 1000,
    amountPaidMinorUnits: 1000,
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      sellableSaleItem(
        id: 'item-$id',
        saleId: id,
        unitPriceMinorUnits: 1000,
      ),
    ],
    payments: [
      SalePayment(
        id: 'pay-$id',
        saleId: id,
        method: method,
        amountMinorUnits: 1000,
        createdAt: DateTime.now(),
      ),
    ],
  );

  test('fresh db seeds Berari as customer number 1', () async {
    final rows = await db.query(
      'pos_customers',
      where: "id = 'walk-in'",
    );
    expect(rows, hasLength(1));
    expect(rows.single['name'], 'Berari');
    expect(rows.single['customer_no'], 1);
    expect(rows.single['phone'], isNull);
  });

  test('upgrade always ends as a live Berari; delete refused', () async {
    final dir = await Directory.systemTemp.createTemp('round5_berari_');
    try {
      Future<void> prepare(String name) async {
        final path = p.join(dir.path, 'up_${name.hashCode}.db');
        final fresh = await LocalDatabase.openAt(path);
        await fresh.update(
          'pos_customers',
          {'name': name, 'phone': '0911', 'deleted_at': now},
          where: "id = 'walk-in'",
        );
        await fresh.rawUpdate('PRAGMA user_version = 51');
        await fresh.close();
        final upgraded = await LocalDatabase.openAt(path);
        final row = (await upgraded.query(
          'pos_customers',
          where: "id = 'walk-in'",
        ))
            .single;
        await upgraded.close();
        expect(row['name'], 'Berari');
        expect(row['phone'], isNull);
        expect(row['deleted_at'], isNull);
      }

      await prepare('Walk-in Customer');
      await prepare('Berari');
      await prepare('Mama Shop');
    } finally {
      await dir.delete(recursive: true);
    }

    await expectLater(
      credit.deleteCustomer('walk-in', actorUserId: 'user-1'),
      throwsA(predicate((e) => e.toString().contains('Berari cannot be removed.'))),
    );
    await expectLater(
      credit.deleteCustomer('giveaway', actorUserId: 'user-1'),
      throwsA(predicate((e) => e.toString().contains('Home/Giveaway cannot be removed.'))),
    );
  });

  test('rename is refused; saving Berari again keeps it live', () async {
    PosCustomer berari(String name) => PosCustomer(
      id: 'walk-in',
      name: name,
      phone: '0911',
      createdAt: DateTime.now(),
      deletedAt: DateTime.now(),
    );
    await expectLater(
      credit.saveCustomer(berari('Mama Shop')),
      throwsA(
        predicate((e) => e.toString().contains('Berari cannot be renamed.')),
      ),
    );
    await expectLater(
      credit.saveCustomer(PosCustomer(
        id: 'giveaway',
        name: 'Someone',
        createdAt: DateTime.now(),
      )),
      throwsA(
        predicate((e) => e.toString().contains('Home/Giveaway cannot be renamed.')),
      ),
    );
    await credit.saveCustomer(berari('Berari'));
    final row = (await credit.listCustomers()).singleWhere(
      (c) => c.id == 'walk-in',
    );
    expect(row.name, 'Berari');
    expect(row.phone, isNull);
  });


  test('restoring an old backup brings Berari back', () async {
    final dir = await Directory.systemTemp.createTemp('round5_restore_');
    PathProviderPlatform.instance = _FakePathProvider(dir.path);
    try {
      final path = await DataExporter.exportToJson(
        db,
        requestingUserId: 'user-1',
      );
      final file = File(path);
      final backup = jsonDecode(await file.readAsString()) as Map;
      final row = Map<String, dynamic>.from(
        (backup['pos_customers'] as List).firstWhere((c) => c['id'] == 'walk-in') as Map,
      );
      for (final customers in [
        <Object>[],
        <Object>[
          {...row, 'name': 'Walk-in Customer', 'customer_no': null},
        ],
      ]) {
        backup['pos_customers'] = customers;
        await file.writeAsString(jsonEncode(backup));
        await DataImporter.importFromJson(
          db,
          path,
          requestingUserId: 'user-1',
        );
        final restored = (await db.query('pos_customers', where: 'id = ?', whereArgs: ['walk-in'])).single;
        expect(restored['id'], 'walk-in');
        expect(restored['name'], 'Berari');
        expect(restored['customer_no'], 1);
      }
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('Berari cannot buy on credit; a cash sale works', () async {
    await expectLater(
      sales.saveSale(sale(id: 'sale-loan', method: 'LOAN')),
      throwsA(
        predicate(
          (e) => e.toString().contains(
            'Berari pays in full. Pick a saved customer to leave money on loan.',
          ),
        ),
      ),
    );
    await sales.saveSale(sale(id: 'sale-cash', method: 'CASH'));
    final row = (await db.query('sales', where: "id = 'sale-cash'")).single;
    expect(row['customer_id'], 'walk-in');
  });

  test('Berari cash sale with over-tendered cash completes with loan 0', () async {
    final base = sale(id: 'sale-change', method: 'CASH');
    final withChange = Sale(
      id: base.id,
      receiptNumber: base.receiptNumber,
      cashierId: base.cashierId,
      deviceId: base.deviceId,
      shiftId: base.shiftId,
      customerId: base.customerId,
      customerName: base.customerName,
      paymentMethod: 'CASH',
      subtotalMinorUnits: 1000,
      discountMinorUnits: 0,
      totalMinorUnits: 1000,
      amountPaidMinorUnits: 1500,
      changeMinorUnits: 500,
      createdAt: base.createdAt,
      items: base.items,
      payments: [
        SalePayment(
          id: 'pay-sale-change',
          saleId: 'sale-change',
          method: 'CASH',
          amountMinorUnits: 1000,
          createdAt: base.createdAt,
        ),
      ],
    );
    await sales.saveSale(withChange);
    final row = (await db.query('sales', where: "id = 'sale-change'")).single;
    expect(row['customer_id'], 'walk-in');
    expect(row['amount_paid_minor_units'], 1500);
    expect(row['change_minor_units'], 500);
    final payments = await db.query(
      'sale_payments',
      where: "sale_id = 'sale-change'",
    );
    expect(payments.where((r) => r['method'] == 'LOAN'), isEmpty);
  });
}
