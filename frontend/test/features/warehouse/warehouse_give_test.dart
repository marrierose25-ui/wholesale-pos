import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/auth/features.dart';
import 'package:wholesale_pos_app/core/take/take_widgets.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';

// Acceptance: the Warehouse To give list shows a picklist card
// and a released bulk order side by side; bulk Give moves stock through
// BulkOrderRepository.take and picklist Give 10 updates the Left column.

class _FakePicklistRepo implements PicklistRepository {
  _FakePicklistRepo({this.picklists = const [], this.items = const []});

  final List<Picklist> picklists;
  List<PicklistItem> items;
  List<PicklistItem>? lastQuantityUpdate;

  @override
  Future<List<PicklistCustomer>> getCustomers() async => const [];

  @override
  Future<List<PicklistItem>> getItems(String picklistId) async => items;

  @override
  Future<List<Picklist>> getPicklists({String? status}) async => picklists;

  @override
  Future<void> addCustomer(PicklistCustomer customer) async {}

  @override
  Future<void> createPicklist(
    Picklist picklist,
    List<PicklistItem> items,
  ) async {}

  @override
  Future<void> updateItemQuantities(
    String picklistId,
    List<PicklistItem> updatedItems, {
    String? userId,
  }) async {
    lastQuantityUpdate = updatedItems;
    items = [
      for (final old in items)
        updatedItems.firstWhere((n) => n.id == old.id, orElse: () => old),
    ];
  }

  @override
  Future<void> deletePicklistItem(String picklistId, String itemId) async {}

  @override
  Future<void> deletePicklist(String picklistId) async {}
  @override
  Future<void> undoGive(
    String picklistId,
    String itemId,
    int quantity, {
    required String userId,
  }) async {
    items = [
      for (final i in items)
        i.id == itemId ? i.copyWith(takenQty: i.takenQty - quantity) : i,
    ];
  }
}

class _FakeBulkRepo implements BulkOrderRepository {
  @override
  Future<void> setBulkCustomerDiscount(
    String customerId, {
    required bool on,
    required String userId,
  }) async {}

  _FakeBulkRepo(this.order);

  BulkOrder order;
  final List<({String lineId, int quantityMilliunits, String userId})> takes =
      [];

  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async =>
      status == 'OPEN' ? [order] : const [];

  @override
  Future<BulkOrder> get(String id) async => order;

  @override
  Future<void> take({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) async {
    takes.add((
      lineId: lineId,
      quantityMilliunits: quantityMilliunits,
      userId: userId,
    ));
    order = _withTake(order, lineId, quantityMilliunits, userId);
  }

  BulkOrder _withTake(BulkOrder o, String lineId, int milli, String userId) =>
      BulkOrder(
        id: o.id,
        orderNo: o.orderNo,
        customerId: o.customerId,
        storeId: o.storeId,
        status: o.status,
        note: o.note,
        createdBy: o.createdBy,
        createdAt: o.createdAt,
        updatedAt: o.updatedAt,
        checkedAt: o.checkedAt,
        checkedBy: o.checkedBy,
        paidStepAt: o.paidStepAt,
        paidStepBy: o.paidStepBy,
        releasedAt: o.releasedAt,
        releasedBy: o.releasedBy,
        cancelledAt: o.cancelledAt,
        cancelledBy: o.cancelledBy,
        customerName: o.customerName,
        lines: o.lines,
        takes: [
          ...o.takes,
          BulkOrderTake(
            id: 't${takes.length}',
            orderId: o.id,
            lineId: lineId,
            kind: 'TAKE',
            quantityMilliunits: milli,
            stockOperationId: 'op${takes.length}',
            createdBy: userId,
            createdAt: DateTime(2026, 11, 6),
          ),
        ],
        payments: o.payments,
      );

  @override
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
  }) async {}

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async => const [];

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
  }) async => FakturCity(
    id: id ?? 'city',
    name: name,
    createdAt: DateTime(2026, 11, 6),
    updatedAt: DateTime(2026, 11, 6),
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
  Future<void> removeBulkCustomer(
    String customerId, {
    required String userId,
  }) async {}

  @override
  Future<void> release(String orderId, {required String userId}) async {}

  @override
  Future<void> unrelease(String orderId, {required String userId}) async {}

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
  }) async => 'group';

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
  }) async => BulkOrderReport(
    orderCount: 0,
    itemsTotalMinorUnits: 0,
    workersPaidMinorUnits: 0,
    unpaidBalanceMinorUnits: 0,
    rows: const [],
  );
}

Picklist _picklist({
  String id = 'p1',
  String customer = 'Aymen',
  String status = Picklist.statusPending,
}) => Picklist(
  id: id,
  customerName: customer,
  status: status,
  createdBy: 'u1',
  createdAt: DateTime(2026, 11, 6),
  updatedAt: DateTime(2026, 11, 6),
);

PicklistItem _item({
  String id = 'i1',
  String product = 'Sugar',
  int requested = 20,
  int taken = 0,
}) => PicklistItem(
  id: id,
  picklistId: 'p1',
  productName: product,
  requestedQty: requested,
  takenQty: taken,
  unit: 'Karton',
  updatedAt: DateTime(2026, 11, 6),
);

