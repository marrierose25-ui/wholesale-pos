import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  late SaleRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteSaleRepository(db);

    // Insert foreign key dependencies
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
    // New sales are inventory-only: every line needs a stocked product in a
    // POS-enabled store.
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
  });

  tearDown(() async {
    await db.close();
  });

  Sale buildSale({
    required String id,
    required String receiptNumber,
    required List<SaleItem> items,
    String? customerName,
    int totalMinorUnits = 5000,
  }) {
    return Sale(
      id: id,
      receiptNumber: receiptNumber,
      cashierId: 'user-1',
      deviceId: 'device-1',
      shiftId: 'shift-1',
      customerName: customerName,
      subtotalMinorUnits: totalMinorUnits,
      discountMinorUnits: 0,
      totalMinorUnits: totalMinorUnits,
      amountPaidMinorUnits: totalMinorUnits,
      changeMinorUnits: 0,
      createdAt: DateTime.now(),
      items: items,
    );
  }

  test(
    'Saves a complete sale with numeric quantity lines transactionally',
    () async {
      final sale = buildSale(
        id: 'sale-1',
        receiptNumber: 'REC-001',
        totalMinorUnits: 5000,
        items: [
          sellableSaleItem(
            id: 'item-1',
            saleId: 'sale-1',
            productName: 'Sugar',
            unitPriceMinorUnits: 5000,
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 5000,
          ),
        ],
      );

      await repository.saveSale(sale);

      final sales = await db.query('sales');
      expect(sales.length, 1);

      final items = await db.query('sale_items');
      expect(items.length, 1);
      expect(items.first['quantity_text'], '1');
      expect(items.first['billing_quantity_milliunits'], 1000);

      final logs = await db.query('audit_logs');
      expect(logs.length, 1);
    },
  );

  test('Rejects a line without a numeric billing quantity', () async {
    // "2 boxes and 1 piece" cannot be a number; new sales may no longer be
    // billed by a hand-entered amount — every line needs a real quantity.
    final sale = buildSale(
      id: 'sale-2',
      receiptNumber: 'REC-002',
      totalMinorUnits: 137500,
      customerName: 'Kebede Trading',
      items: [
        SaleItem(
          id: 'item-2',
          saleId: 'sale-2',
          productId: 'prod-1',
          stockStoreId: 'store-1',
          productNameSnapshot: 'Berbere',
          unitPriceSnapshotMinorUnits: 25000,
          quantityText: '2 boxes and 1 piece',
          billingQuantityMilliunits: null,
          lineTotalMinorUnits: 137500,
          notes: 'mixed boxes',
        ),
      ],
    );

    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sale_items'), isEmpty);
  });

  test('Rejects a line total that does not match price and quantity', () async {
    // The cashier described "2 boxes" but the total is for a single box.
    // The repository must refuse rather than silently misinterpret.
    final sale = buildSale(
      id: 'sale-3',
      receiptNumber: 'REC-003',
      totalMinorUnits: 5000,
      items: [
        sellableSaleItem(
          id: 'item-3',
          saleId: 'sale-3',
          productName: 'Sugar',
          unitPriceMinorUnits: 5000,
          billingQuantityMilliunits: 2000,
          lineTotalMinorUnits: 5000, // correct value would be 10000
        ),
      ],
    );

    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('sale_items'), isEmpty);
  });

  test('Rejects a free-text manual line', () async {
    // Manual sale lines are gone for new sales: productId 'MANUAL' can never
    // carry a stock deduction, so the write is refused outright.
    final sale = buildSale(
      id: 'sale-4',
      receiptNumber: 'REC-004',
      totalMinorUnits: 0,
      items: [
        SaleItem(
          id: 'item-4',
          saleId: 'sale-4',
          productId: 'MANUAL',
          productNameSnapshot: 'Sugar',
          unitPriceSnapshotMinorUnits: 5000,
          quantityText: 'some bags',
          billingQuantityMilliunits: null,
          lineTotalMinorUnits: 0,
        ),
      ],
    );

    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
  });

  test('Rejects an inventory line without a selected store', () async {
    final sale = buildSale(
      id: 'sale-4b',
      receiptNumber: 'REC-004B',
      totalMinorUnits: 5000,
      items: [
        SaleItem(
          id: 'item-4b',
          saleId: 'sale-4b',
          productId: 'prod-1',
          productNameSnapshot: 'Sugar',
          unitPriceSnapshotMinorUnits: 5000,
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 5000,
        ),
      ],
    );

    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('stock_movements'), isEmpty);
  });

  test('rejects a sale when its referenced shift is closed', () async {
    await db.update(
      'shifts',
      {'status': 'CLOSED'},
      where: 'id = ?',
      whereArgs: ['shift-1'],
    );
    final sale = buildSale(
      id: 'closed-shift-sale',
      receiptNumber: 'REC-CLOSED',
      totalMinorUnits: 100,
      items: [
        sellableSaleItem(
          id: 'closed-item',
          saleId: 'closed-shift-sale',
          productName: 'Manual item',
          unitPriceMinorUnits: 100,
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 100,
        ),
      ],
    );

    await expectLater(repository.saveSale(sale), throwsException);
    expect(await db.query('sales'), isEmpty);
    expect(await db.query('audit_logs'), isEmpty);
  });

  group('getSales search', () {
    late String sugarSaleId;
    late String flourSaleId;

    setUp(() async {
      sugarSaleId = 'sale-sugar';
      flourSaleId = 'sale-flour';
      await repository.saveSale(
        buildSale(
          id: sugarSaleId,
          receiptNumber: 'REC-SUGAR',
          totalMinorUnits: 5000,
          customerName: 'Kebede Trading',
          items: [
            sellableSaleItem(
              id: 'item-sugar',
              saleId: sugarSaleId,
              productName: 'Sugar 50kg',
              unitPriceMinorUnits: 5000,
              billingQuantityMilliunits: 1000,
              lineTotalMinorUnits: 5000,
              quantityText: '1 bag',
              notes: 'deliver tomorrow',
            ),
          ],
        ),
      );
      await repository.saveSale(
        buildSale(
          id: flourSaleId,
          receiptNumber: 'REC-FLOUR',
          totalMinorUnits: 1500,
          items: [
            sellableSaleItem(
              id: 'item-flour',
              saleId: flourSaleId,
              productName: 'Flour',
              unitPriceMinorUnits: 1500,
              billingQuantityMilliunits: 1000,
              lineTotalMinorUnits: 1500,
            ),
          ],
        ),
      );
    });

    test('finds sales by product name', () async {
      final sales = await repository.getSales(searchQuery: 'sugar');
      expect(sales.length, 1);
      expect(sales.first.id, sugarSaleId);
      expect(sales.first.items.first.productNameSnapshot, 'Sugar 50kg');
    });

    test('finds sales by customer name', () async {
      final sales = await repository.getSales(searchQuery: 'kebede');
      expect(sales.length, 1);
      expect(sales.first.id, sugarSaleId);
    });

    test('finds sales by cashier username', () async {
      final sales = await repository.getSales(searchQuery: 'abebe');
      expect(sales.length, 2);
    });

    test('finds sales by quantity text and notes', () async {
      expect((await repository.getSales(searchQuery: 'bag')).map((s) => s.id), [
        sugarSaleId,
      ]);
      expect(
        (await repository.getSales(searchQuery: 'deliver')).map((s) => s.id),
        [sugarSaleId],
      );
    });

    test('never matches receipt numbers', () async {
      // Receipt numbers are internal identifiers; searching them must find
      // nothing even though they exist on the rows.
      expect(await repository.getSales(searchQuery: 'REC-SUGAR'), isEmpty);
      expect(await repository.getSales(searchQuery: 'rec'), isEmpty);
    });

    test('LIKE wildcards in the query match literally', () async {
      expect(await repository.getSales(searchQuery: '%'), isEmpty);
      expect(await repository.getSales(searchQuery: '_'), isEmpty);
      expect(await repository.getSales(searchQuery: 'S_gar'), isEmpty);
    });

    test('filters by status', () async {
      await repository.voidSale(sugarSaleId, 'user-1', 'wrong entry');
      final voided = await repository.getSales(status: 'VOIDED');
      expect(voided.length, 1);
      expect(voided.first.id, sugarSaleId);
      final completed = await repository.getSales(status: 'COMPLETED');
      expect(completed.length, 1);
      expect(completed.first.id, flourSaleId);
    });
  });
  // F-002: native repository reads enforce feature-tick authorization, mirroring
  // the cloud pos-api RBAC. Owners bypass; staff must hold the relevant tick.
  group('F-002 authorization', () {
    Future<void> insertStaff({
      required String id,
      required String username,
      required List<String> permissions,
    }) async {
      await db.insert('users', {
        'id': id,
        'username': username,
        'password_hash': 'x',
        'salt': 'x',
        'role': 'CASHIER',
        'is_active': 1,
        'permissions': jsonEncode(permissions),
        'created_at': DateTime.now().toIso8601String(),
      });
    }

    test('getSales rejects staff without history/register_history', () async {
      await insertStaff(
        id: 'staff-no-ticks',
        username: 'sak',
        permissions: const [],
      );
      await expectLater(
        repository.getSales(userId: 'staff-no-ticks'),
        throwsException,
      );
      await insertStaff(
        id: 'staff-history',
        username: 'sak2',
        permissions: const ['history'],
      );
      expect(
        (await repository.getSales(userId: 'staff-history')).isEmpty,
        isTrue,
      );
      expect((await repository.getSales(userId: 'user-1')).isEmpty, isTrue);
    });

    test('a register_history tick also opens the history reads', () async {
      // The alias was added to the allowed set *beside* the required tick, so a
      // staff account holding only register_history — the tick the web admin
      // grants for the Register History tab — was admitted by `search_sales`
      // and refused here. Same account, two answers.
      await insertStaff(
        id: 'staff-register-history',
        username: 'sak6',
        permissions: const ['register_history'],
      );
      expect(
        (await repository.getSales(userId: 'staff-register-history')).isEmpty,
        isTrue,
      );
    });

    test('getDashboardStats requires the dashboard tick', () async {
      await insertStaff(
        id: 'staff-no-ticks',
        username: 'sak',
        permissions: const [],
      );
      await expectLater(
        repository.getDashboardStats(userId: 'staff-no-ticks'),
        throwsException,
      );
      await insertStaff(
        id: 'staff-dashboard',
        username: 'sak3',
        permissions: const ['dashboard'],
      );
      expect(
        (await repository.getDashboardStats(userId: 'staff-dashboard'))
            .isNotEmpty,
        isTrue,
      );
      expect(
        (await repository.getDashboardStats(userId: 'user-1')).isNotEmpty,
        isTrue,
      );
    });

    test('getProductSalesSummary requires the reports tick', () async {
      await insertStaff(
        id: 'staff-no-ticks',
        username: 'sak',
        permissions: const [],
      );
      await expectLater(
        repository.getProductSalesSummary(userId: 'staff-no-ticks'),
        throwsException,
      );
      await insertStaff(
        id: 'staff-reports',
        username: 'sak4',
        permissions: const ['reports'],
      );
      expect(
        (await repository.getProductSalesSummary(userId: 'staff-reports'))
            .isEmpty,
        isTrue,
      );
      expect(
        (await repository.getProductSalesSummary(userId: 'user-1')).isEmpty,
        isTrue,
      );
    });

    test('getAuditLogs requires the audit tick', () async {
      await insertStaff(
        id: 'staff-no-ticks',
        username: 'sak',
        permissions: const [],
      );
      await expectLater(
        repository.getAuditLogs(userId: 'staff-no-ticks'),
        throwsException,
      );
      await insertStaff(
        id: 'staff-audit',
        username: 'sak5',
        permissions: const ['audit'],
      );
      expect(
        (await repository.getAuditLogs(userId: 'staff-audit')).isEmpty,
        isTrue,
      );
      expect((await repository.getAuditLogs(userId: 'user-1')).isEmpty, isTrue);
    });

    test('getPendingVoidRequests is owner-only', () async {
      await insertStaff(
        id: 'staff-no-ticks',
        username: 'sak',
        permissions: const [],
      );
      await expectLater(
        repository.getPendingVoidRequests(userId: 'staff-no-ticks'),
        throwsException,
      );
      expect(
        (await repository.getPendingVoidRequests(userId: 'user-1')).isEmpty,
        isTrue,
      );
    });
  });

  group('auto picklist', () {
    test(
      'a sale at an auto-picklist store generates a linked warehouse picklist',
      () async {
        await db.update(
          'stores',
          {'auto_picklist': 1},
          where: 'id = ?',
          whereArgs: ['store-1'],
        );
        final sale = buildSale(
          id: 'sale-auto-1',
          receiptNumber: 'REC-A1',
          totalMinorUnits: 10000,
          customerName: 'Kebede Trading',
          items: [
            sellableSaleItem(
              id: 'item-a1',
              saleId: 'sale-auto-1',
              productName: 'Sugar',
              unitPriceMinorUnits: 5000,
              billingQuantityMilliunits: 2000,
              lineTotalMinorUnits: 10000,
            ),
          ],
        );

        await repository.saveSale(sale);

        final picklists = await db.query('picklists');
        expect(picklists, hasLength(1));
        expect(picklists.single['sale_id'], 'sale-auto-1');
        expect(picklists.single['customer_name'], 'Kebede Trading');
        expect(picklists.single['status'], 'PENDING');

        final lines = await db.query('picklist_items');
        expect(lines, hasLength(1));
        expect(lines.single['product_name'], 'Sugar');
        expect(lines.single['requested_qty'], 2);
        expect(lines.single['unit'], 'piece');
        expect(lines.single['unit_price_minor_units'], 5000);
      },
    );

    test('a sale at a store without auto-picklist creates no picklist', () async {
      final sale = buildSale(
        id: 'sale-auto-2',
        receiptNumber: 'REC-A2',
        totalMinorUnits: 5000,
        items: [
          sellableSaleItem(
            id: 'item-a2',
            saleId: 'sale-auto-2',
            productName: 'Sugar',
            unitPriceMinorUnits: 5000,
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 5000,
          ),
        ],
      );

      await repository.saveSale(sale);

      expect(await db.query('picklists'), isEmpty);
    });

    test(
      'completing the auto picklist stamps the sale as warehouse-fulfilled',
      () async {
        await db.update(
          'stores',
          {'auto_picklist': 1},
          where: 'id = ?',
          whereArgs: ['store-1'],
        );
        final sale = buildSale(
          id: 'sale-auto-3',
          receiptNumber: 'REC-A3',
          totalMinorUnits: 5000,
          items: [
            sellableSaleItem(
              id: 'item-a3',
              saleId: 'sale-auto-3',
              productName: 'Sugar',
              unitPriceMinorUnits: 5000,
              billingQuantityMilliunits: 1000,
              lineTotalMinorUnits: 5000,
            ),
          ],
        );
        await repository.saveSale(sale);

        final picklists = await SqflitePicklistRepository(db).getPicklists();
        expect(picklists, hasLength(1));
        final picklist = picklists.single;
        final lines = await SqflitePicklistRepository(db).getItems(
          picklist.id,
        );
        expect(lines, hasLength(1));

        // Fulfil every line → the header derives COMPLETED.
        await SqflitePicklistRepository(db).updateItemQuantities(
          picklist.id,
          [
            PicklistItem(
              id: lines.single.id,
              picklistId: picklist.id,
              productName: lines.single.productName,
              requestedQty: lines.single.requestedQty,
              takenQty: lines.single.requestedQty,
              unit: lines.single.unit,
              unitPriceMinorUnits: lines.single.unitPriceMinorUnits,
              lineTotalMinorUnits: lines.single.lineTotalMinorUnits,
              updatedAt: DateTime.now(),
            ),
          ],
        );

        final sales = await repository.getSales();
        final fulfilled = sales.firstWhere((s) => s.id == 'sale-auto-3');
        expect(fulfilled.warehouseFulfilledAt, isNotNull);
      },
    );
  });
}
