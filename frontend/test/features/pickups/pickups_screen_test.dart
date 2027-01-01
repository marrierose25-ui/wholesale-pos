import 'package:wholesale_pos_app/core/utils/date_formatter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/pickups/pickups_screen.dart';

/// The screens open last month by the real clock.
final _lm = DateTime(DateTime.now().year, DateTime.now().month - 1);

// Pickups desk: the waiting-orders list with its customer
// cards, the per-line Bought/Collected/At warehouse/Waiting-here table with
// "Hand over now" steppers, the Hand over button, and the owner-only
// Send / Cancel / Swap entries behind the ⋮ menu.
class _FakePickups implements PickupRepository {
  @override
  Future<void> undoPickup({
    required String saleId,
    required String saleItemId,
    required int quantityMilliunits,
    required String userId,
  }) async => lastUndo = {saleItemId: quantityMilliunits};
  Map<String, int>? lastUndo;
  List<WaitingPickupOrder> orders = [];
  List<WaitingPickupOrder> doneOrders = [];
  List<PickupHistoryRow> history = [];
  List<PickupRefund> refunds = [];
  Map<String, int>? lastPickup;
  Map<String, int>? lastSend;
  String? lastSendStore;
  Map<String, int>? lastCancel;
  String? lastRefundMethod;
  String? lastBank;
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
    int refundCashMinor = 0,
    String? bankName,
    required String userId,
  }) async {
    lastCancel = cancelMilliunits;
    lastRefundMethod = refundMethod;
    lastBank = bankName;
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
    // A second warehouse so the preselect (sale's own store) is visible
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
  @override
  Future<List<PickupRefund>> listRefunds({
    required DateTime from,
    required DateTime to,
  }) async => refunds
      .where((r) => !r.createdAt.isBefore(from) && r.createdAt.isBefore(to))
      .toList();
  @override
  Future<List<PickupRefund>> listFakturRefunds({
    required DateTime from,
    required DateTime to,
    String? orderId,
  }) async => const [];
}

User _user({String role = 'OWNER', List<String> permissions = const []}) => User(
  id: 'u1',
  username: role == 'OWNER' ? 'owner' : 'cashier',
  passwordHash: 'x',
  salt: 'y',
  role: role,
  permissions: permissions,
);

/// A refund window starts with nothing chosen.
Future<void> _fill(WidgetTester tester, String quantity) async {
  final box = find.byKey(const ValueKey('pickup_dialog_item-1'));
  expect(tester.widget<QtyStepper>(find.ancestor(of: box, matching: find.byType(QtyStepper))).controller.text, '0');
  expect(
    tester.widget<BusyButton>(find.byKey(const Key('pickup_dialog_confirm'))).onPressed,
    isNull,
  );
  await tester.enterText(box, quantity);
  await tester.pump();
}

