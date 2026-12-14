import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/reporting.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Task 2.1 — F4 core reporting on the native engine.
///
/// One hand-computed fixture of sales, header discounts, a void, a pre-tracking
/// sale, stock losses, a transfer and a sourced adjustment. The same fixture
/// and the same expected numbers run as a psql test in
/// `backend/supabase/tests/reporting_pnl/reporting_pnl_test.sql`; if the two
/// disagree, the web and the till report different money.
void main() {
  late Database db;
  late ReportingRepository reporting;

  final day1 = DateTime(2027, 2, 10, 10);
  final day2 = DateTime(2027, 2, 11, 9, 30);
  final voidedDay = DateTime(2027, 2, 11, 11);
  final beforeTracking = DateTime(2027, 1, 5, 10);
  final from = DateTime(2027, 2, 1);
  final to = DateTime(2027, 3, 1);

  DateTime at(DateTime moment) => moment;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    reporting = SqfliteReportingRepository(db);
    final now = DateTime(2027, 1, 1).toIso8601String();

    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': now,
    });
    // A staff account holding `reports` but not `cost_profit`, plus one
    // holding neither: the profit reports must refuse both.
    await db.insert('users', {
      'id': 'cashier',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'CASHIER',
      'permissions': '["reports"]',
      'is_active': 1,
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'dev',
      'name': 'PC',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'sh',
      'cashier_id': 'owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': now,
    });
    await db.insert('stores', {
      'id': 'store-a',
      'name': 'Main',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('stores', {
      'id': 'store-b',
      'name': 'Branch',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });

    // p1 Sugar: Carton of 12 Pieces, average 5.00 per Piece.
    // p2 Soap:  Pieces only, average 2.50 per Piece.
    // p3 Salt:  Pieces only, no average cost (unknown).
    Future<void> product(
      String id,
      String name,
      String code,
      String unit,
      int? avgCostMm,
      String? packUnits,
    ) async {
      await db.insert('products', {
        'id': id,
        'name': name,
        'code': code,
        'unit': unit,
        'pack_units_json': packUnits,
        'selling_price_minor_units': 60000,
        'bought_price_minor_units': 0,
        'avg_cost_mm': avgCostMm,
        'is_active': 1,
        'created_at': now,
        'updated_at': now,
      });
    }

    await product(
      'p1',
      'Sugar',
      'RP1',
      'Carton',
      5000000,
      '[{"unit":"Piece","factor_milliunits":12000}]',
    );
    await product('p2', 'Soap', 'RP2', 'Piece', 2500000, null);
    await product('p3', 'Salt', 'RP3', 'Piece', null, null);

    Future<void> sale({
      required String id,
      required String receipt,
      required DateTime createdAt,
      required int subtotal,
      required int discount,
      required String status,
    }) async {
      await db.insert('sales', {
        'id': id,
        'receipt_number': receipt,
        'cashier_id': 'owner',
        'device_id': 'dev',
        'shift_id': 'sh',
        'payment_method': 'CASH',
        'subtotal_minor_units': subtotal,
        'discount_minor_units': discount,
        'total_minor_units': subtotal - discount,
        'amount_paid_minor_units': subtotal - discount,
        'change_minor_units': 0,
        'status': status,
        'created_at': createdAt.toIso8601String(),
      });
    }

    Future<void> line({
      required String id,
      required String saleId,
      required String productId,
      required String name,
      required int price,
      required String qtyText,
      required int? billing,
      required int? factor,
      required int lineTotal,
      required int? unitCostMm,
    }) async {
      await db.insert('sale_items', {
        'id': id,
        'sale_id': saleId,
        'product_id': productId,
        'product_name_snapshot': name,
        'unit_price_snapshot_minor_units': price,
        'quantity_text': qtyText,
        'billing_quantity_milliunits': billing,
        'unit_factor_milliunits': factor,
        'line_discount_minor_units': 0,
        'line_total_minor_units': lineTotal,
        'unit_cost_mm': unitCostMm,
      });
    }

    // S1: a 1001 header discount over lines 120000 and 35000.
    await sale(
      id: 's1',
      receipt: 'RP-1',
      createdAt: at(day1),
      subtotal: 155000,
      discount: 1001,
      status: 'COMPLETED',
    );
    // 2 cartons of 12 = 24 pieces; cost 24 * 5.00 = 120000.
    await line(
      id: 'l1',
      saleId: 's1',
      productId: 'p1',
      name: 'Sugar',
      price: 60000,
      qtyText: '2 carton',
      billing: 2000,
      factor: 12000,
      lineTotal: 120000,
      unitCostMm: 5000000,
    );
    // 5 pieces at 2.50 = 12500 cost.
    await line(
      id: 'l2',
      saleId: 's1',
      productId: 'p2',
      name: 'Soap',
      price: 7000,
      qtyText: '5 piece',
      billing: 5000,
      factor: 1000,
      lineTotal: 35000,
      unitCostMm: 2500000,
    );

    await sale(
      id: 's2',
      receipt: 'RP-2',
      createdAt: at(day2),
      subtotal: 30000,
      discount: 0,
      status: 'COMPLETED',
    );
    await line(
      id: 'l3',
      saleId: 's2',
      productId: 'p2',
      name: 'Soap',
      price: 7000,
      qtyText: '3 piece',
      billing: 3000,
      factor: 1000,
      lineTotal: 21000,
      unitCostMm: 2500000,
    );
    await line(
      id: 'l4',
      saleId: 's2',
      productId: 'p3',
      name: 'Salt',
      price: 9000,
      qtyText: '1 piece',
      billing: 1000,
      factor: 1000,
      lineTotal: 9000,
      unitCostMm: null,
    );

    // S3: voided — excluded entirely.
    await sale(
      id: 's3',
      receipt: 'RP-3',
      createdAt: at(voidedDay),
      subtotal: 10000,
      discount: 0,
      status: 'VOIDED',
    );
    await line(
      id: 'l5',
      saleId: 's3',
      productId: 'p2',
      name: 'Soap',
      price: 7000,
      qtyText: '1 piece',
      billing: 1000,
      factor: 1000,
      lineTotal: 10000,
      unitCostMm: 2500000,
    );

    // S4: sold before profit tracking started.
    await sale(
      id: 's4',
      receipt: 'RP-4',
      createdAt: at(beforeTracking),
      subtotal: 7000,
      discount: 0,
      status: 'COMPLETED',
    );
    await line(
      id: 'l6',
      saleId: 's4',
      productId: 'p2',
      name: 'Soap',
      price: 7000,
      qtyText: '1 piece',
      billing: 1000,
      factor: 1000,
      lineTotal: 7000,
      unitCostMm: 2500000,
    );

    Future<void> operation({
      required String id,
      required String kind,
      String storeId = 'store-a',
      String? toStoreId,
      String? sourceKind,
      String? sourceId,
    }) async {
      await db.insert('stock_operations', {
        'id': id,
        'kind': kind,
        'status': 'POSTED',
        'store_id': storeId,
        'to_store_id': toStoreId,
        'created_by': 'owner',
        'created_at': now,
        'posted_at': now,
        'source_kind': sourceKind,
        'source_id': sourceId,
      });
    }

    await operation(id: 'o1', kind: 'ADJUSTMENT');
    await operation(id: 'o2', kind: 'STOCKTAKE');
    await operation(id: 'o3', kind: 'TRANSFER', toStoreId: 'store-b');
    await operation(
      id: 'o4',
      kind: 'ADJUSTMENT',
      sourceKind: 'CANCELLATION',
      sourceId: 'x1',
    );

    Future<void> movement({
      required String id,
      required String operationId,
      required String kind,
      required String productId,
      required int qty,
      required DateTime occurredAt,
      required int? unitCostMm,
    }) async {
      await db.insert('stock_movements', {
        'id': id,
        'operation_id': operationId,
        'kind': kind,
        'store_id': 'store-a',
        'product_id': productId,
        'quantity_milliunits': qty,
        'occurred_at': occurredAt.toIso8601String(),
        'created_at': occurredAt.toIso8601String(),
        'created_by': 'owner',
        'status': 'APPLIED',
        'unit_cost_mm': unitCostMm,
      });
    }

    await movement(
      id: 'm1',
      operationId: 'o1',
      kind: 'ADJUSTMENT_OUT',
      productId: 'p1',
      qty: 2000,
      occurredAt: DateTime(2027, 2, 10, 12),
      unitCostMm: 5000000,
    );
    await movement(
      id: 'm2',
      operationId: 'o2',
      kind: 'STOCKTAKE_OUT',
      productId: 'p2',
      qty: 1000,
      occurredAt: DateTime(2027, 2, 11, 12),
      unitCostMm: 2500000,
    );
    await movement(
      id: 'm3',
      operationId: 'o3',
      kind: 'TRANSFER_OUT',
      productId: 'p1',
      qty: 5000,
      occurredAt: DateTime(2027, 2, 10, 13),
      unitCostMm: 5000000,
    );
    await movement(
      id: 'm4',
      operationId: 'o4',
      kind: 'ADJUSTMENT_OUT',
      productId: 'p1',
      qty: 1000,
      occurredAt: DateTime(2027, 2, 10, 14),
      unitCostMm: 5000000,
    );

    Future<void> stock(
      String id,
      String storeId,
      String productId,
      int onHand, {
      String? deletedAt,
    }) async {
      await db.insert('store_inventory', {
        'id': id,
        'store_id': storeId,
        'product_id': productId,
        'on_hand_milliunits': onHand,
        'reorder_milliunits': 0,
        'created_at': now,
        'updated_at': now,
        'deleted_at': deletedAt,
      });
    }

    await stock('si1', 'store-a', 'p1', 24000);
    await stock('si2', 'store-a', 'p2', 8000);
    await stock('si3', 'store-a', 'p3', 2000);
    await stock('si4', 'store-b', 'p2', 1000);
    await stock('si5', 'store-a', 'p2', 9999, deletedAt: now);

    // Schema v45 seeds this once at create time; the fixture rewrites it so
    // the pre-tracking sale has a known boundary.
    await db.insert('settings', {
      'key': 'profit_tracking_started_at',
      'value': DateTime(2027, 2, 1).toIso8601String(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  });

  tearDown(() async {
    await db.close();
  });

  test('profit summary matches the hand-computed fixture', () async {
    final summary = await reporting.profitSummary(
      from: from,
      to: to,
      userId: 'owner',
    );
    // Revenue: (120000-775) + (35000-226) + 21000 + 9000 = 183999.
    expect(summary.revenueMinor, 183999);
    // Cost: 120000 + 12500 + 7500 = 140000.
    expect(summary.costMinor, 140000);
    // Gross: the 9000 missing-cost line is excluded from profit.
    expect(summary.grossProfitMinor, 34999);
    expect(summary.stockLossMinor, 12500);
    expect(summary.netProfitMinor, 22499);
    // 34999 / 174999 tracked costed revenue = 20.00%.
    expect(summary.marginBasisPoints, 2000);
    expect(summary.salesCount, 2);
    expect(summary.missingCostLines, 1);
    expect(summary.trackingStartedAt, DateTime(2027, 2, 1));
  });

  test('a pre-tracking sale adds revenue but no profit', () async {
    final summary = await reporting.profitSummary(
      from: DateTime(2027, 1, 1),
      to: to,
      userId: 'owner',
    );
    // The January sale adds its 7000 and nothing else: cost, gross profit and
    // the margin basis are unchanged because it predates tracking.
    expect(summary.revenueMinor, 190999);
    expect(summary.costMinor, 140000);
    expect(summary.grossProfitMinor, 34999);
    expect(summary.marginBasisPoints, 2000);
    expect(summary.salesCount, 3);
    expect(summary.missingCostLines, 1);
  });

  test('a product filter narrows the same figures', () async {
    final summary = await reporting.profitSummary(
      from: from,
      to: to,
      productId: 'p2',
      userId: 'owner',
    );
    expect(summary.revenueMinor, 55774);
    expect(summary.costMinor, 20000);
    expect(summary.grossProfitMinor, 35774);
    expect(summary.stockLossMinor, 2500);
    expect(summary.netProfitMinor, 33274);
    expect(summary.salesCount, 2);
    expect(summary.missingCostLines, 0);
    // The other line of the discounted sale still carries its own share
    // (34774 = 35000 - 226), so filtering must not re-split the discount.
    expect(summary.revenueMinor, 34774 + 21000);
  });

  test('a period entirely before tracking has no profit figures', () async {
    final summary = await reporting.profitSummary(
      from: DateTime(2027, 1, 1),
      to: DateTime(2027, 2, 1),
      userId: 'owner',
    );
    expect(summary.revenueMinor, 7000);
    expect(summary.salesCount, 1);
    expect(summary.costMinor, isNull);
    expect(summary.grossProfitMinor, isNull);
    expect(summary.netProfitMinor, isNull);
    expect(summary.marginBasisPoints, isNull);
    expect(summary.stockLossMinor, 0);
  });

  test('a voided sale is excluded from every figure', () async {
    final losses = await reporting.stockLosses(
      from: DateTime(2027, 2, 11, 10),
      to: DateTime(2027, 2, 11, 11),
      userId: 'owner',
    );
    expect(losses, isEmpty);
    // A window holding only the voided sale: it contributes nothing.
    final summary = await reporting.profitSummary(
      from: DateTime(2027, 2, 11, 10),
      to: DateTime(2027, 2, 11, 12),
      userId: 'owner',
    );
    expect(summary.salesCount, 0);
    expect(summary.revenueMinor, 0);
  });

  test('profitByDay groups each business day', () async {
    final days = await reporting.profitByDay(
      from: from,
      to: to,
      userId: 'owner',
    );
    expect(days.map((d) => d.day).toList(), [
      DateTime(2027, 2, 10),
      DateTime(2027, 2, 11),
    ]);

    expect(days[0].revenueMinor, 153999);
    expect(days[0].costMinor, 132500);
    expect(days[0].grossProfitMinor, 21499);
    expect(days[0].stockLossMinor, 10000);
    expect(days[0].netProfitMinor, 11499);
    expect(days[0].marginBasisPoints, 1396);
    expect(days[0].salesCount, 1);

    expect(days[1].revenueMinor, 30000);
    expect(days[1].costMinor, 7500);
    expect(days[1].grossProfitMinor, 13500);
    expect(days[1].stockLossMinor, 2500);
    expect(days[1].netProfitMinor, 11000);
    expect(days[1].marginBasisPoints, 6429);
    expect(days[1].salesCount, 1);
  });

  test('itemProfit reports per-product quantity, revenue and profit', () async {
    final items = await reporting.itemProfit(
      from: from,
      to: to,
      limit: 50,
      sort: ItemProfitSort.revenue,
      userId: 'owner',
    );
    expect(items.length, 3);

    expect(items[0].productId, 'p1');
    expect(items[0].qtyMilliunits, 24000);
    expect(items[0].revenueMinor, 119225);
    expect(items[0].costMinor, 120000);
    expect(items[0].profitMinor, -775);
    expect(items[0].marginBasisPoints, -65);

    expect(items[1].productId, 'p2');
    expect(items[1].qtyMilliunits, 8000);
    expect(items[1].revenueMinor, 55774);
    expect(items[1].costMinor, 20000);
    expect(items[1].profitMinor, 35774);
    expect(items[1].marginBasisPoints, 6414);

    expect(items[2].productId, 'p3');
    expect(items[2].revenueMinor, 9000);
    expect(items[2].costMinor, isNull);
    expect(items[2].profitMinor, isNull);
  });

  test('itemProfit honours the sort and the limit', () async {
    final byQuantity = await reporting.itemProfit(
      from: from,
      to: to,
      limit: 1,
      sort: ItemProfitSort.quantity,
      userId: 'owner',
    );
    expect(byQuantity.length, 1);
    expect(byQuantity.single.productId, 'p1');

    final byProfit = await reporting.itemProfit(
      from: from,
      to: to,
      limit: 50,
      sort: ItemProfitSort.profit,
      userId: 'owner',
    );
    expect(byProfit.first.productId, 'p2');
  });

  test('inventoryValue values live stock at the average cost', () async {
    final all = await reporting.inventoryValue(userId: 'owner');
    expect(all.totalValueMinor, 142500);
    expect(all.itemCount, 4);
    expect(all.missingCostItems, 1);

    final storeA = await reporting.inventoryValue(
      storeId: 'store-a',
      userId: 'owner',
    );
    expect(storeA.totalValueMinor, 140000);
    expect(storeA.itemCount, 3);
    expect(storeA.missingCostItems, 1);
  });

  // P1: the native engine fails closed. A call with no identified user is
  // refused exactly like an account without `cost_profit`, on every method.
  test('refuses every report when no user is identified', () async {
    final refusals = <Future<Object?>>[
      reporting.profitSummary(from: from, to: to),
      reporting.profitByDay(from: from, to: to),
      reporting.itemProfit(
        from: from,
        to: to,
        limit: 50,
        sort: ItemProfitSort.revenue,
      ),
      reporting.inventoryValue(),
      reporting.stockLosses(from: from, to: to),
    ];
    for (final call in refusals) {
      await expectLater(
        call,
        throwsA(
          predicate(
            (e) => e.toString().contains('cost_profit'),
            'refused without cost_profit',
          ),
        ),
      );
    }
    // An empty id is not an identity either.
    await expectLater(
      reporting.profitSummary(from: from, to: to, userId: ''),
      throwsA(isA<Exception>()),
    );
  });

  test('refuses an account that holds reports but not cost_profit', () async {
    await expectLater(
      reporting.profitSummary(from: from, to: to, userId: 'cashier'),
      throwsA(
        predicate(
          (e) => e.toString().contains('cost_profit'),
          'refused without cost_profit',
        ),
      ),
    );
    await expectLater(
      reporting.inventoryValue(userId: 'cashier'),
      throwsA(isA<Exception>()),
    );
  });

  test('stockLosses excludes transfers and sourced adjustments', () async {
    final losses = await reporting.stockLosses(
      from: from,
      to: to,
      userId: 'owner',
    );
    expect(losses.length, 2);
    expect(losses[0].productId, 'p1');
    expect(losses[0].qtyMilliunits, 2000);
    expect(losses[0].lossMinor, 10000);
    expect(losses[0].movementCount, 1);
    expect(losses[1].productId, 'p2');
    expect(losses[1].lossMinor, 2500);
  });
}
