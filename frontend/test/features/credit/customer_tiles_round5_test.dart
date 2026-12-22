import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/credit/customer_credit_screen.dart';

import '../../helpers/sale_fixtures.dart';

/// Round 5 A6: customer tiles add up — voided credit sales do not count as
/// borrowed and the check line matches Still owes.
void main() {
  late Database db;
  late SqfliteSaleRepository sales;
  late SqfliteCreditRepository credit;
  final now = DateTime.now().toIso8601String();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    credit = SqfliteCreditRepository(db);
    await db.insert('users', {
      'id': 'user-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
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
      'cashier_id': 'user-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'cust-1',
      'name': 'Abebe',
      'created_at': now,
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
  });

  tearDown(() async => db.close());

  Sale loanSale({required String id, required int amount}) => Sale(
    id: id,
    receiptNumber: 'REC-$id',
    cashierId: 'user-1',
    deviceId: 'device-1',
    shiftId: 'shift-1',
    customerId: 'cust-1',
    paymentMethod: 'LOAN',
    subtotalMinorUnits: amount,
    discountMinorUnits: 0,
    totalMinorUnits: amount,
    amountPaidMinorUnits: amount,
    changeMinorUnits: 0,
    createdAt: DateTime.now(),
    items: [
      sellableSaleItem(
        id: 'item-$id',
        saleId: id,
        unitPriceMinorUnits: amount,
      ),
    ],
    payments: [
      SalePayment(
        id: 'pay-$id',
        saleId: id,
        method: 'LOAN',
        amountMinorUnits: amount,
        createdAt: DateTime.now(),
      ),
    ],
  );

  testWidgets('tiles add up after a voided sale and a repayment', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await sales.saveSale(loanSale(id: 'sale-1', amount: 115000));
      await sales.saveSale(loanSale(id: 'sale-2', amount: 7000));
      await sales.voidSale('sale-2', 'user-1', 'Mistake');
      await credit.recordRepayment(
        id: 'repay-1',
        customerId: 'cust-1',
        cashMinorUnits: 88000,
        bankMinorUnits: 0,
        shiftId: 'shift-1',
        createdBy: 'user-1',
        createdAt: DateTime.now(),
      );

      final owner = User(
        id: 'user-1',
        username: 'owner',
        passwordHash: 'x',
        salt: 'x',
        role: 'OWNER',
        permissions: const [],
      );
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: CustomerCreditScreen(
            customer: PosCustomer(
              id: 'cust-1',
              name: 'Abebe',
              createdAt: DateTime.parse(now),
              customerNo: 1,
            ),
            deps: CustomerScreensDeps(
              credit: credit,
              currentUser: owner,
              shifts: SqfliteShiftRepository(db),
              sales: sales,
            ),
          ),
        ),
      );
      for (var i = 0; i < 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
      expect(find.text('Borrowed this round'), findsOneWidget);
      expect(find.text('1,150.00'), findsWidgets);
      expect(find.text('880.00'), findsWidgets);
      expect(find.text('270.00'), findsWidgets);
      final check = tester.widget<Text>(
        find.byKey(const ValueKey('customer_round_check')),
      );
      expect(
        check.data,
        'Borrowed 1,150.00 − Repaid 880.00 + '
        'Refunded 0.00 = 270.00',
      );
      expect(check.data!.contains('does not match'), isFalse);
    });
  });

  testWidgets('day card Borrowed leaves out cancelled goods and the chosen day '
      'survives a reload', (tester) async {
    await tester.runAsync(() async {
      final sale = loanSale(id: 'sale-1', amount: 10000);
      await sales.saveSale(sale);
      await db.insert('sale_pickups', {
        'id': 'cancel-1',
        'sale_id': 'sale-1',
        'sale_item_id': 'item-sale-1',
        'kind': 'CANCEL',
        'quantity_milliunits': 400,
        'refund_minor_units': 4000,
        'refund_method': 'LOAN',
        'created_by': 'user-1',
        'created_at': DateTime.now().toIso8601String(),
      });
      tester.view.physicalSize = const Size(1200, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<void> frames() async {
        for (var i = 0; i < 25; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump(const Duration(milliseconds: 30));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: CustomerCreditScreen(
            customer: PosCustomer(
              id: 'cust-1',
              name: 'Abebe',
              createdAt: DateTime.parse(now),
              customerNo: 1,
            ),
            deps: CustomerScreensDeps(
              credit: credit,
              currentUser: User(
                id: 'user-1',
                username: 'owner',
                passwordHash: 'x',
                salt: 'x',
                role: 'OWNER',
              ),
              shifts: SqfliteShiftRepository(db),
              sales: sales,
            ),
          ),
        ),
      );
      await frames();
      expect(find.text('60.00'), findsWidgets); // the tile
      expect(find.text('1 entry · 60.00'), findsOneWidget); // the day card
      final layout = tester.state(find.byType(HistoryDayLayout));
      await tester.tap(find.byType(HistoryCard));
      await frames();
      await tester.tap(find.byTooltip('Back').last);
      await frames();
      expect(tester.state(find.byType(HistoryDayLayout)), same(layout));
    });
  });

  test('new customers get consecutive numbers; upgrade fills NULL numbers', () async {
    await credit.saveCustomer(
      PosCustomer(id: 'nc-1', name: 'First', createdAt: DateTime.now()),
    );
    await credit.saveCustomer(
      PosCustomer(id: 'nc-2', name: 'Second', createdAt: DateTime.now()),
    );
    final rows = await db.query(
      'pos_customers',
      where: "id IN ('nc-1', 'nc-2')",
      orderBy: 'id ASC',
    );
    expect(rows[0]['customer_no'], isNotNull);
    final first = rows[0]['customer_no'] as int;
    expect(rows[1]['customer_no'], first + 1);

    // Upgrade path: a v51 database with NULL customer numbers gets them
    // assigned, walk-in first.
    final dir = await Directory.systemTemp.createTemp('round5_cust_no_');
    try {
      final path = p.join(dir.path, 'upgrade.db');
      final fresh = await LocalDatabase.openAt(path);
      // Fresh v52 seeds Berari ('walk-in') with customer_no 1.
      await fresh.insert('pos_customers', {
        'id': 'z-old',
        'name': 'Older',
        'created_at': '2026-01-02T00:00:00.000',
      });
      await fresh.insert('pos_customers', {
        'id': 'a-new',
        'name': 'Newer',
        'created_at': '2026-01-03T00:00:00.000',
      });
      await fresh.rawUpdate('PRAGMA user_version = 51');
      await fresh.close();
      final upgraded = await LocalDatabase.openAt(path);
      final after = await upgraded.query(
        'pos_customers',
        columns: ['id', 'customer_no'],
        where: "id IN ('walk-in', 'z-old', 'a-new')",
      );
      await upgraded.close();
      final byId = {
        for (final r in after) r['id'] as String: r['customer_no'] as int,
      };
      expect(byId['walk-in'], 1);
      expect(byId['z-old'], 2);
      expect(byId['a-new'], 3);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
