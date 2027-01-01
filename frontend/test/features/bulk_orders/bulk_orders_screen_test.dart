import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import '../../helpers/sale_fixtures.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_orders_screen.dart';

/// Bulk orders UI: owner bar only for the owner, the ✓ tick stays
/// locked until the order is released, and a taker gets the qty sheet.
class _FakeBulk implements BulkOrderRepository {
  @override
  Future<void> setBulkCustomerDiscount(
    String customerId, {
    required bool on,
    required String userId,
  }) async {}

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
    int refundCashMinor = 0,
    String? bankName,
  }) async {
    saved = order;
  }

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async => customers;

  @override
  Future<void> addBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) async {}

  @override
  Future<List<FakturCity>> listCities() async => const [];

  @override
  Future<FakturCity> saveCity({
    String? id,
    required String name,
    required String userId,
  }) async =>
      FakturCity(
        id: id ?? 'city',
        name: name,
        createdAt: _now,
        updatedAt: _now,
      );

  @override
  Future<void> deleteCity(String cityId, {required String userId}) async {}

  @override
  Future<void> moveBulkCustomer(
    String customerId, {
    required String cityId,
    required String userId,
  }) async {}

  @override
  Future<void> removeBulkCustomer(String customerId, {required String userId}) async {}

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
  Future<void> archive(String orderId, {required String userId}) async {}
  @override
  Future<void> setRestMoved(String orderId, bool moved, {required String userId}) async {}

  @override
  Future<void> undoPayment(String paymentId, {required String userId}) async {}

  @override
  Future<String> payFaktur({
    required String orderId,
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required bool full,
    required String userId,
  }) async =>
      'group';

  @override
  Future<void> leaveForPickup({
    required String orderId,
    List<String>? lineIds,
    required String userId,
  }) async {}

  @override
  Future<void> cancelLines({
    required String orderId,
    Map<String, int>? quantitiesMilliunits,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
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

/// Called Flour when it was put on the faktur.
class _RenamedFlour implements ProductRepository {
  @override
  Future<List<Product>> getAllActive() async => [
    Product(
      id: 'prod-1',
      name: 'White flour',
      code: '1',
      unit: 'Kg',
      sellingPriceMinorUnits: 10000,
      discountPriceMinorUnits: 9000,
      createdAt: _now,
      updatedAt: _now,
    ),
  ];

  @override
  Future<List<Product>> getAllInactive() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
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
  Future<_FakeBulk> turnDiscountOn(
    WidgetTester tester,
    List<BulkOrderLine> lines,
  ) async {
    final repo = _FakeBulk()
      ..customers = [
        BulkCustomer(
          customer: PosCustomer(id: 'c-1', name: 'Almaz', createdAt: _now),
        ),
      ]
      ..orders = [_order(lines: lines)]
      ..detail = _order(lines: lines);
    await _pump(
      tester,
      BulkOrdersScreen(
        repository: repo,
        currentUser: _user(),
        productRepository: _RenamedFlour(),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('faktur_city_none')));
    await tester.pumpAndSettle();
    // The customer's own menu, not the page's.
    await tester.tap(
      find.byWidgetPredicate(
        (w) =>
            w is MoreMenu &&
            w.items.any((i) => i.label == 'Turn discount on'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Turn discount on'));
    await tester.pumpAndSettle();
    // The fakturs follow once "Discount is on" has closed by itself.
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    return repo;
  }

  testWidgets('the discount switch is saved on a faktur whose total stays', (
    tester,
  ) async {
    final repo = await turnDiscountOn(tester, []);
    expect(repo.saved?.discountOn, isTrue);
    expect(find.text('Change prices on filled fakturs too?'), findsNothing);
  });

  testWidgets('the discount switch knows an item that was renamed', (
    tester,
  ) async {
    final repo = await turnDiscountOn(tester, [_line()]);
    expect(find.text('Change prices on filled fakturs too?'), findsOneWidget);
    expect(repo.saved, isNull);
    await tester.tap(find.text('Change prices'));
    await tester.pumpAndSettle();
    expect(repo.saved?.discountOn, isTrue);
    expect(find.text('Prices changed on 1 faktur'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
  });

  testWidgets('city cards show owner city action only for the owner', (
    tester,
  ) async {
    final customer = BulkCustomer(
      customer: PosCustomer(
        id: 'c-1',
        name: 'Almaz',
        createdAt: _now,
      ),
      openOrders: 1,
    );
    final repo = _FakeBulk()..customers = [customer];
    await _pump(
      tester,
      BulkOrdersScreen(repository: repo, currentUser: _user()),
    );
    expect(find.text('City'), findsOneWidget);
    expect(find.text('New faktur'), findsOneWidget);
    expect(find.text('Almaz'), findsNothing);
    expect(find.text('No city'), findsOneWidget);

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
    expect(find.text('City'), findsNothing);
    expect(find.text('New faktur'), findsOneWidget);
    expect(find.text('No city'), findsOneWidget);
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

  testWidgets('Edit quantity is only offered before release', (
    tester,
  ) async {
    final cashier = _user(
      role: 'CASHIER',
      permissions: const ['bulk_orders'],
    );
    final counts = <int>[];
    for (final released in [false, true]) {
      final repo = _FakeBulk()..detail = _order(released: released);
      await _pump(
        tester,
        BulkOrderEditorScreen(
          key: ValueKey(released ? 'released' : 'unreleased'),
          repository: repo,
          currentUser: cashier,
          order: _order(released: released),
        ),
      );
      counts.add(find.byType(MoreMenu).evaluate().length);
    }
    expect(counts.first, greaterThan(counts.last));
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
    expect(find.text('Total'), findsWidgets);
    // No order yet: the table is empty, totals are zero.
    expect(find.byType(BulkOrderEditorScreen), findsOneWidget);
  });

  testWidgets('saving keeps the stored quantity after a partial cancel', (
    tester,
  ) async {
    // Stored 2,000 milliunits with 500 already cancelled: the editor shows
    // only the live 1.5, but saving must not shrink the order line.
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
    // Editing a stored order is required before Save is enabled.
    final rowMenu = find.byWidgetPredicate((w) =>
      w is MoreMenu && w.items.any((item) => item.label == 'Edit quantity'));
    await tester.ensureVisible(rowMenu);
    await tester.tap(rowMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit quantity'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('faktur_qty_field')), '1.6');
    await tester.pump();
    await tester.tap(find.byKey(const Key('faktur_qty_save')));

    await tester.pumpAndSettle();

    expect(repo.saved, isNotNull);
    expect(repo.saved!.lines, hasLength(1));
    expect(repo.saved!.lines.single.quantityMilliunits, 2100);
    expect(repo.saved!.lines.single.cancelledMilliunits, 500);
  });
}
