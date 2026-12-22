import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

// Round 3 owner walkthrough as one repository-level flow: sell, edit, take a
// cash movement, collect later, cancel the remainder, save a bulk order — then
// check the perpetual drawer and stock agree. Repository assertions are used
// here because the same numbers feed every Round 3 screen (register, reports,
// pickups, inventory) through the shared contracts.
void main() {
  late Database db;
  late SaleRepository sales;
  late PickupRepository pickups;
  late ShiftRepository shifts;
  late BulkOrderRepository bulkOrders;
  late User owner;
  final now = DateTime(2026, 8, 8, 9);

  Future<int> stock() async {
    final rows = await db.query(
      'store_inventory',
      columns: ['on_hand_milliunits'],
      where: 'store_id = ? AND product_id = ?',
      whereArgs: ['store-1', 'prod-1'],
    );
    return (rows.first['on_hand_milliunits'] as num).toInt();
  }

  Future<void> saveSale({
    required String id,
    required String receipt,
    required String method,
    required int total,
    int quantity = 1000,
    bool collectLater = false,
    String? customerId,
    int? takeNow,
    List<SalePayment> payments = const [],
  }) async {
    await sales.saveSale(
      Sale(
        id: id,
        receiptNumber: receipt,
        cashierId: 'u-owner',
        deviceId: 'dev-1',
        shiftId: 'shift-1',
        paymentMethod: method,
        collectLater: collectLater,
        customerId: customerId,
        customerName: customerId == null ? null : 'Almaz',
        subtotalMinorUnits: total,
        discountMinorUnits: 0,
        totalMinorUnits: total,
        amountPaidMinorUnits: method == 'MIXED'
            ? payments
                  .where((p) => p.method != 'LOAN')
                  .fold<int>(0, (s, p) => s + p.amountMinorUnits)
            : total,
        changeMinorUnits: 0,
        createdAt: now.add(const Duration(hours: 1)),
        items: [
          SaleItem(
            id: 'item-$id',
            saleId: id,
            productId: 'prod-1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar 50kg',
            unitPriceSnapshotMinorUnits: 5000,
            quantityText: '1 bag',
            billingQuantityMilliunits: quantity,
            takeNowBillingMilliunits: takeNow,
            lineTotalMinorUnits: total,
          ),
        ],
        payments: payments,
      ),
    );
  }

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    pickups = SqflitePickupRepository(db);
    shifts = SqfliteShiftRepository(db);
    bulkOrders = SqfliteBulkOrderRepository(db);
    owner = User(
      id: 'u-owner',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    final stamp = now.toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': stamp,
    });
    await db.insert('devices', {
      'id': 'dev-1',
      'name': 'Till 1',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 5000,
      'status': 'OPEN',
      'opened_at': stamp,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Main Store',
      'pos_direct_deduction': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Sugar 50kg',
      'code': 'SGR50',
      'unit': 'bag',
      'selling_price_minor_units': 5000,
      'bought_price_minor_units': 3000,
      'is_active': 1,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 10000,
      'reorder_milliunits': 0,
      'created_at': stamp,
      'updated_at': stamp,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': stamp,
    });
  });

  tearDown(() async {
    await db.close();
  });

  test('the Round 3 owner flow keeps drawer and stock in step', () async {
    // 1. A cash sale takes two bags out of stock and puts 10,000 in the till.
    await saveSale(
      id: 'sale-cash',
      receipt: 'REC-1',
      method: 'CASH',
      total: 10000,
      quantity: 2000,
    );
    expect(await stock(), 8000);

    // 2. The owner edits it down to one bag; the receipt keeps its number.
    await sales.editSale(
      SaleEdit(
        saleId: 'sale-cash',
        expectedRevision: 0,
        newLines: [
          SaleEditLine(
            productId: 'prod-1',
            unitIndex: 0,
            quantityMilliunits: 1000,
            unitPriceMinorUnits: 5000,
          ),
        ],
        newPayments: const SalePaymentSplit(cash: 5000, bank: 0, loan: 0),
        kind: 'RETURN',
        note: 'One bag returned',
      ),
      userId: owner.id,
    );
    expect(await stock(), 9000);
    final edited = await sales.getSales(userId: owner.id);
    expect(edited.single.receiptNumber, 'REC-1');
    expect(edited.single.editCount, 1);
    expect(
      edited.single.items.single.quantityText,
      '1 bag',
      reason: 'G3: the edited line keeps the billed unit',
    );
    expect(await sales.getSaleRevisions('sale-cash', userId: owner.id),
        hasLength(1));

    // 3. A till top-up is money in without a sale.
    await db.insert('cash_movements', {
      'id': 'mv-topup',
      'shift_id': 'shift-1',
      'type': 'DEPOSIT',
      'amount_minor_units': 5000,
      'reason': 'Float top-up',
      'created_at': now.add(const Duration(hours: 2)).toIso8601String(),
      'user_id': owner.id,
    });

    // 4. A collect-later sale leaves stock now; the customer takes one bag.
    await saveSale(
      id: 'sale-later',
      receipt: 'REC-2',
      method: 'LOAN',
      total: 10000,
      quantity: 2000,
      collectLater: true,
      customerId: 'c-1',
      takeNow: 0,
    );
    expect(await stock(), 7000);
    final waitingBefore = await pickups.listWaiting();
    final later = waitingBefore.firstWhere((o) => o.saleId == 'sale-later');
    expect(later.lines.single.waitingMilliunits, 2000);
    await pickups.recordPickup(
      saleId: 'sale-later',
      quantitiesMilliunits: {'item-sale-later': 1000},
      userId: owner.id,
    );
    var waiting = await pickups.listWaiting();
    expect(
      waiting.firstWhere((o) => o.saleId == 'sale-later')
          .lines
          .single
          .waitingMilliunits,
      1000,
    );

    // 5. Cancelling the rest returns stock without inventing a second pickup.
    await pickups.cancelRemainder(
      saleId: 'sale-later',
      cancelMilliunits: {'item-sale-later': 1000},
      refundMethod: 'CASH',
      userId: owner.id,
    );
    waiting = await pickups.listWaiting();
    expect(waiting.any((o) => o.saleId == 'sale-later'), isFalse);
    expect(await stock(), 8000);

    // 6. A faktur takes its goods out of stock when it is created (Round 5
    // M2); unpaid, it never changes the drawer.
    final bulk = BulkOrder(
      id: 'bo-1',
      orderNo: 1,
      customerId: 'c-1',
      storeId: 'store-1',
      status: 'OPEN',
      createdBy: owner.id,
      createdAt: now,
      updatedAt: now,
      customerName: 'Almaz',
      lines: [
        BulkOrderLine(
          id: 'bo-line-1',
          orderId: 'bo-1',
          lineNo: 1,
          productId: 'prod-1',
          productNameSnapshot: 'Sugar 50kg',
          quantityMilliunits: 1000,
          listPriceMinorUnits: 5000,
          unitPriceMinorUnits: 5000,
          workersPriceMinorUnits: 500,
          createdAt: now,
          updatedAt: now,
        ),
      ],
    );
    // Round 4: I1 - bulk orders need a customer on the bulk-order list.
    await db.insert('bulk_customers', {
      'id': 'bc-1',
      'customer_id': 'c-1',
      'added_by': owner.id,
      'created_at': now.toIso8601String(),
      'updated_at': now.toIso8601String(),
    });
    await bulkOrders.save(order: bulk, userId: owner.id);
    await bulkOrders.markPaidStep('bo-1', userId: owner.id);
    final report = await bulkOrders.report(
      // check() stamps "now", so use a range that includes the test clock.
      from: DateTime(2026, 1, 1),
      to: DateTime(2027, 1, 1),
    );
    expect(report.itemsTotalMinorUnits, 5000);
    expect(report.rows.single.workersTotalMinorUnits, 500);
    expect(await stock(), 7000);

    // 7. The perpetual register agrees with the day's actual cash flows.
    final days = await shifts.listRegisterDays(
      DateRange(start: DateTime(2026, 8, 8), end: DateTime(2026, 8, 9)),
      userId: owner.id,
    );
    expect(days, isNotEmpty, reason: 'the flow must produce a register day');
    final day = days.first;
    expect(day.cashSales, 5000, reason: 'the edit took 5,000 back out');
    expect(day.creditsIn, 5000, reason: 'the float top-up');
    expect(day.salesCount, 1, reason: 'only the cash sale counts as cash');
    // The edit and the cancel refund are stamped with the real clock (December
    // in a test run), so they fall after this pinned August day and do not
    // reduce its drawer; the sale and the top-up do.
    expect(day.drawerEnd, day.drawerStart + 10000);
  });
}
