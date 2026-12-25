import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/dashboard/dashboard_screen.dart';
import 'package:wholesale_pos_app/features/reports/reports_screen.dart';

import '../../helpers/sale_fixtures.dart';

class _LossReporting extends SqfliteReportingRepository {
  _LossReporting(super.db);

  @override
  Future<List<DailyProfit>> profitByDay({
    required DateTime from,
    required DateTime to,
    String? productId,
    String? userId,
  }) async {
    return [
      DailyProfit(
        day: DateTime(2026, 12, 18),
        revenueMinor: 10000,
        costMinor: 20000,
        grossProfitMinor: -10000,
        stockLossMinor: 0,
        netProfitMinor: -10000,
        marginBasisPoints: null,
        salesCount: 1,
      ),
      DailyProfit(
        day: DateTime(2026, 12, 19),
        revenueMinor: 30000,
        costMinor: 10000,
        grossProfitMinor: 20000,
        stockLossMinor: 0,
        netProfitMinor: 20000,
        marginBasisPoints: null,
        salesCount: 1,
      ),
    ];
  }
}

Finder tabFinder(String label) => find.descendant(
  of: find.byType(AppPillBar),
  matching: find.text(label),
);

void main() {
  late Database db;
  late User owner;
  late SqfliteSaleRepository sales;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now();
    final nowIso = now.toIso8601String();
    owner = User(
      id: 'u-owner',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': nowIso,
    });
    await db.insert('devices', {
      'id': 'device-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': nowIso,
    });
    await seedSellableStock(
      db,
      storeId: 'store-1',
      productId: 'prod-1',
      productName: 'Sugar 1kg',
      sellingPriceMinorUnits: 10000,
      onHandMilliunits: 100000,
    );
    await db.insert('cash_movements', {
      'id': 'cm-1',
      'shift_id': 'shift-1',
      'user_id': 'u-owner',
      'type': 'WITHDRAWAL',
      'amount_minor_units': 1500,
      'reason': 'Shop rent',
      'created_at': nowIso,
    });
    sales = SqfliteSaleRepository(db);
    await sales.saveSale(
      Sale(
        id: 'sale-1',
        receiptNumber: 'REC-20261219-0001',
        cashierId: 'u-owner',
        deviceId: 'device-1',
        shiftId: 'shift-1',
        customerName: 'Abebe Kebede',
        paymentMethod: 'CASH',
        subtotalMinorUnits: 20000,
        discountMinorUnits: 0,
        totalMinorUnits: 20000,
        amountPaidMinorUnits: 20000,
        changeMinorUnits: 0,
        createdAt: now,
        collectLater: true,
        items: [
          SaleItem(
            id: 'item-1',
            saleId: 'sale-1',
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar 1kg',
            unitPriceSnapshotMinorUnits: 10000,
            quantityText: '2',
            billingQuantityMilliunits: 2000,
            takeNowBillingMilliunits: 0,
            lineTotalMinorUnits: 20000,
          ),
        ],
      ),
    );
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });
  }

  Widget screen(ReportingRepository reporting) => MaterialApp(
    home: ReportsScreen(
      saleRepository: sales,
      reporting: reporting,
      shiftRepository: SqfliteShiftRepository(db),
      pickups: SqflitePickupRepository(db),
      currentUser: owner,
    ),
  );

  testWidgets('expenses and pickups tabs render their rows without crashing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(screen(SqfliteReportingRepository(db)));
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });

    await tester.tap(tabFinder('Expenses'));
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Shop rent'), findsWidgets);
    expect(find.text('15 Br'), findsWidgets);

    await tester.tap(tabFinder('ቀሪ እቃ')); // Round 6: D4
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('Abebe Kebede'), findsWidgets);
    expect(find.text('Sugar 1kg'), findsWidgets);
    expect(find.text('Waiting by customer'), findsOneWidget);
  });

  testWidgets('a negative profit day renders without an exception', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.runAsync(() async {
      await tester.pumpWidget(screen(_LossReporting(db)));
      for (var i = 0; i < 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
      }
    });
    await tester.tap(tabFinder('Profit & loss'));
    await settle(tester);
    expect(tester.takeException(), isNull);
    expect(find.byType(BestDayBars), findsOneWidget);
  });
}
