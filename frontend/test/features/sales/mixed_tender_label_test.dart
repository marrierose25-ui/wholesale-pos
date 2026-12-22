import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';
import 'package:wholesale_pos_app/features/sales/sale_details.dart';

import '../../helpers/sale_fixtures.dart';

// CR-13: a MIXED sale collects two tenders at once and leaves a third on
// credit. Labelling it "Cash" tells the owner the till took money it never
// received and hides the credit part entirely. The shared history label and
// the Round 3 sale preview's Payments tab must both show the split.
void main() {
  late Database db;
  late SaleRepository sales;
  late User owner;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    sales = SqfliteSaleRepository(db);
    owner = User(
      id: 'u-1',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
    await db.insert('users', {
      'id': 'u-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': DateTime.now().toIso8601String(),
    });
    await db.insert('devices', {
      'id': 'dev-1',
      'name': 'Till',
      'platform': 'Windows',
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-1',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': DateTime.now().toIso8601String(),
    });
    await seedSellableStock(db, storeId: 'store-1', productId: 'prod-1');
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': DateTime.now().toIso8601String(),
    });
  });

  tearDown(() async {
    await db.close();
  });

  SalePayment pay(String method, int amount) => SalePayment(
    id: 'pay-$method',
    saleId: 's-1',
    method: method,
    amountMinorUnits: amount,
    createdAt: DateTime(2026, 12, 12, 10, 30),
  );

  Sale saleWith({
    required String method,
    required int total,
    List<SalePayment> payments = const [],
    String? customerId,
    String? customerName,
  }) {
    final paidNow = payments
        .where((p) => p.method == 'CASH' || p.method == 'BANK')
        .fold<int>(0, (sum, p) => sum + p.amountMinorUnits);
    return Sale(
      id: 's-1',
      receiptNumber: 'R-1',
      cashierId: 'u-1',
      cashierName: 'owner',
      deviceId: 'dev-1',
      shiftId: 'shift-1',
      customerId: customerId,
      customerName: customerName,
      paymentMethod: method,
      subtotalMinorUnits: total,
      discountMinorUnits: 0,
      totalMinorUnits: total,
      amountPaidMinorUnits:
          method == 'MIXED' && payments.isNotEmpty ? paidNow : total,
      changeMinorUnits: 0,
      createdAt: DateTime(2026, 12, 12, 10, 30),
      items: [
        sellableSaleItem(
          id: 'i-1',
          saleId: 's-1',
          unitPriceMinorUnits: total,
        ),
      ],
      payments: payments,
    );
  }

  /// The 1000 cash + 500 bank + 300 loan sale from the task.
  Sale mixedSale() => saleWith(
    method: 'MIXED',
    total: 1800,
    customerId: 'c-1',
    customerName: 'Almaz',
    payments: [pay('CASH', 1000), pay('BANK', 500), pay('LOAN', 300)],
  );

  group('salePaymentLabel', () {
    test('a MIXED sale names all three tender parts', () {
      final sale = mixedSale();
      expect(
        salePaymentLabel(sale),
        'Cash + Bank + Credit',
      );
      expect(salePaidBy(sale, 'CASH'), 1000);
      expect(salePaidBy(sale, 'BANK'), 500);
      expect(salePaidBy(sale, 'LOAN'), 300);
    });

    test('a cash sale still reads as plain Cash', () {
      expect(
        salePaymentLabel(
          saleWith(method: 'CASH', total: 700, payments: [pay('CASH', 700)]),
        ),
        'Cash',
      );
    });

    test('a loan sale still reads as plain Credit', () {
      expect(
        salePaymentLabel(
          saleWith(
            method: 'LOAN',
            total: 900,
            customerId: 'c-1',
            customerName: 'Almaz',
            payments: [pay('LOAN', 900)],
          ),
        ),
        'Credit',
      );
    });

    test('a mixed sale with no stored rows falls back to the header', () {
      // Rows written before sale_payments existed have no split to show.
      expect(
        salePaymentLabel(saleWith(method: 'MIXED', total: 1800)),
        'Mixed',
      );
    });
  });

  test('the repository keeps every tender row of a MIXED sale', () async {
    await sales.saveSale(mixedSale());
    final reloaded = await sales.getSales(userId: owner.id);
    expect(reloaded, hasLength(1));
    final sale = reloaded.single;
    expect(sale.payments.map((p) => p.method), ['CASH', 'BANK', 'LOAN']);
    expect(sale.payments.map((p) => p.amountMinorUnits), [1000, 500, 300]);
    expect(sale.totalMinorUnits, 1800);
  });

  group('SalePreviewScreen payments tab', () {
    Future<void> openPayments(WidgetTester tester, Sale sale) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showSaleDetails(
                    context: context,
                    sale: sale,
                    repository: sales,
                    currentUser: owner,
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AppSegmented),
          matching: find.text('Payments'),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('a MIXED sale spells out the split', (tester) async {
      await openPayments(tester, mixedSale());
      expect(find.text('Cash'), findsOneWidget);
      expect(find.text('Bank transfer'), findsOneWidget);
      expect(find.text('Credit'), findsWidgets);
      expect(find.textContaining('10.00'), findsWidgets);
      expect(find.textContaining('5.00'), findsWidgets);
      expect(find.textContaining('3.00'), findsWidgets);
    });

    testWidgets('a cash sale keeps a single row', (tester) async {
      await openPayments(
        tester,
        saleWith(method: 'CASH', total: 700, payments: [pay('CASH', 700)]),
      );
      expect(find.text('Cash'), findsOneWidget);
      expect(find.text('Bank transfer'), findsNothing);
      expect(find.textContaining('7.00'), findsWidgets);
    });

    testWidgets('a bank sale keeps a single row', (tester) async {
      await openPayments(
        tester,
        saleWith(method: 'BANK', total: 700, payments: [pay('BANK', 700)]),
      );
      expect(find.text('Bank transfer'), findsOneWidget);
      expect(find.text('Cash'), findsNothing);
      expect(find.textContaining('7.00'), findsWidgets);
    });
  });
}