BulkOrder _bulkOrder() => BulkOrder(
  id: 'bo1',
  orderNo: 7,
  customerId: 'c1',
  storeId: 'st1',
  status: 'OPEN',
  createdBy: 'u1',
  createdAt: DateTime(2026, 11, 6),
  updatedAt: DateTime(2026, 11, 6),
  releasedAt: DateTime(2026, 11, 6),
  customerName: 'Bulk Buyer',
  lines: [
    BulkOrderLine(
      id: 'bl1',
      orderId: 'bo1',
      lineNo: 1,
      productId: 'p1',
      productNameSnapshot: 'Cement',
      unitLabel: 'Karton',
      quantityMilliunits: 15000,
      listPriceMinorUnits: 0,
      unitPriceMinorUnits: 5000,
      createdAt: DateTime(2026, 11, 6),
      updatedAt: DateTime(2026, 11, 6),
    ),
  ],
);

User _staff(List<String> permissions) => User(
  id: 'u2',
  username: 'staff',
  passwordHash: 'x',
  salt: 'y',
  role: 'CASHIER',
  permissions: permissions,
);

User _owner() => User(
  id: 'u1',
  username: 'owner',
  passwordHash: 'x',
  salt: 'y',
  role: 'OWNER',
);

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: AppTheme.dark(), home: home));
  await tester.pump();
  await tester.pumpAndSettle();
}

