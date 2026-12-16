import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';

// F1 Pickups desk: the waiting-orders list, the per-line
// Ordered/Collected/Cancelled/Waiting detail, Record pickup, and the
// owner-only Cancel remainder / Swap entries with their refund preview.
class _FakePickups implements PickupRepository {
  List<WaitingPickupOrder> orders = [];
  List<PickupHistoryRow> history = [];
  Map<String, int>? lastPickup;
  Map<String, int>? lastSend;
  String? lastSendStore;
  Map<String, int>? lastCancel;
  String? lastRefundMethod;
  int cancelResult = 0;

  @override
  Future<List<WaitingPickupOrder>> listWaiting({String? search}) async =>
      orders;

  @override
  Future<void> recordPickup({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String userId,
  }) async {
    lastPickup = quantitiesMilliunits;
  }

  @override
  Future<int> cancelRemainder({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required String refundMethod,
    required String userId,
  }) async {
    lastCancel = cancelMilliunits;
    lastRefundMethod = refundMethod;
    return cancelResult;
  }

  @override
  Future<SwapResult> swap({
    required String saleId,
    required Map<String, int> cancelMilliunits,
    required Sale newSale,
    required String userId,
  }) async => const SwapResult(
    refundMinor: 0,
    newSaleId: 'sale-new',
    newReceiptNumber: 'R-2',
  );

  @override
  Future<List<PickupWarehouseStore>> listWarehouseStores() async => const [
    PickupWarehouseStore(id: 'wh-1', name: 'Warehouse'),
  ];

  @override
  Future<void> sendToWarehouse({
    required String saleId,
    required Map<String, int> quantitiesMilliunits,
    required String warehouseStoreId,
    required String userId,
  }) async {
    lastSend = quantitiesMilliunits;
    lastSendStore = warehouseStoreId;
  }

  @override
  Future<List<PickupHistoryRow>> listHistory({required String saleId}) async =>
      history;
}

User _user({String role = 'OWNER'}) => User(
  id: 'u1',
  username: role == 'OWNER' ? 'owner' : 'cashier',
  passwordHash: 'x',
  salt: 'y',
  role: role,
);

WaitingPickupOrder _order() => WaitingPickupOrder(
  saleId: 'sale-1',
  receiptNumber: 'R-1',
  customerName: 'Abebe Kebede',
  customerId: 'cust-1',
  saleDate: DateTime(2026, 11, 10),
  waitingItemCount: 1,
  lines: const [
    WaitingPickupLine(
      saleItemId: 'item-1',
      productName: 'Sugar 50kg',
      orderedMilliunits: 10000,
      collectedMilliunits: 2000,
      cancelledMilliunits: 0,
      waitingMilliunits: 8000,
      revenueMinorUnits: 20000,
    ),
  ],
);

Future<void> _pump(WidgetTester tester, Widget home, Size size) async {
  tester.view.physicalSize = size;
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
  testWidgets('list shows waiting orders and opens the detail', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(
        repository: repo,
        currentUser: _user(),
        swapLauncher: (
          _, {
          required order,
          required cancelMilliunits,
          required refundMinor,
        }) async {},
      ),
      const Size(390, 1400),
    );

    expect(find.text('Abebe Kebede'), findsOneWidget);
    expect(find.textContaining('R-1'), findsOneWidget);

    await tester.tap(find.text('Abebe Kebede'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Sugar 50kg'), findsOneWidget);
    expect(find.textContaining('Ordered'), findsOneWidget);
    expect(find.textContaining('Collected'), findsOneWidget);
    expect(find.textContaining('Cancelled'), findsOneWidget);
    expect(find.textContaining('Waiting'), findsOneWidget);
    expect(find.text('Hand over'), findsOneWidget);
    expect(find.text('Send to warehouse'), findsOneWidget);
    expect(find.text('Cancel remainder'), findsOneWidget);
    expect(find.text('Swap for a new sale'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('record pickup posts the take-now quantities', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await tester.tap(find.text('Abebe Kebede'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // The take-now field defaults to the full waiting quantity.
    await tester.tap(find.text('Hand over'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(repo.lastPickup, {'item-1': 8000});
    expect(tester.takeException(), isNull);
  });

  testWidgets('cashier sees no owner-only cancel or swap', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(
        repository: repo,
        currentUser: _user(role: 'CASHIER'),
      ),
      const Size(390, 1400),
    );
    await tester.tap(find.text('Abebe Kebede'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Hand over'), findsOneWidget);
    expect(find.text('Send to warehouse'), findsOneWidget);
    expect(find.text('Cancel remainder'), findsNothing);
    expect(find.text('Swap for a new sale'), findsNothing);
    expect(find.text('Refund method'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancel confirm shows the refund and posts CASH by default', (
    tester,
  ) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await tester.tap(find.text('Abebe Kebede'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.text('Cancel remainder'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Waiting 8000 of 10000 ordered on a 20000 revenue line -> share 16000
    // minor units, shown in the confirm before anything is written.
    expect(find.text('Cancel remainder?'), findsOneWidget);
    expect(find.textContaining('160.00 Br'), findsOneWidget);
    expect(find.textContaining('CASH'), findsWidgets);

    await tester.tap(find.text('Cancel remainder').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(repo.lastCancel, {'item-1': 8000});
    expect(repo.lastRefundMethod, 'CASH');
    expect(tester.takeException(), isNull);
  });

  testWidgets('swap confirm offers the checkout hand-off', (tester) async {
    var launched = false;
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(
        repository: repo,
        currentUser: _user(),
        swapLauncher:
            (
              ctx, {
              required order,
              required cancelMilliunits,
              required refundMinor,
            }) async {
              launched = true;
              expect(cancelMilliunits, {'item-1': 8000});
              expect(refundMinor, 16000);
            },
      ),
      const Size(390, 1400),
    );
    await tester.tap(find.text('Abebe Kebede'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.text('Swap for a new sale'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('Swap remainder?'), findsOneWidget);
    await tester.tap(find.text('Continue to sale'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(launched, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('send to warehouse posts quantity and chosen store', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await tester.tap(find.text('Abebe Kebede'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    await tester.tap(find.text('Send to warehouse'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Warehouse store'), findsOneWidget);
    await tester.tap(find.text('Send'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(repo.lastSend, {'item-1': 8000});
    expect(repo.lastSendStore, 'wh-1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty state and 360px layout stay clean', (tester) async {
    final repo = _FakePickups();
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(360, 800),
    );
    expect(find.text('Nothing waiting for pickup'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
