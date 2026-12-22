import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SaleRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteSaleRepository(db);
    await db.insert('users', {
      'id': 'user-1',
      'username': 'abebe',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': DateTime.now().toIso8601String(),
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': DateTime.now().toIso8601String(),
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      onHandMilliunits: 1000,
    );
  });

  tearDown(() async => db.close());

  Sale saleWithTakeNow(int? takeNow) => Sale(
    id: 'sale-cl-1',
    receiptNumber: 'CL-001',
    cashierId: 'user-1',
    deviceId: 'device-1',
    shiftId: 'shift-1',
    collectLater: true,
    subtotalMinorUnits: 10000,
    discountMinorUnits: 0,
    totalMinorUnits: 10000,
    amountPaidMinorUnits: 10000,
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      SaleItem(
        id: 'item-1',
        saleId: 'sale-cl-1',
        productId: 'prod-1',
        stockStoreId: 'store-1',
        productNameSnapshot: 'Test Product',
        unitPriceSnapshotMinorUnits: 10000,
        quantityText: '1',
        billingQuantityMilliunits: 1000,
        lineTotalMinorUnits: 10000,
        takeNowBillingMilliunits: takeNow,
      ),
    ],
  );

  test('partial take-now writes PICKUP row, deducts full stock and enqueues it',
      () async {
    await repository.saveSale(saleWithTakeNow(400));

    final saleRows = await db.query('sales');
    expect(saleRows.single['collect_later'], 1);

    final pickups = await db.query('sale_pickups');
    expect(pickups.length, 1);
    expect(pickups.single['kind'], 'PICKUP');
    expect(pickups.single['sale_item_id'], 'item-1');
    expect(pickups.single['quantity_milliunits'], 400);
    expect(pickups.single['created_by'], 'user-1');

    final stock = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['store-1', 'prod-1'],
    );
    expect(stock.single['on_hand_milliunits'], 0);

    final outbox = await db.query(
      'sync_outbox',
      where: "entity_type = ? AND entity_id = ?",
      whereArgs: [SyncEntities.sale, 'sale-cl-1'],
    );
    final payload = jsonDecode(outbox.single['payload'] as String);
    expect(payload['sale']['collect_later'], 1);
    expect(payload['pickups'], hasLength(1));
    expect(payload['pickups'].single['quantity_milliunits'], 400);
  });

  test('take-now zero writes no PICKUP row but still deducts full stock',
      () async {
    await repository.saveSale(saleWithTakeNow(0));

    expect(await db.query('sale_pickups'), isEmpty);
    final stock = await db.query(
      'store_inventory',
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['store-1', 'prod-1'],
    );
    expect(stock.single['on_hand_milliunits'], 0);
  });

  test('take-now above the line quantity is refused atomically', () async {
    await expectLater(
      repository.saveSale(saleWithTakeNow(1001)),
      throwsException,
    );
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_pickups'), isEmpty);
  });
}
