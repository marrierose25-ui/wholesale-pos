import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';

import '../../helpers/sale_fixtures.dart';

/// D-fix6, D-fix7 and D-fix8: the faktur customer page (D4) and the Add
/// customer dialog (D3), opened the way the owner opens them.
class _FakeBulk implements BulkOrderRepository {
  List<BulkOrder> orders = [];
  List<BulkCustomer> customers = [];
  List<FakturCity> cities = [];
  final moved = <String>[];

  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async =>
      orders;

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async => customers;

  @override
  Future<List<FakturCity>> listCities() async => cities;

  @override
  Future<void> moveBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) async {
    moved.add('$customerId>$cityId');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final _owner = User(
  id: 'owner-1',
  username: 'owner',
  passwordHash: 'x',
  salt: 'y',
  role: 'OWNER',
);

DateTime _day(int day, [int hour = 9]) => DateTime.utc(2026, 12, day, hour);

BulkOrder _faktur(
  String id,
  int no, {
  required int day,
  required int price,
  bool cancelled = false,
  List<BulkOrderPayment> payments = const [],
}) => BulkOrder(
  id: id,
  orderNo: no,
  customerId: 'c-1',
  storeId: 'store-1',
  status: cancelled ? 'CANCELLED' : 'OPEN',
  createdBy: 'owner-1',
  createdAt: _day(day, 8),
  updatedAt: _day(day, 8),
  checkedAt: _day(day, 8),
  checkedBy: 'owner-1',
  cancelledAt: cancelled ? _day(19) : null,
  cancelledBy: cancelled ? 'owner-1' : null,
  customerName: 'Almaz',
  payments: payments,
  lines: [
    BulkOrderLine(
      id: '$id-l1',
      orderId: id,
      lineNo: 1,
      productId: 'sugar',
      productNameSnapshot: 'Sugar',
      quantityMilliunits: 1000,
      cancelledMilliunits: cancelled ? 1000 : 0,
      listPriceMinorUnits: price,
      unitPriceMinorUnits: price,
      createdAt: _day(day, 8),
      updatedAt: _day(day, 8),
    ),
  ],
);

BulkOrderPayment _pay(
  String id,
  String orderId,
  int amount, {
  required int day,
  String kind = 'PAYMENT',
}) => BulkOrderPayment(
  id: id,
  orderId: orderId,
  kind: kind,
  method: 'CASH',
  amountMinorUnits: amount,
  itemsPartMinorUnits: amount,
  workersPartMinorUnits: 0,
  groupId: 'group-$id',
  createdBy: 'owner-1',
  createdAt: _day(day, 10),
);

PosCustomer _customer(String id, String name) =>
    PosCustomer(id: id, name: name, createdAt: _day(1));

FakturCity _city(String id, String name) =>
    FakturCity(id: id, name: name, createdAt: _day(1), updatedAt: _day(1));

void main() {
  Future<void> openCity(
    WidgetTester tester,
    _FakeBulk repo, {
    CreditRepository? credit,
  }) async {
    tester.view.physicalSize = const Size(1200, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: Scaffold(
          body: BulkOrdersScreen(
            repository: repo,
            currentUser: _owner,
            creditRepository: credit,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('faktur_city_jj')));
    await tester.pumpAndSettle();
  }

  Future<void> openCustomer(WidgetTester tester, _FakeBulk repo) async {
    await openCity(tester, repo);
    await tester.tap(find.byKey(const ValueKey('bulk_customer_row_c-1')));
    await tester.pumpAndSettle();
  }

  _FakeBulk repoWith(List<BulkOrder> orders) => _FakeBulk()
    ..cities = [_city('jj', 'Jigjiga'), _city('dd', 'Dire Dawa')]
    ..customers = [
      BulkCustomer(customer: _customer('c-1', 'Almaz'), cityId: 'jj'),
      BulkCustomer(customer: _customer('c-2', 'Bekele'), cityId: 'dd'),
    ]
    ..orders = orders;

  Finder dayCard(int day) =>
      find.byKey(ValueKey('faktur_day_${DateTime(2026, 12, day)}'
          .replaceFirst(' ', 'T')));

  Finder inDay(int day, String text) =>
      find.descendant(of: dayCard(day), matching: find.text(text));

  testWidgets('D-fix8 pay 40 then 60 of 100: Paid toward, then Cleared', (
    tester,
  ) async {
    await openCustomer(
      tester,
      repoWith([
        _faktur(
          'f1',
          11,
          day: 17,
          price: 10000,
          payments: [
            _pay('p1', 'f1', 4000, day: 17),
            _pay('p2', 'f1', 6000, day: 18),
          ],
        ),
      ]),
    );

    expect(inDay(17, 'Faktur 100.00 Paid 40.00'), findsOneWidget);
    expect(inDay(17, 'Owes after: 60.00'), findsOneWidget);
    expect(inDay(18, 'Faktur 0.00 Paid 60.00'), findsOneWidget);
    expect(inDay(18, 'Owes after: 0.00'), findsOneWidget);

    expect(find.text('Cleared F-00011 (oldest first)'), findsOneWidget);
    await tester.tap(dayCard(17));
    await tester.pumpAndSettle();
    expect(find.text('Paid toward F-00011'), findsOneWidget);
    expect(find.text('Cleared F-00011 (oldest first)'), findsNothing);
  });

  testWidgets(
    'D-fix8 a cancelled, refunded faktur never changes what others owe',
    (tester) async {
      await openCustomer(
        tester,
        repoWith([
          _faktur('f1', 11, day: 17, price: 5000),
          _faktur(
            'f2',
            12,
            day: 18,
            price: 10000,
            cancelled: true,
            payments: [
              _pay('p1', 'f2', 4000, day: 18),
              _pay('r1', 'f2', 4000, day: 19, kind: 'REFUND'),
            ],
          ),
        ]),
      );

      // F-00011 (50.00) stays owed on every day.
      for (final day in [17, 18, 19]) {
        if (day == 17) {
          expect(inDay(day, 'Faktur 50.00 Paid 0.00'), findsOneWidget);
        }
        if (dayCard(day).evaluate().isNotEmpty) {
          expect(inDay(day, 'Owes after: 50.00'), findsOneWidget);
        }
      }
      expect(inDay(18, 'Faktur 0.00 Paid 40.00'), findsOneWidget);
      expect(inDay(19, 'Faktur 0.00 Paid -40.00'), findsOneWidget);
      expect(find.text('Refunded F-00012'), findsOneWidget);

      // Last payment is the real payment, not the later refund.
      expect(find.textContaining('PAY-GROUP-'), findsWidgets);
      expect(find.textContaining('-40.00 Br'), findsWidgets);
      expect(find.text('40.00'), findsOneWidget);

      await tester.tap(dayCard(18));
      await tester.pumpAndSettle();
      expect(find.text('Paid toward F-00012'), findsOneWidget);
      expect(find.textContaining('Cleared F-00012'), findsNothing);
    },
  );

  testWidgets('D-fix7 Move to another city updates the page', (tester) async {
    final repo = repoWith([_faktur('f1', 11, day: 17, price: 5000)]);
    await openCustomer(tester, repo);
    expect(find.textContaining('· Jigjiga'), findsOneWidget);

    await tester.tap(find.byKey(const Key('more-menu-button')).last);
    await tester.pumpAndSettle();
    expect(find.text('Remove from faktur'), findsOneWidget);
    await tester.tap(find.text('Move to another city'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move'));
    await tester.pumpAndSettle();

    expect(repo.moved, ['c-1>dd']);
    expect(find.textContaining('· Dire Dawa'), findsOneWidget);
    expect(find.textContaining('· Jigjiga'), findsNothing);
  });

  testWidgets('D-fix6 a customer of another city shows as already there', (
    tester,
  ) async {
    final credit = FakeCreditRepository()
      ..customers.addAll([
        _customer('c-1', 'Almaz'),
        _customer('c-2', 'Bekele'),
        _customer('c-3', 'Chala'),
      ]);
    await openCity(tester, repoWith([]), credit: credit);
    await tester.tap(find.text('Add customer'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('customer_search_field')),
      'Bek',
    );
    await tester.pumpAndSettle();
    expect(find.text('Already in Dire Dawa'), findsOneWidget);
  });
}
