import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';

import '../../helpers/sale_fixtures.dart';

/// The client, 2026-12-25: deleting a sale in the warehouse must bring the
/// quantity back to the inventory. It goes through the sale, so the money
/// and the reports follow.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  final owner = User(
    id: 'owner',
    username: 'Aymeni',
    passwordHash: '',
    salt: '',
    role: 'OWNER',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner',
      'username': 'Aymeni',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {'id': 'd', 'name': 'PC', 'platform': 'x'});
    await db.insert('shifts', {
      'id': 's',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 100000,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(
      db,
      storeId: 'st',
      productId: 'p',
      productName: 'Pasta',
      onHandMilliunits: 50000,
    );
    await db.update('stores', {'auto_picklist': 1});
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'R-1',
        cashierId: 'owner',
        deviceId: 'd',
        shiftId: 's',
        subtotalMinorUnits: 10000,
        discountMinorUnits: 0,
        totalMinorUnits: 10000,
        amountPaidMinorUnits: 10000,
        changeMinorUnits: 0,
        customerName: 'Kebede',
        createdAt: DateTime.now(),
        items: [
          SaleItem(
            id: 'i',
            saleId: 'sale-1',
            productId: 'p',
            stockStoreId: 'st',
            productNameSnapshot: 'Pasta',
            unitPriceSnapshotMinorUnits: 1000,
            quantityText: '10 piece',
            billingQuantityMilliunits: 10000,
            unitFactorMilliunits: 1000,
            lineDiscountMinorUnits: 0,
            lineTotalMinorUnits: 10000,
          ),
        ],
      ),
    );
  });
  tearDown(() => db.close());

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<int> stock() async =>
      (await db.query('store_inventory')).single['on_hand_milliunits'] as int;

  for (final size in const [Size(390, 844), Size(1280, 800)]) {
    testWidgets('Delete list voids the sale and the stock is back at '
        '${size.width.toInt()}', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WarehouseScreen(
                repository: SqflitePicklistRepository(db),
                currentUser: owner,
                sales: sales,
              ),
            ),
          ),
        );
        await settle(tester);
        expect(await stock(), 40000);
        await tester.tap(find.text('Kebede').first);
        await settle(tester);
        await tester.tap(find.byTooltip('List options'));
        await settle(tester);
        await tester.tap(find.text('Delete list'));
        await settle(tester);
        expect(find.byKey(const Key('void_reason')), findsOneWidget);
        await tester.enterText(find.byKey(const Key('void_reason')), 'wrong');
        await settle(tester);
        await tester.tap(find.byKey(const Key('void_send')));
        await settle(tester);
        await tester.tap(find.text('Closes by itself'));
        await settle(tester);
        await settle(tester);
        expect(await stock(), 50000);
        expect((await db.query('sales')).single['status'], 'VOIDED');
        expect(find.text('Kebede'), findsNothing);
        expect(
          await db.query('picklists', where: 'deleted_at IS NULL'),
          isEmpty,
        );
      });
      expect(tester.takeException(), isNull);
    });
  }
}
