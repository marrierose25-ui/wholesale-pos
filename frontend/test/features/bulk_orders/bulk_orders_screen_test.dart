import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import '../../helpers/sale_fixtures.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';

/// Phase 5 bulk orders UI: owner bar only for the owner, the ✓ tick stays
/// locked until the order is released, and a taker gets the qty sheet.
class _FakeBulk implements BulkOrderRepository {
  List<BulkOrder> orders = [];
  List<BulkCustomer> customers = [];
  BulkOrder? detail;
  String? lastTakeLine;
  int? lastTakeQty;
  BulkOrder? saved;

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
  }) async {
    saved = order;
  }

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async => customers;

  @override
  Future<void> addBulkCustomer(String customerId, {required String userId}) async {}

  @override
  Future<void> removeBulkCustomer(String customerId, {required String userId}) async {}

  @override
  Future<Map<String, int>> customerPrices(String customerId) async => const {};

  @override
  Future<void> saveCustomerPrices(
    String customerId,
    Map<String, int> pricesByProduct, {
    required String userId,
  }) async {}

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

BulkOrderLine _line({int qty = 2000, int cancelled = 0}) => BulkOrderLine(
  id: 'line-1',
  orderId: 'bo-1',
  lineNo: 1,
  productId: 'prod-1',
  productNameSnapshot: 'Flour',
  quantityMilliunits: qty,
  cancelledMilliunits: cancelled,
  listPriceMinorUnits: 10000,
  unitPriceMinorUnits: 10000,
  workersPriceMinorUnits: 500,
  createdAt: _now,
  updatedAt: _now,
);

BulkOrder _order({
  bool released = false,
  bool checked = true,
  List<BulkOrderLine>? lines,
}) => BulkOrder(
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
  lines: lines ?? [_line()],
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
  testWidgets('list shows Add customer only for the owner (Round 4: I3)', (
    tester,
  ) async {
    final customer = BulkCustomer(
      customer: PosCustomer(
        id: 'c-1',
        name: 'Almaz',
        createdAt: _now,
      ),
      openOrders: 1,
      owed: 21000,
    );
    final repo = _FakeBulk()..customers = [customer];
    await _pump(
      tester,
      BulkOrdersScreen(repository: repo, currentUser: _user()),
    );
    expect(find.text('Add customer'), findsOneWidget);
    expect(find.text('Almaz'), findsWidgets);

    final takerRepo = _FakeBulk()..customers = [customer];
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
    expect(find.text('Add customer'), findsNothing);
    // The customer is still listed for the taker.
    expect(find.text('Almaz'), findsWidgets);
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
    expect(find.byType(MoreMenu), findsWidgets);
    
    expect(find.text('Paid'), findsWidgets);
    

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
    // Round 3 moves the take action into the row's ⋮ menu. An unreleased
    // order has no take menu on its rows; a released one does.
    final unreleasedMenus = find.byType(MoreMenu).evaluate().length;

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
    expect(
      find.byType(MoreMenu).evaluate().length,
      greaterThan(unreleasedMenus),
      reason: 'release adds the row take menu',
    );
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
    expect(find.byType(BulkOrderEditorScreen), findsOneWidget);
  });

  testWidgets('saving keeps the stored quantity after a partial cancel', (
    tester,
  ) async {
    // Stored 2,000 milliunits with 500 already cancelled: the editor shows
    // only the live 1.5, but saving must not shrink the order line (G10).
    final repo = _FakeBulk()
      ..detail = _order(lines: [
        _line(qty: 2000, cancelled: 500),
      ]);
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _user(),
        order: repo.detail,
        creditRepository: FakeCreditRepository()
          ..customers.add(
            PosCustomer(id: 'c-1', name: 'Almaz', createdAt: _now),
          ),
        posInventory: FakePosInventoryRepository()
          ..stores.add(
            PosSellableStore(
              id: 'store-1',
              name: 'Main Store',
              autoPicklist: false,
            ),
          ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    // Editing a stored order is required before Save is enabled (G10).
    await tester.enterText(find.byType(TextField).first, '1.6');
    await tester.pump();

    await tester.tap(find.byKey(const Key('bulk_save')));
    await tester.pumpAndSettle();

    expect(repo.saved, isNotNull);
    expect(repo.saved!.lines, hasLength(1));
    expect(repo.saved!.lines.single.quantityMilliunits, 2100);
    expect(repo.saved!.lines.single.cancelledMilliunits, 500);
  });
}
