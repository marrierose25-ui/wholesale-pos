import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';

// F1 Pickups desk (Round 3): the waiting-orders list with its customer
// cards, the per-line Bought/Collected/At warehouse/Waiting-here table with
// "Hand over now" steppers, the Hand over button, and the owner-only
// Send / Cancel / Swap entries behind the ⋮ menu.
class _FakePickups implements PickupRepository {
  List<WaitingPickupOrder> orders = [];
  List<WaitingPickupOrder> doneOrders = [];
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
  Future<List<WaitingPickupOrder>> listDone({String? search, DateTime? from}) async =>
      doneOrders;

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
    PickupWarehouseStore(id: 'wh-1', name: 'Store One'),
    // A second warehouse so the F3 preselect (sale's own store) is visible
    // against the first-store default.
    PickupWarehouseStore(id: 'wh-2', name: 'Warehouse Two'),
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

User _user({String role = 'OWNER', List<String> permissions = const []}) => User(
  id: 'u1',
  username: role == 'OWNER' ? 'owner' : 'cashier',
  passwordHash: 'x',
  salt: 'y',
  role: role,
  permissions: permissions,
);

WaitingPickupOrder _order({int loanMinorUnits = 0, int loanAvailableMinorUnits = 0}) =>
    WaitingPickupOrder(
  saleId: 'sale-1',
  receiptNumber: 'R-1',
  customerName: 'Abebe Kebede',
  customerId: 'cust-1',
  customerPhone: '0911-223344',
  saleDate: DateTime(2026, 11, 10),
  waitingItemCount: 1,
  loanMinorUnits: loanMinorUnits,
  loanAvailableMinorUnits: loanAvailableMinorUnits,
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

/// A fully resolved sale for the "Done" pill (Round 4 F2).
WaitingPickupOrder _doneOrder() => WaitingPickupOrder(
  saleId: 'sale-2',
  receiptNumber: 'R-2',
  customerName: 'Selam Trading',
  customerId: 'cust-2',
  customerPhone: '0911-556677',
  saleDate: DateTime(2026, 11, 12),
  waitingItemCount: 0,
  lines: const [
    WaitingPickupLine(
      saleItemId: 'item-2',
      productName: 'Flour 25kg',
      orderedMilliunits: 6000,
      collectedMilliunits: 6000,
      cancelledMilliunits: 0,
      waitingMilliunits: 0,
      revenueMinorUnits: 12000,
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

Future<void> _openDetail(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('pickup_sale-1')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byTooltip('More')); // Round 5: F1
  await tester.pumpAndSettle();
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
    expect(find.textContaining('0911-223344'), findsOneWidget);
    expect(find.textContaining('Sugar 50kg'), findsWidgets);
    expect(find.text('1 customer waiting'), findsOneWidget); // Round 5: F1
    expect(find.text('1 item waiting'), findsOneWidget);

    await _openDetail(tester);

    expect(find.textContaining('Sugar 50kg'), findsWidgets);
    expect(find.textContaining('Bought 10'), findsOneWidget);
    expect(find.textContaining('Collected 2'), findsOneWidget);
    expect(find.textContaining('Waiting here 8'), findsOneWidget);
    expect(find.text('Hand over'), findsOneWidget);
    expect(find.text('Nothing collected yet'), findsNothing);

    await _openMenu(tester);
    expect(find.text('Send to warehouse…'), findsOneWidget);
    expect(find.text('Refund what remains'), findsOneWidget);
    expect(find.text('Swap item…'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('record pickup posts the entered hand-over quantity', (
    tester,
  ) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);

    // Enter the full waiting quantity on the "Hand over now" stepper.
    await tester.enterText(
      find.byKey(const ValueKey('pickup_hand_item-1')),
      '8',
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byKey(const Key('pickup_hand_over')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(repo.lastPickup, {'item-1': 8000});
    expect(tester.takeException(), isNull);
  });

  testWidgets('cashier sees refund what remains but no swap', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(
        repository: repo,
        currentUser: _user(role: 'CASHIER', permissions: const ['pickups']), // Round 6: D5
      ),
      const Size(390, 1400),
    );
    await _openDetail(tester);

    expect(find.text('Hand over'), findsOneWidget);
    await _openMenu(tester);
    expect(find.text('Send to warehouse…'), findsOneWidget);
    expect(find.text('Refund what remains'), findsOneWidget); // Round 6: D5
    expect(find.text('Swap item…'), findsNothing);
    expect(find.text('Refund from'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('refund dialog shows the refund and posts CASH by default', (
    tester,
  ) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Refund what remains')); // Round 6: D5
    await tester.pumpAndSettle();

    // Waiting 8000 of 10000 ordered on a 20000 revenue line -> share 16000
    // minor units, shown in the dialog before anything is written.
    expect(find.text('Refund ቀሪ እቃ'), findsOneWidget); // Round 6: D5
    expect(find.text('Refund'), findsWidgets);
    expect(find.text('160'), findsOneWidget);
    expect(find.text('Cash'), findsWidgets);

    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(repo.lastCancel, {'item-1': 8000});
    expect(repo.lastRefundMethod, 'CASH');
    expect(tester.takeException(), isNull);
  });

  testWidgets('refund dialog offers Off the loan and pre-picks it when it fits', (
    tester,
  ) async {
    final repo = _FakePickups()
      ..orders = [_order(loanMinorUnits: 20000, loanAvailableMinorUnits: 20000)];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Refund what remains')); // Round 6: D5
    await tester.pumpAndSettle();

    expect(find.text('Cash'), findsWidgets);
    expect(find.text('Bank'), findsOneWidget);
    expect(find.text('Off the loan'), findsOneWidget);
    expect(find.textContaining('This sale has a loan of 200'), findsOneWidget);
    expect(find.textContaining('No money goes back.'), findsOneWidget);

    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.lastCancel, {'item-1': 8000});
    expect(repo.lastRefundMethod, 'LOAN');
    expect(tester.takeException(), isNull);
  });

  testWidgets('refund dialog hides Off the loan without a loan', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Refund what remains')); // Round 6: D5
    await tester.pumpAndSettle();

    expect(find.text('Off the loan'), findsNothing);
    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.lastRefundMethod, 'CASH');
    expect(tester.takeException(), isNull);
  });

  testWidgets('refund dialog keeps Cash when the refund is above loan headroom', (
    tester,
  ) async {
    final repo = _FakePickups()
      ..orders = [_order(loanMinorUnits: 20000, loanAvailableMinorUnits: 10000)];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Refund what remains')); // Round 6: D5
    await tester.pumpAndSettle();

    expect(find.text('Off the loan'), findsOneWidget);
    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(repo.lastRefundMethod, 'CASH');
    expect(tester.takeException(), isNull);
  });

  testWidgets('swap dialog offers the checkout hand-off', (tester) async {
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
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Swap item…'));
    await tester.pumpAndSettle();

    expect(find.text('Swap item'), findsOneWidget);
    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(launched, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('send dialog posts quantity and chosen store', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Send to warehouse…'));
    await tester.pumpAndSettle();

    expect(find.text('Send to warehouse'), findsOneWidget);
    expect(find.text('Warehouse store'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('pickup_dialog_item-1')),
      '8',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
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
    expect(find.text('No customers waiting to collect'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('History lists finished sales with a read-only detail', (
    tester,
  ) async {
    final repo = _FakePickups()
      ..orders = [_order()]
      ..doneOrders = [_doneOrder()]
      ..history = [
        PickupHistoryRow(
          id: 'h1',
          saleItemId: 'item-2',
          kind: 'PICKUP',
          quantityMilliunits: 6000,
          refundMinorUnits: 0,
          createdBy: 'u1',
          actorName: 'owner',
          createdAt: DateTime(2026, 11, 13),
        ),
      ];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );

    expect(find.text('Orders'), findsOneWidget); // Round 5: F1
    // Round 5 F-fix1: no faktur repository here, so no Faktur pill.
    expect(find.text('Faktur'), findsNothing);
    expect(find.text('Selam Trading'), findsNothing);

    await tester.tap(find.byTooltip('ቀሪ እቃ options')); // Round 5: F1
    await tester.pumpAndSettle();
    await tester.tap(find.text('History')); // Round 5: F1
    await tester.pumpAndSettle();
      await tester.tap(find.text('This month')); // Round 5: G0
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last month'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('12 Nov').first);
      await tester.pumpAndSettle();

    // The Done card: customer + phone, receipt on the right, collected line.
    expect(find.text('Selam Trading'), findsOneWidget);
    expect(find.textContaining('0911-556677'), findsOneWidget);
    expect(find.textContaining('R-2'), findsOneWidget);
    expect(find.textContaining('6 collected'), findsOneWidget);
    expect(find.text('Done'), findsWidgets);

    await tester.tap(find.text('Selam Trading')); // Round 5: F1
    await tester.pumpAndSettle();

    // Read-only detail: the final split and the history, no actions.
    expect(find.textContaining('Flour 25kg'), findsWidgets);
    expect(find.textContaining('Bought 6'), findsOneWidget);
    expect(find.textContaining('Collected 6'), findsWidgets);
    expect(find.textContaining('Cancelled 0'), findsOneWidget);
    expect(find.text('Handed over Flour 25kg 6'), findsOneWidget);
    expect(find.text('Hand over'), findsNothing);
    expect(find.byType(QtyStepper), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('History with nothing finished shows its empty state', (
    tester,
  ) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 800),
    );
    await tester.tap(find.byTooltip('ቀሪ እቃ options')); // Round 5: F1
    await tester.pumpAndSettle();
    await tester.tap(find.text('History')); // Round 5: F1
    await tester.pumpAndSettle();
    expect(
      find.text('No ቀሪ እቃ in this period'),
      findsOneWidget,
    ); // Round 5: F1
    expect(tester.takeException(), isNull);
  });

  testWidgets('warehouse-store sale sends to warehouse by default', (
    tester,
  ) async {
    // Round 4 F3: a sale whose stock store is a warehouse (auto_picklist)
    // flips the detail's default action — primary "Send to warehouse", and
    // "Hand over now" moves into the 3-dot menu. The send dialog preselects
    // the sale's own warehouse store.
    final repo = _FakePickups()
      ..orders = [
        WaitingPickupOrder(
          saleId: 'sale-1',
          receiptNumber: 'R-1',
          customerName: 'Abebe Kebede',
          customerId: 'cust-1',
          customerPhone: '0911-223344',
          saleStoreId: 'wh-2',
          saleFromWarehouseStore: true,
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
        ),
      ];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);

    expect(find.byKey(const Key('pickup_send_primary')), findsOneWidget);
    expect(find.text('Hand over'), findsNothing);

    // The primary button opens the send dialog with the sale's store (wh-2,
    // not the first warehouse) preselected.
    await tester.tap(find.byKey(const Key('pickup_send_primary')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Warehouse store'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('pickup_dialog_item-1')),
      '8',
    );
    await tester.pump();
    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(repo.lastSend, {'item-1': 8000});
    expect(repo.lastSendStore, 'wh-2');

    // Let the "Sent to warehouse" result card close itself (1.6 s timer).
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 400));

    // Hand over moved into the 3-dot menu.
    await _openMenu(tester);
    expect(find.text('Hand over now…'), findsOneWidget);
    expect(find.text('Send to warehouse…'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
