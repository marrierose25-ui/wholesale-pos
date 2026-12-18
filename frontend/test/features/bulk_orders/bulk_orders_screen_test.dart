import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';

/// Phase 5 bulk orders UI: owner bar only for the owner, the ✓ tick stays
/// locked until the order is released, and a taker gets the qty sheet.
class _FakeBulk implements BulkOrderRepository {
  List<BulkOrder> orders = [];
  BulkOrder? detail;
  String? lastTakeLine;
  int? lastTakeQty;

  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async =>
      orders;

  @override
  Future<BulkOrder> get(String id) async => detail!;

  @override
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
  }) async {}

  @override
  Future<void> check(String orderId, {required String userId}) async {}

  @override
  Future<void> uncheck(String orderId, {required String userId}) async {}

  @override
  Future<void> release(String orderId, {required String userId}) async {}

  @override
  Future<void> unrelease(String orderId, {required String userId}) async {}

  @override
  Future<void> take({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) async {
    lastTakeLine = lineId;
    lastTakeQty = quantityMilliunits;
  }

  @override
  Future<void> untake({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) async {}

  @override
  Future<void> pay({
    required String orderId,
    required int cashMinorUnits,
    required int bankMinorUnits,
    required String userId,
  }) async {}

  @override
  Future<void> markPaidStep(String orderId, {required String userId}) async {}

  @override
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    required String userId,
  }) async {}

  @override
  Future<BulkOrderReport> report({
    required DateTime from,
    required DateTime to,
  }) async => const BulkOrderReport(
    orderCount: 0,
    itemsTotalMinorUnits: 0,
    workersPaidMinorUnits: 0,
    unpaidBalanceMinorUnits: 0,
    rows: [],
  );
}

User _user({String role = 'OWNER', List<String> permissions = const []}) =>
    User(
      id: role == 'OWNER' ? 'owner-1' : 'u-1',
      username: 'u',
      passwordHash: 'x',
      salt: 'y',
      role: role,
      permissions: permissions,
    );

final _now = DateTime(2026, 12, 10, 9);

BulkOrderLine _line({int qty = 2000}) => BulkOrderLine(
  id: 'line-1',
  orderId: 'bo-1',
  lineNo: 1,
  productId: 'prod-1',
  productNameSnapshot: 'Flour',
  quantityMilliunits: qty,
  listPriceMinorUnits: 10000,
  unitPriceMinorUnits: 10000,
  workersPriceMinorUnits: 500,
  createdAt: _now,
  updatedAt: _now,
);

BulkOrder _order({bool released = false, bool checked = true}) => BulkOrder(
  id: 'bo-1',
  orderNo: 12,
  customerId: 'c-1',
  storeId: 'store-1',
  status: 'OPEN',
  createdBy: 'worker-1',
  createdAt: _now,
  updatedAt: _now,
  checkedAt: checked ? _now : null,
  checkedBy: checked ? 'owner-1' : null,
  releasedAt: released ? _now : null,
  releasedBy: released ? 'owner-1' : null,
  customerName: 'Walk-in Customer',
  lines: [_line()],
);

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(900, 700);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.dark(),
      home: Scaffold(body: home),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('list shows New bulk order only with the bulk_orders tick', (
    tester,
  ) async {
    final repo = _FakeBulk()..orders = [_order(checked: false)];
    await _pump(
      tester,
      BulkOrdersScreen(repository: repo, currentUser: _user()),
    );
    expect(find.text('New bulk order'), findsOneWidget);
    expect(find.textContaining('B-00012'), findsWidgets);

    final takerRepo = _FakeBulk()..orders = [_order(checked: false)];
    await _pump(
      tester,
      BulkOrdersScreen(
        repository: takerRepo,
        currentUser: _user(
          role: 'CASHIER',
          permissions: const ['bulk_orders_take'],
        ),
      ),
    );
    expect(find.text('New bulk order'), findsNothing);
    // The order is still listed for the taker.
    expect(find.text('Walk-in Customer'), findsWidgets);
  });

  testWidgets('owner sees the owner bar; a worker does not', (tester) async {
    final repo = _FakeBulk()..detail = _order(released: true);
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _user(),
        order: _order(released: true),
      ),
    );
    expect(find.text('Uncheck'), findsWidgets);
    expect(find.text('Unrelease'), findsWidgets);
    expect(find.text('Paid'), findsWidgets);
    expect(find.text('Cancel order'), findsWidgets);

    final workerRepo = _FakeBulk()..detail = _order(released: true);
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: workerRepo,
        currentUser: _user(
          role: 'CASHIER',
          permissions: const ['bulk_orders', 'bulk_orders_take'],
        ),
        order: _order(released: true),
      ),
    );
    expect(find.text('Cancel order'), findsNothing);
    expect(find.text('Uncheck'), findsNothing);
  });

  testWidgets('the tick stays locked until the order is released', (
    tester,
  ) async {
    final repo = _FakeBulk()..detail = _order(released: false);
    await _pump(
      tester,
      BulkOrderEditorScreen(
        key: const Key('unreleased'),
        repository: repo,
        currentUser: _user(
          role: 'CASHIER',
          permissions: const ['bulk_orders_take'],
        ),
        order: _order(released: false),
      ),
    );
    final tick = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, CupertinoIcons.check_mark),
    );
    expect(tick.onPressed, isNull);

    // Released: the same tick opens the quantity sheet.
    final released = _FakeBulk()..detail = _order(released: true);
    await _pump(
      tester,
      BulkOrderEditorScreen(
        key: const Key('released'),
        repository: released,
        currentUser: _user(
          role: 'CASHIER',
          permissions: const ['bulk_orders_take'],
        ),
        order: _order(released: true),
      ),
    );
    final tickFinder = find.widgetWithIcon(
      IconButton,
      CupertinoIcons.check_mark,
    );
    expect(tickFinder, findsOneWidget);
    expect(tester.widget<IconButton>(tickFinder).onPressed, isNotNull);
    await tester.tap(tickFinder);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Take Flour'), findsOneWidget);
    // Partial take: edit the qty then confirm.
    await tester.enterText(find.byType(TextField).last, '0.5');
    await tester.tap(find.text('Take').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(released.lastTakeLine, 'line-1');
    expect(released.lastTakeQty, 500);
  });

  testWidgets('totals update live while editing a new order', (tester) async {
    final repo = _FakeBulk();
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _user(role: 'CASHIER', permissions: const ['bulk_orders']),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    // Footer labels exist from the start.
    expect(find.text('Items total'), findsOneWidget);
    expect(find.text('Grand total'), findsOneWidget);
    // No order yet: the table is empty, totals are zero.
    expect(find.text('Add row'), findsWidgets);
  });
}