WaitingPickupOrder _order({int loanMinorUnits = 0, int loanAvailableMinorUnits = 0}) =>
    WaitingPickupOrder(
  saleId: 'sale-1',
  receiptNumber: 'R-1',
  customerName: 'Abebe Kebede',
  customerId: 'cust-1',
  customerPhone: '0911-223344',
  saleDate: DateTime(_lm.year, _lm.month, 10),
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

/// A fully resolved sale for the "Done" pill.
WaitingPickupOrder _doneOrder() => WaitingPickupOrder(
  saleId: 'sale-2',
  receiptNumber: 'R-2',
  customerName: 'Selam Trading',
  customerId: 'cust-2',
  customerPhone: '0911-556677',
  saleDate: DateTime(_lm.year, _lm.month, 12),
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
  await tester.tap(find.byTooltip('More'));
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
    expect(find.text('1 customer waiting'), findsOneWidget);
    expect(find.text('1 item waiting'), findsOneWidget);

    await _openDetail(tester);

    expect(find.textContaining('Sugar 50kg'), findsWidgets);
    expect(find.textContaining('Bought'), findsNothing);
    expect(find.textContaining('Collected'), findsNothing);
    expect(find.textContaining('Left 8'), findsOneWidget);
    expect(find.textContaining('Sold price'), findsWidgets);
    expect(find.text('Hand over'), findsOneWidget);
    expect(find.text('Nothing collected yet'), findsNothing);

    await _openMenu(tester);
    expect(find.text('Send to warehouse…'), findsOneWidget);
    expect(find.byKey(const Key('pickup_refund')), findsOneWidget);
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
        currentUser: _user(role: 'CASHIER', permissions: const ['pickups']),
      ),
      const Size(390, 1400),
    );
    await _openDetail(tester);

    expect(find.text('Hand over'), findsOneWidget);
    await _openMenu(tester);
    expect(find.text('Send to warehouse…'), findsOneWidget);
    expect(find.byKey(const Key('pickup_refund')), findsOneWidget);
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
    await tester.tap(find.byKey(const Key('pickup_refund')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _fill(tester, '8');

    // Waiting 8000 of 10000 ordered on a 20000 revenue line -> share 16000
    // minor units, shown in the dialog before anything is written.
    expect(find.text('Refund ቀሪ እቃ'), findsOneWidget);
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
    await tester.tap(find.byKey(const Key('pickup_refund')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _fill(tester, '8');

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

  testWidgets('a refund by bank asks which bank', (tester) async {
    bankListLoader = () async => ['CBE', 'Awash'];
    addTearDown(() => bankListLoader = null);
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    Future<void> tap(Finder f) async {
      await tester.tap(f);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await tap(find.byKey(const Key('pickup_refund')));
    await _fill(tester, '8');
    await tap(find.byKey(const ValueKey('pickup_refund_BANK')));
    await tap(find.byKey(const Key('pickup_dialog_confirm')));
    expect(repo.lastCancel, isNull);
    await tap(find.byKey(const Key('bank_picker')));
    await tap(find.text('CBE').last);
    await tap(find.byKey(const Key('pickup_dialog_confirm')));
    expect((repo.lastRefundMethod, repo.lastBank), ('BANK', 'CBE'));
  });

  testWidgets('refund dialog hides Off the loan without a loan', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await tester.tap(find.byKey(const Key('pickup_refund')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _fill(tester, '8');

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
    await tester.tap(find.byKey(const Key('pickup_refund')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _fill(tester, '8');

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
          createdAt: DateTime(_lm.year, _lm.month, 13),
        ),
      ];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );

    expect(find.text('Selam Trading'), findsNothing);

    await tester.tap(find.byTooltip('ቀሪ እቃ options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
      await tester.tap(find.text('This month'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last month'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(formatDayMonthShort(DateTime(_lm.year, _lm.month, 12))).first);
      await tester.pumpAndSettle();

    // The Done card: customer + phone, receipt on the right, collected line.
    expect(find.text('Selam Trading'), findsOneWidget);
    expect(find.textContaining('0911-556677'), findsOneWidget);
    expect(find.textContaining('R-2'), findsOneWidget);
    expect(find.textContaining('6 collected'), findsOneWidget);
    expect(find.text('Done'), findsWidgets);

    await tester.tap(find.text('Selam Trading'));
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

  testWidgets('History lists each refund on its own day with its items and money', (
    tester,
  ) async {
    final fullyRefunded = WaitingPickupOrder(
      saleId: 'sale-3',
      receiptNumber: 'R-3',
      customerName: 'Refunded Only',
      saleDate: DateTime(_lm.year, _lm.month, 12),
      waitingItemCount: 0,
      lines: const [
        WaitingPickupLine(
          saleItemId: 'item-3',
          productName: 'Flour 25kg',
          orderedMilliunits: 6000,
          collectedMilliunits: 0,
          cancelledMilliunits: 6000,
          waitingMilliunits: 0,
          revenueMinorUnits: 12000,
        ),
      ],
    );
    final repo = _FakePickups()
      ..doneOrders = [_doneOrder(), fullyRefunded]
      ..refunds = [
        PickupRefund(
          id: 'rf-1',
          saleId: 'sale-1',
          receiptNumber: 'R-1',
          customerName: 'Abebe Kebede',
          saleDate: DateTime(_lm.year, _lm.month, 10),
          createdAt: DateTime(_lm.year, _lm.month, 12, 10, 30),
          createdBy: 'u2',
          actorName: 'Dawit',
          refundMinorUnits: 500,
          parts: const [
            PickupRefundPart(method: 'CASH', amountMinorUnits: 500),
          ],
          lines: const [
            PickupRefundLine(
              saleItemId: 'item-1',
              productName: 'Sugar 50kg',
              stockUnit: 'kg',
              quantityMilliunits: 500,
              amountMinorUnits: 500,
            ),
          ],
        ),
      ];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await tester.tap(find.byTooltip('ቀሪ እቃ options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('This month'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Last month'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(formatDayMonthShort(DateTime(_lm.year, _lm.month, 12))).first);
    await tester.pumpAndSettle();

    // The refund is its own entry with a Refunded chip and how it was paid.
    expect(find.text('Abebe Kebede'), findsOneWidget);
    expect(find.text('Refunded'), findsWidgets);
    expect(find.text('Cash'), findsWidgets);
    expect(find.textContaining('0.5 kg'), findsOneWidget);
    expect(find.textContaining('by Dawit'), findsOneWidget);
    // A sale all refunded and none collected is not also a Done entry.
    expect(find.text('Refunded Only'), findsNothing);
    expect(find.text('Selam Trading'), findsOneWidget);
    // The Refunds filter pill exists beside Normal and Faktur.
    expect(find.text('Refunds'), findsOneWidget);

    await tester.tap(find.text('Abebe Kebede'));
    await tester.pumpAndSettle();
    expect(find.text('Items'), findsOneWidget);
    expect(find.text('Money back'), findsOneWidget);
    expect(find.text('Dawit'), findsOneWidget);
    expect(find.textContaining('0.5 kg'), findsWidgets);
    expect(find.text('R-1'), findsWidgets);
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
    await tester.tap(find.byTooltip('ቀሪ እቃ options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('History'));
    await tester.pumpAndSettle();
    expect(
      find.text('No ቀሪ እቃ in this period'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('warehouse-store sale sends to warehouse by default', (
    tester,
  ) async {
    // A sale whose stock store is a warehouse (auto_picklist)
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
          saleDate: DateTime(_lm.year, _lm.month, 10),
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

  testWidgets('the owner undoes 1 of 2 handed over', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(repository: repo, currentUser: _user()),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    await tester.tap(find.text('Undo hand-over…'));
    await tester.pumpAndSettle();
    await _fill(tester, '1');
    await tester.tap(find.byKey(const Key('pickup_dialog_confirm')));
    await tester.pumpAndSettle();
    expect(repo.lastUndo, isNull, reason: 'it asks first');
    expect(find.text('Undo giving 1 of Sugar 50kg?'), findsOneWidget);
    await tester.tap(find.text('Undo give').last);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(repo.lastUndo, {'item-1': 1000});
    expect(tester.takeException(), isNull);
  });

  testWidgets('a worker sees no Undo hand-over', (tester) async {
    final repo = _FakePickups()..orders = [_order()];
    await _pump(
      tester,
      PickupsScreen(
        repository: repo,
        currentUser: _user(role: 'CASHIER', permissions: const ['pickups']),
      ),
      const Size(390, 1400),
    );
    await _openDetail(tester);
    await _openMenu(tester);
    expect(find.text('Undo hand-over…'), findsNothing);
  });
}
