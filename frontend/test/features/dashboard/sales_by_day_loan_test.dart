import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/features/dashboard/sales_by_day_screen.dart';

import '../../helpers/sale_fixtures.dart';

// The unified Sales History lists a loan sale (it is a recorded sale) but that
// day's money figure counts only completed cash + bank, so the total ties to
// the Dashboard revenue KPI. Drilling into the day reveals the loan row itself.
void main() {
  late Database db;
  late SaleRepository repo;

  final owner = User(
    id: 'u-1',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repo = SqfliteSaleRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': now,
    });
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> seedSale({
    required String id,
    required int totalMinorUnits,
    required String paymentMethod,
    required String product,
    String? customerId,
  }) async {
    await repo.saveSale(
      Sale(
        id: id,
        receiptNumber: 'REC-$id',
        cashierId: 'u-1',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerId: customerId,
        paymentMethod: paymentMethod,
        subtotalMinorUnits: totalMinorUnits,
        discountMinorUnits: 0,
        totalMinorUnits: totalMinorUnits,
        amountPaidMinorUnits: totalMinorUnits,
        changeMinorUnits: 0,
        createdAt: DateTime.now(),
        items: [
          sellableSaleItem(
            id: 'item-$id',
            saleId: id,
            productName: product,
            unitPriceMinorUnits: totalMinorUnits,
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: totalMinorUnits,
          ),
        ],
      ),
    );
  }

  testWidgets('a loan sale lists but adds nothing to the day money total', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await seedSale(
        id: 'cash-1',
        totalMinorUnits: 10000,
        paymentMethod: 'CASH',
        product: 'Sugar',
      );
      await seedSale(
        id: 'loan-1',
        totalMinorUnits: 5000,
        paymentMethod: 'LOAN',
        product: 'Flour',
        customerId: 'cust-1',
      );

      // Both are recorded and retrievable as completed sales.
      expect(await repo.getSales(status: 'COMPLETED'), hasLength(2));

      await tester.pumpWidget(
        MaterialApp(
          home: SalesByDayScreen(saleRepository: repo, currentUser: owner),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        await tester.pump();
      }

      // One history screen: the loan sale is listed with its own Credit
      // figure, so the cash takings stay 100.00 and the credit stays 50.00.
      // Round 5: G0, the day card carries the figures.
      // Phone redesign (Dec 2026): the amount stands alone on the right.
      expect(find.textContaining('2 sales'), findsOneWidget);
      expect(find.text('150'), findsOneWidget);
      expect(find.textContaining('Cash 100'), findsOneWidget);
      expect(find.textContaining('Loan 50'), findsOneWidget);
      await tester.tap(find.textContaining('Today ·').first); // Round 5: G0
      await tester.pumpAndSettle();
      expect(find.textContaining('2 sales'), findsWidgets);
      expect(find.textContaining('100'), findsWidgets);
      expect(find.textContaining('50'), findsWidgets);
      expect(find.textContaining('Flour'), findsOneWidget);
      expect(find.textContaining('Sugar'), findsOneWidget);
    });

    expect(tester.takeException(), isNull);
  });
}
