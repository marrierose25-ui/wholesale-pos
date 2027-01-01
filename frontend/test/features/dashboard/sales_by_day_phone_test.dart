import 'package:wholesale_pos_app/core/utils/date_formatter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/features/dashboard/sales_by_day_screen.dart';

import '../../helpers/sale_fixtures.dart';

// The unified Sales History groups every sale by calendar day (newest first);
// tapping a day reveals that day's sales. The default "All" tab includes
// voided sales, but a day's money figure counts only completed cash + bank, so
// voided rows show without inflating the total. Kept at real phone width
// (390x844) so overflow regressions surface.
void main() {
  late Database db;
  late SaleRepository repo;

  final owner = User(
    id: 'user-1',
    username: 'owner',
    passwordHash: 'x',
    salt: 'x',
    role: 'OWNER',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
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
    repo = SqfliteSaleRepository(db);
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
  });

  tearDown(() async {
    await db.close();
  });

  Sale buildSale(String id, DateTime at) {
    return Sale(
      id: id,
      receiptNumber: 'REC-$id',
      cashierId: 'user-1',
      deviceId: 'device-1',
      shiftId: 'shift-1',
      subtotalMinorUnits: 5000,
      discountMinorUnits: 0,
      totalMinorUnits: 5000,
      amountPaidMinorUnits: 5000,
      changeMinorUnits: 0,
      createdAt: at,
      items: [
        sellableSaleItem(
          id: 'item-$id',
          saleId: id,
          productName: 'Sugar-$id',
          unitPriceMinorUnits: 5000,
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 5000,
        ),
      ],
    );
  }

  testWidgets('sales group by day; a voided sale lists but adds no money', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final now = DateTime.now();
    // Both days must fall in this month, also on the 1st.
    final today = DateTime(now.year, now.month, now.day == 1 ? 2 : now.day, 12);
    final yesterday = today.subtract(const Duration(days: 1));

    await tester.runAsync(() async {
      await repo.saveSale(buildSale('t1', today));
      await repo.saveSale(buildSale('y1', yesterday));
      await repo.saveSale(
        buildSale('y2', yesterday.add(const Duration(hours: 1))),
      );
      // A voided sale on yesterday: listed under All, but excluded from money.
      await repo.saveSale(
        buildSale('v1', yesterday.subtract(const Duration(hours: 2))),
      );
      await repo.voidSale('v1', 'user-1', 'mistake');

      await tester.pumpWidget(
        MaterialApp(
          home: SalesByDayScreen(saleRepository: repo, currentUser: owner),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
      }

      // One shared history screen — day headers group the cards,
      // and the summary line counts only completed sales (the voided one is
      // listed but adds no money).
      expect(
        find.textContaining(formatDayMonthShort(today)),
        findsOneWidget,
      );
      expect(
        find.textContaining(formatDayMonthShort(yesterday)),
        findsOneWidget,
      );

      // Phone redesign (Dec 2026): the amount stands alone on the right.
      expect(find.textContaining('2 sales'), findsOneWidget);
      expect(find.text('100'), findsWidgets);
      await tester.tap(find.textContaining(formatDayMonthShort(yesterday)).first);
      await tester.pumpAndSettle();
      expect(find.textContaining('2 sales'), findsWidgets);
      expect(find.textContaining('Sugar-y2'), findsOneWidget);
      expect(find.textContaining('Sugar-y1'), findsOneWidget);
      expect(find.textContaining('Sugar-v1'), findsOneWidget);
      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.textContaining('50'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('an empty history shows the placeholder', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: SalesByDayScreen(saleRepository: repo, currentUser: owner),
        ),
      );
      for (var i = 0; i < 6; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await tester.pumpAndSettle();
      expect(find.text('No sales in this period'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
