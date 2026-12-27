import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/payments/money_back.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_edit_flows.dart';
import 'package:wholesale_pos_app/features/sales/history/sale_history_source.dart';

class _Sales implements SaleRepository {
  int refund;
  final calls = <RefundWay?>[];
  _Sales(this.refund);

  @override
  Future<int> voidRefundAmount(String saleOrRequestId, {String? userId}) async =>
      refund;

  @override
  Future<void> voidSale(
    String saleId,
    String userId,
    String reason, {
    RefundWay? refund,
  }) async => calls.add(refund);

  @override
  Future<void> approveVoidRequest(
    String requestId,
    String ownerId, {
    RefundWay? refund,
  }) async => calls.add(refund);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUp(() => bankListLoader = () async => ['CBE', 'Awash']);
  tearDown(() => bankListLoader = null);

  Future<void> open(
    WidgetTester tester,
    Future<void> Function(BuildContext) show,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => show(context),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, String way) async {
    final row = find.byKey(ValueKey('pickup_refund_$way'));
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pumpAndSettle();
  }

  Future<void> bank(WidgetTester tester, String name) async {
    await tester.ensureVisible(find.byKey(const Key('bank_picker')));
    await tester.tap(find.byKey(const Key('bank_picker')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name).last);
    await tester.pumpAndSettle();
  }

  testWidgets('bank asks which one, both asks how much is cash', (
    tester,
  ) async {
    RefundWay? way;
    await open(tester, (context) async {
      way = await askMoneyBack(
        context,
        title: 'Refund',
        message: 'Goods come back.',
        total: 100000,
      );
    });
    final confirm = find.byKey(const Key('money_back_confirm'));
    bool ready() => tester.widget<BusyButton>(confirm).onPressed != null;

    expect(ready(), isTrue, reason: 'cash needs nothing more');
    await choose(tester, 'BANK');
    expect(ready(), isFalse, reason: 'which bank?');
    await choose(tester, 'BOTH');
    await bank(tester, 'Awash');
    expect(ready(), isFalse, reason: 'how much in cash?');
    final cash = find.byKey(const Key('refund_cash_part'));
    await tester.enterText(cash, '1000');
    await tester.pumpAndSettle();
    expect(ready(), isFalse, reason: 'all of it is not both');
    await tester.enterText(cash, '400');
    await tester.pumpAndSettle();
    expect(find.text('By bank: ${formatMoney(60000)}'), findsOneWidget);
    await tester.ensureVisible(confirm);
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(way!.toJson(), {
      'method': 'BOTH',
      'cash_minor_units': 40000,
      'bank_name': 'Awash',
    });
  });

  group('voiding a sale', () {
    Sale sale(String method) => Sale(
      id: 's',
      receiptNumber: 'R-1',
      cashierId: 'o',
      deviceId: 'd',
      shiftId: 'x',
      customerId: 'c',
      paymentMethod: method,
      subtotalMinorUnits: 100000,
      discountMinorUnits: 0,
      totalMinorUnits: 100000,
      amountPaidMinorUnits: 100000,
      changeMinorUnits: 0,
      createdAt: DateTime(2026, 12, 27),
      items: const [],
      payments: [
        SalePayment(
          id: 'p',
          saleId: 's',
          method: method,
          bankName: method == 'BANK' ? 'CBE' : null,
          amountMinorUnits: 100000,
          createdAt: DateTime(2026, 12, 27),
        ),
      ],
    );

    Future<(_Sales, List<bool>)> start(
      WidgetTester tester,
      Sale sale,
      int refund, {
      bool request = false,
    }) async {
      final repo = _Sales(refund);
      final results = <bool>[];
      final deps = SaleScreensDeps(
        sales: repo,
        currentUser: User(
          id: 'o',
          username: 'owner',
          passwordHash: '',
          salt: '',
          role: 'OWNER',
        ),
      );
      await open(tester, (context) async {
        results.add(
          request
              ? await approveSaleVoid(
                  context,
                  deps: deps,
                  requestId: 'r',
                  receiptNumber: 'R-1',
                  sale: sale,
                )
              : await showVoidSaleDialog(context, deps: deps, sale: sale),
        );
      });
      if (!request) {
        await tester.enterText(find.byType(TextField).first, 'wrong');
        await tester.pumpAndSettle();
      }
      return (repo, results);
    }

    Future<void> tap(WidgetTester tester, String label) async {
      await tester.ensureVisible(find.text(label).last);
      await tester.tap(find.text(label).last);
      // The button under the second question keeps turning.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('starts with the way and the bank it was paid', (tester) async {
      final (repo, _) = await start(tester, sale('BANK'), 100000);
      await tap(tester, 'Void sale');
      expect(repo.calls.single!.method, 'BANK');
      expect(repo.calls.single!.bankName, 'CBE');
    });

    testWidgets('a repaid loan is asked twice, then refunded', (tester) async {
      final (repo, _) = await start(tester, sale('LOAN'), 250000);
      await tap(tester, 'Void sale');
      expect(repo.calls, isEmpty);
      await tap(tester, 'Refund and void');
      expect(repo.calls.single!.method, 'CASH');
    });

    testWidgets('cancelling the second confirmation voids nothing', (
      tester,
    ) async {
      final (repo, _) = await start(tester, sale('LOAN'), 250000);
      await tap(tester, 'Void sale');
      await tap(tester, 'Cancel');
      expect(repo.calls, isEmpty);
    });

    testWidgets('a loan nobody repaid asks no refund question', (tester) async {
      final (repo, _) = await start(tester, sale('LOAN'), 0);
      expect(find.text('How does the money go back?'), findsNothing);
      await tap(tester, 'Void sale');
      expect(repo.calls, [null]);
    });

    testWidgets('approving a request asks the same', (tester) async {
      final (repo, results) = await start(
        tester,
        sale('CASH'),
        100000,
        request: true,
      );
      await choose(tester, 'BANK');
      await bank(tester, 'Awash');
      await tap(tester, 'Void and refund');
      expect(repo.calls.single!.bankName, 'Awash');
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(results, [true]);
    });

    testWidgets('going back from an approval voids nothing', (tester) async {
      final (repo, results) = await start(
        tester,
        sale('CASH'),
        100000,
        request: true,
      );
      await tap(tester, 'Back');
      expect(repo.calls, isEmpty);
      expect(results, [false]);
    });
  });
}
