import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/features/dashboard/sales_by_day_screen.dart';
import 'package:wholesale_pos_app/features/sales/sale_details.dart';

import '../../helpers/sale_fixtures.dart';

// CR-13: a MIXED sale collects two tenders at once and leaves a third on
// credit. Labelling it "Cash" — which is what the fallback branch did — tells
// the owner the till took money it never received, and hides the credit part
// entirely. Both the ledger row and the detail sheet must show the split.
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
    await seedSellableStock(db, storeId: 'store-1', productId: 'p-1');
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
      amountPaidMinorUnits: total,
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

  Widget wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

  group('SaleLedgerRow', () {
    testWidgets('a MIXED sale shows all three tender parts', (tester) async {
      await tester.pumpWidget(wrap(SaleLedgerRow(sale: mixedSale())));
      await tester.pumpAndSettle();

      // Each part is named with its amount, so the owner can see that only
      // 1000 of the 1800 reached the drawer.
      expect(find.textContaining('Cash 10.00 Br'), findsOneWidget);
      expect(find.textContaining('Bank 5.00 Br'), findsOneWidget);
      expect(find.textContaining('Loan 3.00 Br'), findsOneWidget);
      // And it must never claim the whole sale was cash.
      expect(find.text('Cash'), findsNothing);
    });

    testWidgets('a cash sale still reads as plain Cash', (tester) async {
      await tester.pumpWidget(
        wrap(
          SaleLedgerRow(
            sale: saleWith(
              method: 'CASH',
              total: 700,
              payments: [pay('CASH', 700)],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Cash 7.00 Br'), findsOneWidget);
      expect(find.textContaining('Loan'), findsNothing);
    });

    testWidgets('a loan sale still reads as plain Loan', (tester) async {
      await tester.pumpWidget(
        wrap(
          SaleLedgerRow(
            sale: saleWith(
              method: 'LOAN',
              total: 900,
              customerId: 'c-1',
              customerName: 'Almaz',
              payments: [pay('LOAN', 900)],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Loan 9.00 Br'), findsOneWidget);
    });

    testWidgets('a mixed sale with no stored rows falls back to the header',
        (tester) async {
      // Rows written before sale_payments existed have no split to show.
      await tester.pumpWidget(
        wrap(SaleLedgerRow(sale: saleWith(method: 'MIXED', total: 1800))),
      );
      await tester.pumpAndSettle();
      expect(find.text('Mixed'), findsOneWidget);
    });
  });

  group('SaleDetailsSheet', () {
    Future<void> openSheet(WidgetTester tester, Sale sale) async {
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
    }

    testWidgets('a MIXED sale spells out the split', (tester) async {
      await openSheet(tester, mixedSale());

      expect(find.textContaining('Cash 10.00 Br'), findsOneWidget);
      expect(find.textContaining('Bank 5.00 Br'), findsOneWidget);
      expect(find.textContaining('Loan 3.00 Br'), findsOneWidget);
    });

    testWidgets('a cash sale keeps the old wording', (tester) async {
      await openSheet(
        tester,
        saleWith(method: 'CASH', total: 700, payments: [pay('CASH', 700)]),
      );
      expect(find.text('Cash 7.00 Br'), findsOneWidget);
    });

    testWidgets('a bank sale keeps the old wording', (tester) async {
      await openSheet(
        tester,
        saleWith(method: 'BANK', total: 700, payments: [pay('BANK', 700)]),
      );
      expect(find.text('Bank 7.00 Br'), findsOneWidget);
    });
  });
}