/// Success result cards auto-close after 1.6 s; give the fake async clock
/// that time before asserting the underlying screen.
Future<void> _closeResult(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a picklist card and a released bulk order appear', (
    tester,
  ) async {
    final picklists = _FakePicklistRepo(
      picklists: [_picklist()],
      items: [_item(requested: 5)],
    );
    final bulk = _FakeBulkRepo(_bulkOrder());
    await _pump(
      tester,
      WarehouseScreen(
        repository: picklists,
        bulkOrders: bulk,
        currentUser: _staff([FeatureDef.warehouse, 'bulk_orders_take']),
      ),
    );

    // The picklist card.
    expect(find.text('Aymen'), findsOneWidget);
    expect(find.text('Sugar'), findsOneWidget);
    expect(find.text('5 Karton'), findsOneWidget);
    // The released faktur card, purple chip and its order number.
    await tester.tap(find.text('Faktur').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No city'));
    await tester.pumpAndSettle();
    expect(find.text('Bulk Buyer'), findsOneWidget);
    expect(find.text('F-00007'), findsOneWidget);
    expect(find.text('Cement 15 Karton'), findsOneWidget);
    expect(find.text('1 item left'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Give 10 on the picklist updates the Left column', (
    tester,
  ) async {
    final picklists = _FakePicklistRepo(
      picklists: [_picklist()],
      items: [_item(requested: 20)],
    );
    await _pump(
      tester,
      WarehouseScreen(repository: picklists, currentUser: _owner()),
    );

    await tester.tap(find.text('Aymen'));
    await tester.pumpAndSettle();

    expect(find.text('20 Karton'), findsOneWidget);
    expect(find.text('20'), findsOneWidget); // Left before giving.

    await tester.tap(find.byKey(const ValueKey('give_i1')));
    await tester.pumpAndSettle();
    expect(find.text('Give Sugar'), findsOneWidget);
    // The sheet starts at 0, max = left.
    expect(find.text('Up to 20 Karton'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('take_qty_field')), '10');
    await tester.pump();
    await tester.tap(find.byKey(const Key('take_confirm')));
    await tester.pumpAndSettle();
    await _closeResult(tester);

    expect(picklists.lastQuantityUpdate, isNotNull);
    expect(picklists.lastQuantityUpdate!.single.takenQty, 10);
    // Given 10, Left 10.
    expect(find.text('10'), findsNWidgets(2));
    expect(find.text('Done ✓'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Give on a bulk order calls BulkOrderRepository.take', (
    tester,
  ) async {
    final picklists = _FakePicklistRepo(picklists: const [], items: const []);
    final bulk = _FakeBulkRepo(_bulkOrder());
    await _pump(
      tester,
      WarehouseScreen(
        repository: picklists,
        bulkOrders: bulk,
        currentUser: _staff(['bulk_orders_take']),
      ),
    );

    await tester.tap(find.text('Faktur').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No city'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bulk Buyer'));
    await tester.pumpAndSettle();

    expect(find.text('Released'), findsOneWidget);
    expect(find.text('F-00007 · Bulk Buyer'), findsOneWidget);
    expect(find.text('15 Karton'), findsWidgets); // Ordered and Left

    await tester.tap(find.byKey(const ValueKey('give_bl1')));
    await tester.pumpAndSettle();
    expect(find.text('Give Cement'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('take_qty_field')), '10');
    await tester.pump();
    await tester.tap(find.byKey(const Key('take_confirm')));
    await tester.pumpAndSettle();
    await _closeResult(tester);

    expect(bulk.takes, hasLength(1));
    expect(bulk.takes.single.lineId, 'bl1');
    expect(bulk.takes.single.quantityMilliunits, 10000);
    // Reloaded detail shows 5 Karton left.
    expect(find.text('5 Karton'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('without the bulk tick the bulk card shows but Give is off', (
    tester,
  ) async {
    final picklists = _FakePicklistRepo(picklists: const [], items: const []);
    final bulk = _FakeBulkRepo(_bulkOrder());
    await _pump(
      tester,
      WarehouseScreen(
        repository: picklists,
        bulkOrders: bulk,
        currentUser: _staff([FeatureDef.warehouse]),
      ),
    );

    // The card is still listed.
    await tester.tap(find.text('Faktur').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No city'));
    await tester.pumpAndSettle();
    expect(find.text('Bulk Buyer'), findsOneWidget);

    await tester.tap(find.text('Bulk Buyer'));
    await tester.pumpAndSettle();
    // Read-only detail: quantities shown, no Give controls.
    expect(find.text('15 Karton'), findsWidgets);
    expect(find.byType(GiveButton), findsNothing);
    expect(find.text('Give all'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Warehouse nav badge receives the To give count', (tester) async {
    final picklists = _FakePicklistRepo(
      picklists: [_picklist()],
      items: [_item(requested: 5)],
    );
    final bulk = _FakeBulkRepo(_bulkOrder());
    var badge = -1;
    await _pump(
      tester,
      WarehouseScreen(
        repository: picklists,
        bulkOrders: bulk,
        currentUser: _owner(),
        onToGiveCountChanged: (n) => badge = n,
      ),
    );

    expect(badge, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the ቀሪ እቃ count shows before its tab is opened', (tester) async {
    await _pump(
      tester,
      WarehouseScreen(
        repository: _FakePicklistRepo(picklists: const [], items: const []),
        currentUser: _owner(),
        pickupRepository: _Pickups(),
      ),
    );

    expect(find.text('3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Future<void> tapText(WidgetTester tester, String text) async {
    await tester.tap(find.text(text).last);
    await tester.pumpAndSettle();
  }

  Future<_FakePicklistRepo> openList(
    WidgetTester tester, {
    User? user,
    List<PicklistItem>? items,
  }) async {
    final repo = _FakePicklistRepo(
      picklists: [_picklist(status: Picklist.statusPartial)],
      items: items ?? [_item(requested: 10, taken: 5)],
    );
    await _pump(
      tester,
      WarehouseScreen(repository: repo, currentUser: user ?? _owner()),
    );
    await tapText(tester, 'Aymen');
    return repo;
  }

  Future<void> undoTwo(WidgetTester tester, {required bool yes}) async {
    await tester.tap(find.byTooltip('Row options'));
    await tester.pumpAndSettle();
    await tapText(tester, 'Undo give');
    await tester.enterText(find.byKey(const Key('take_qty_field')), '2');
    await tester.pump();
    await tester.tap(find.byKey(const Key('take_confirm')));
    // The sheet spins while the question is open, so it never settles.
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Undo giving 2 Karton of Sugar?'), findsOneWidget);
    await tester.tap(find.text(yes ? 'Undo give' : 'Cancel').last);
    await tester.pump(const Duration(seconds: 1));
    await _closeResult(tester);
  }

  testWidgets('the owner undoes 2 of 5 given: 3 given, list partly given', (
    tester,
  ) async {
    final repo = await openList(tester);
    await undoTwo(tester, yes: true);
    expect(repo.items.single.takenQty, 3);
    expect(find.text('Partly given'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('No at the undo question changes nothing', (tester) async {
    final repo = await openList(tester);
    await undoTwo(tester, yes: false);
    expect(repo.items.single.takenQty, 5);
  });

  testWidgets('a worker sees no Undo give', (tester) async {
    await openList(tester, user: _staff([FeatureDef.warehouse]));
    await tester.tap(find.byTooltip('Row options'));
    await tester.pumpAndSettle();
    expect(find.text('Undo give'), findsNothing);
  });

  testWidgets('Undo all gives takes both items back to 0', (tester) async {
    final repo = await openList(
      tester,
      items: [
        _item(requested: 10, taken: 5),
        _item(id: 'i2', product: 'Salt', requested: 4, taken: 4),
      ],
    );
    await tester.tap(find.byTooltip('List options'));
    await tester.pumpAndSettle();
    await tapText(tester, 'Undo all gives');
    await tapText(tester, 'Undo give');
    await _closeResult(tester);
    expect(repo.items.map((i) => i.takenQty), [0, 0]);
    expect(find.text('Waiting'), findsOneWidget);
  });
}

class _Pickups implements PickupRepository {
  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) async => [
    for (var i = 0; i < 3; i++)
      WaitingPickupOrder(
        saleId: 's$i',
        receiptNumber: 'R$i',
        customerName: 'Abdi',
        saleDate: DateTime(2027),
        waitingItemCount: 1,
        lines: const [],
      ),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
