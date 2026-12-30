import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/payments/bank_picker.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';

import '../../helpers/sale_fixtures.dart';

class _FakeBulk implements BulkOrderRepository {
  bool discountOn = false;
  @override
  Future<void> setBulkCustomerDiscount(
    String customerId, {
    required bool on,
    required String userId,
  }) async {}

  List<BulkOrder> orders = [];
  BulkOrder? saved;
  bool loseAnswer = false;
  String? lastGroup;
  bool throwRefundOnCancel = false;
  final List<String?> cancelRefundMethods = [];

  ({int cash, int bank, String? name, bool full})? paid;

  @override
  Future<List<BulkOrder>> list({String? status, String? search}) async => orders;

  @override
  Future<BulkOrder> get(String id) async =>
      orders.where((o) => o.id == id).first;

  @override
  Future<void> save({
    required BulkOrder order,
    required String userId,
    String? refundMethod,
    int refundCashMinor = 0,
    String? bankName,
  }) async {
    saved = order;
    if (loseAnswer) {
      loseAnswer = false;
      throw Exception('Could not reach the server.');
    }
  }

  @override
  Future<List<BulkCustomer>> listBulkCustomers() async => [
    BulkCustomer(
      customer: PosCustomer(
        id: 'c-1',
        name: 'Aymen Tahir',
        phone: '0911234367',
        createdAt: _now,
      ),
      cityId: 'city-1',
      discountOn: discountOn,
    ),
  ];

  @override
  Future<List<FakturCity>> listCities() async => [
    FakturCity(
      id: 'city-1',
      name: 'Jigjiga',
      createdAt: _now,
      updatedAt: _now,
    ),
  ];

  @override
  Future<FakturCity> saveCity({
    String? id,
    required String name,
    required String userId,
  }) async => FakturCity(
    id: id ?? 'city-1',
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
  Future<void> addBulkCustomer(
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
  Future<void> take({
    required String lineId,
    required int quantityMilliunits,
    required String userId,
  }) async {}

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
  Future<void> undoPayment(String paymentId, {required String userId}) async =>
      undone.add(paymentId);
  final undone = <String>[];

  @override
  Future<String> payFaktur({
    required String orderId,
    required int cashMinor,
    required int bankMinor,
    String? bankName,
    required bool full,
    required String userId,
  }) async {
    paid = (cash: cashMinor, bank: bankMinor, name: bankName, full: full);
    lastGroup = 'pay-000001';
    return lastGroup!;
  }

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
  }) async {
    cancelRefundMethods.add(refundMethod);
    if (throwRefundOnCancel && refundMethod == null) {
      throw Exception('Refund needed: 100.00 Br. Choose Cash or Bank.');
    }
  }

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

final _now = DateTime(2026, 12, 21, 8);

Product _product(String id, String name, int price, int workers) => Product(
  id: id,
  name: name,
  code: id.toUpperCase(),
  unit: 'kuntal',
  sellingPriceMinorUnits: price,
  workersPriceMinorUnits: workers,
  avgCostMm: 100000,
  createdAt: _now,
  updatedAt: _now,
);

PosInventoryProductMatch _match(Product p, int onHand) => PosInventoryProductMatch(
  product: p,
  storeId: 'store-1',
  storeName: 'Store',
  onHandMilliunits: onHand,
);

BulkOrderLine _olderLine() => BulkOrderLine(
  id: 'older-line',
  orderId: 'older',
  lineNo: 1,
  productId: 'sugar',
  productNameSnapshot: 'sugar',
  unitLabel: 'kuntal',
  unitFactorMilliunits: 1000,
  quantityMilliunits: 39600,
  listPriceMinorUnits: 100000,
  unitPriceMinorUnits: 100000,
  workersPriceMinorUnits: 0,
  createdAt: _now.subtract(const Duration(days: 4)),
  updatedAt: _now.subtract(const Duration(days: 4)),
);

BulkOrder _older() => BulkOrder(
  id: 'older',
  orderNo: 11,
  customerId: 'c-1',
  storeId: 'store-1',
  createdBy: 'owner-1',
  createdAt: _now.subtract(const Duration(days: 4)),
  updatedAt: _now.subtract(const Duration(days: 4)),
  checkedAt: _now.subtract(const Duration(days: 4)),
  checkedBy: 'owner-1',
  customerName: 'Aymen Tahir',
  lines: [_olderLine()],
);

BulkOrderLine _line(String id, String name, int qty, int price, int workers,
        {int lineNo = 1}) =>
    BulkOrderLine(
      id: id,
      orderId: 'f2',
      lineNo: lineNo,
      productId: id,
      productNameSnapshot: name,
      unitLabel: 'kuntal',
      unitFactorMilliunits: 1000,
      quantityMilliunits: qty,
      listPriceMinorUnits: price,
      unitPriceMinorUnits: price,
      workersPriceMinorUnits: workers,
      unitCostMm: 100000,
      createdAt: _now,
      updatedAt: _now,
    );

BulkOrder _order({
  DateTime? archivedAt,
  List<BulkOrderPayment> payments = const [],
  List<BulkOrderTake> takes = const [],
}) => BulkOrder(
  payments: payments,
  takes: takes,
  id: 'f2',
  orderNo: 12,
  customerId: 'c-1',
  storeId: 'store-1',
  createdBy: 'owner-1',
  createdAt: _now,
  updatedAt: _now,
  checkedAt: _now,
  checkedBy: 'owner-1',
  archivedAt: archivedAt,
  customerName: 'Aymen Tahir',
  lines: [
    _line('sugar', 'sugar', 50000, 850000, 3000),
    _line('duket', 'duket', 20000, 1500000, 3000, lineNo: 2),
    _line('zeyt', 'zeyt', 100000, 210000, 500, lineNo: 3),
  ],
);

final _owner = User(
  id: 'owner-1',
  username: 'owner',
  passwordHash: 'x',
  salt: 'y',
  role: 'OWNER',
  permissions: const [],
);

Future<void> _pump(
  WidgetTester tester,
  Widget child, {
  double width = 1200,
}) async {
  tester.view.physicalSize = Size(width, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(theme: AppTheme.dark(), home: Scaffold(body: child)),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('create: qty empty, price locked, Create disabled, totals', (
    tester,
  ) async {
    final repo = _FakeBulk()..orders = [_older()];
    final inventory = FakePosInventoryRepository()
      ..stores.add(
        const PosSellableStore(
          id: 'store-1',
          name: 'Store',
          autoPicklist: false,
        ),
      )
      ..results['store-1'] = [
        _match(_product('sugar', 'sugar', 850000, 3000).copyWith(
          packUnits: const [ProductPackUnit(unit: 'piece', factorMilliunits: 12000)],
        ), 2000000),
        _match(_product('duket', 'duket', 1500000, 3000), 200000),
        _match(_product('zeyt', 'zeyt', 210000, 500), 200000),
      ];
    final credit = FakeCreditRepository()
      ..customers.add(
        PosCustomer(id: 'c-1', name: 'Aymen Tahir', createdAt: _now),
      );
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _owner,
        creditRepository: credit,
        posInventory: inventory,
        customer: PosCustomer(
          id: 'c-1',
          name: 'Aymen Tahir',
          createdAt: _now,
        ),
      ),
    );

    BusyButton createButton() =>
        tester.widget<BusyButton>(find.byKey(const Key('bulk_save')));
    expect(createButton().onPressed, isNull);

    // Choose the store, then add the three lines.
    await tester.tap(find.byKey(const Key('bulk_store_select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Store').last);
    await tester.pumpAndSettle();
    for (final name in ['sugar', 'duket', 'zeyt']) {
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('bulk_search_store-1')),
          matching: find.byType(TextField),
        ),
        name,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(name).last);
      await tester.pumpAndSettle();
      if (name == 'sugar') {
        // B5, choose the unit before saving.
        expect(find.text('Pick unit'), findsOneWidget);
        expect(createButton().onPressed, isNull);
        // B-fix4, a quantity without a unit earns no workers' pay.
        await tester.enterText(find.byKey(const ValueKey('bulk_qty_0')), '5');
        await tester.pump();
        expect(find.text('150'), findsNothing);
        await tester.enterText(find.byKey(const ValueKey('bulk_qty_0')), '');
        await tester.tap(find.text('Pick unit'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('kuntal').last);
        await tester.pumpAndSettle();
      }
    }

    // Qty starts empty, price cell is read-only even for the owner.
    for (var i = 0; i < 3; i++) {
      final qty = tester.widget<TextField>(
        find.byKey(ValueKey('bulk_qty_$i')),
      );
      expect(qty.controller!.text, isEmpty);
      expect(
        find.descendant(
          of: find.byKey(ValueKey('bulk_price_$i')),
          matching: find.byType(EditableText),
        ),
        findsNothing,
      );
    }
    expect(createButton().onPressed, isNull);

    await tester.enterText(find.byKey(const ValueKey('bulk_qty_0')), '50');
    await tester.enterText(find.byKey(const ValueKey('bulk_qty_1')), '20');
    await tester.enterText(find.byKey(const ValueKey('bulk_qty_2')), '100');
    await tester.pump();

    expect(createButton().onPressed, isNotNull);
    // B1, whole amounts omit cents.
    expect(find.text('935,000'), findsWidgets);
    expect(find.text('2,600'), findsWidgets);
    expect(find.textContaining('937,600'), findsWidgets);

    // The answer gets lost and Create is pressed again: the same faktur and
    // the same lines, not a second one.
    repo.loseAnswer = true;
    await tester.tap(find.byKey(const Key('bulk_save')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final first = repo.saved!;
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    repo.saved = null;
    await tester.tap(find.byKey(const Key('bulk_save')));
    await tester.pump();
    expect(repo.saved!.id, first.id);
    expect(
      [for (final l in repo.saved!.lines) l.id],
      [for (final l in first.lines) l.id],
    );
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets("a new faktur on a phone takes the customer's Discount", (
    tester,
  ) async {
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: _FakeBulk()..discountOn = true,
        currentUser: _owner,
        creditRepository: FakeCreditRepository(),
        posInventory: FakePosInventoryRepository(),
        customer: PosCustomer(
          id: 'c-1',
          name: 'Aymen Tahir',
          createdAt: _now,
        ),
      ),
    );
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();

    final front = find.widgetWithText(TextField, 'የፊት ቀሪ');
    await tester.scrollUntilVisible(
      front,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    // It says so, with no switch here: the switch is in the customer's menu.
    expect(find.text('Discount'), findsOneWidget);
    expect(find.byType(Switch), findsNothing);
    await tester.enterText(front, '1234');
    await tester.pumpAndSettle();
    expect(find.textContaining('1,234'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Mark paid takes any part up to what is due and asks the bank', (
    tester,
  ) async {
    bankListLoader = () async => ['CBE', 'Awash'];
    addTearDown(() => bankListLoader = null);
    final older = _older();
    final order = _order();
    final repo = _FakeBulk()..orders = [older, order];
    final inventory = FakePosInventoryRepository()
      ..stores.add(
        const PosSellableStore(
          id: 'store-1',
          name: 'Store',
          autoPicklist: false,
        ),
      );
    final credit = FakeCreditRepository()
      ..customers.add(
        PosCustomer(id: 'c-1', name: 'Aymen Tahir', createdAt: _now),
      );
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _owner,
        creditRepository: credit,
        posInventory: inventory,
        order: order,
      ),
    );

    await tester.ensureVisible(find.byKey(const Key('bulk_step_paid')));
    await tester.tap(find.byKey(const Key('bulk_step_paid')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    BusyButton saveButton() =>
        tester.widget<BusyButton>(find.byKey(const Key('bulk_pay_save')));
    expect(saveButton().onPressed, isNull);
    expect(find.text('To pay'), findsOneWidget);

    await tester.tap(find.text('All cash'));
    await tester.pump();
    expect(saveButton().onPressed, isNotNull);

    await tester.enterText(find.byKey(const Key('bulk_pay_bank')), '1');
    await tester.pump();
    expect(saveButton().onPressed, isNull);

    // No Full or Partial to choose: 1 Br alone is fine.
    expect(find.text('Partial'), findsNothing);
    await tester.enterText(find.byKey(const Key('bulk_pay_cash')), '');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Left after this'), findsOneWidget);
    // The bank part needs its bank.
    expect(saveButton().onPressed, isNull);
    await tester.tap(find.byKey(const Key('bank_picker')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Awash').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(saveButton().onPressed, isNotNull);
    await tester.tap(find.byKey(const Key('bulk_pay_save')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(repo.paid, (cash: 0, bank: 100, name: 'Awash', full: false));
    await tester.pump(const Duration(seconds: 3));
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets('a faktur in history still takes a payment at $width', (
      tester,
    ) async {
      final order = _order(archivedAt: _now);
      final repo = _FakeBulk()..orders = [order];
      await _pump(
        tester,
        BulkOrderEditorScreen(
          repository: repo,
          currentUser: _owner,
          creditRepository: FakeCreditRepository(),
          posInventory: FakePosInventoryRepository(),
          order: order,
        ),
        width: width,
      );
      expect(find.text('Save to history'), findsNothing);
      expect(find.byKey(const Key('bulk_step_release')), findsNothing);
      final markPaid = find.byKey(const Key('bulk_step_paid'));
      expect(tester.widget<BusyButton>(markPaid).onPressed, isNotNull);
      await tester.ensureVisible(find.byKey(const Key('bulk_step_paid')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('bulk_step_paid')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byKey(const Key('bulk_pay_cash')), '100');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('bulk_pay_save')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(repo.paid, (cash: 10000, bank: 0, name: null, full: false));
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });
  }

  for (final width in [390.0, 1200.0]) {
    testWidgets('an item says in red how many went to ቀሪ እቃ at $width', (
      tester,
    ) async {
      BulkOrderTake take(String id, String kind, int milli) => BulkOrderTake(
        id: id,
        orderId: 'f2',
        lineId: 'sugar',
        kind: kind,
        quantityMilliunits: milli,
        createdBy: 'owner-1',
        createdAt: _now,
      );
      final order = _order(
        takes: [
          take('t1', 'TAKE', 46000),
          take('t2', 'LATER', 4000),
          // Given later from ቀሪ እቃ: what was sent stays the same.
          take('t3', 'TAKE', 1000),
        ],
      );
      await _pump(
        tester,
        BulkOrderEditorScreen(
          repository: _FakeBulk()..orders = [order],
          currentUser: _owner,
          creditRepository: FakeCreditRepository(),
          posInventory: FakePosInventoryRepository(),
          order: order,
        ),
        width: width,
      );
      final sent = find.text('4 sent to ቀሪ እቃ');
      expect(sent, findsOneWidget);
      expect(tester.widget<Text>(sent).style?.color, AppDesign.amountRed);
      expect(find.textContaining(RegExp(r'\d sent to ቀሪ እቃ')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a payment typed wrong is undone after a question', (
    tester,
  ) async {
    BulkOrderPayment row(String id, String kind) => BulkOrderPayment(
      id: id,
      orderId: 'order-1',
      kind: kind,
      method: 'BANK',
      bankName: 'CBE',
      amountMinorUnits: 700,
      itemsPartMinorUnits: 700,
      workersPartMinorUnits: 0,
      createdBy: 'owner-1',
      createdAt: _now,
    );
    final order = _order(
      archivedAt: _now,
      payments: [row('a', 'PAYMENT'), row('b', 'PAYMENT'), row('undo:b', 'UNDO')],
    );
    final repo = _FakeBulk()..orders = [order];
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _owner,
        creditRepository: FakeCreditRepository(),
        posInventory: FakePosInventoryRepository(),
        order: order,
      ),
      width: 360,
    );
    // The one that is undone already is not shown any more.
    expect(find.byKey(const Key('undo_payment_b')), findsNothing);
    final undo = find.byKey(const Key('undo_payment_a'));
    await tester.ensureVisible(undo);
    await tester.pump();
    await tester.tap(undo);
    await tester.pumpAndSettle();
    expect(repo.undone, isEmpty);
    await tester.tap(find.text('Undo payment'));
    await tester.pump(const Duration(seconds: 3));
    expect(repo.undone, ['a']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cancel faktur asks Cash/Bank and retries with it', (
    tester,
  ) async {
    final repo = _FakeBulk()
      ..orders = [_older(), _order()]
      ..throwRefundOnCancel = true;
    final inventory = FakePosInventoryRepository()
      ..stores.add(
        const PosSellableStore(
          id: 'store-1',
          name: 'Store',
          autoPicklist: false,
        ),
      );
    await _pump(
      tester,
      BulkOrderEditorScreen(
        repository: repo,
        currentUser: _owner,
        posInventory: inventory,
        order: _order(),
      ),
    );

    await tester.tap(find.byKey(const Key('more-menu-button')).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel faktur').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel faktur').first);
    await tester.pumpAndSettle();

    expect(find.text('Refund needed'), findsOneWidget);
    await tester.tap(find.text('Cash').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('money_back_confirm')));
    await tester.pumpAndSettle();

    expect(repo.cancelRefundMethods, [null, 'CASH']);
  });

  // A slow press took the focus from the search field first; the list then
  // closed under the finger and the item was not added.
  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
      for (final width in [430.0, 800.0, 1200.0]) {
        testWidgets('pressing a found item adds it: ${platform.name} '
            '${kind.name} $width', (tester) async {
          final inventory = FakePosInventoryRepository()
            ..stores.add(
              const PosSellableStore(
                id: 'store-1',
                name: 'Store',
                autoPicklist: false,
              ),
            )
            ..results['store-1'] = [
              _match(_product('duket', 'duket', 1500000, 3000), 200000),
            ];
          await _pump(
            tester,
            BulkOrderEditorScreen(
              repository: _FakeBulk(),
              currentUser: _owner,
              creditRepository: FakeCreditRepository(),
              posInventory: inventory,
              customer: PosCustomer(
                id: 'c-1',
                name: 'Aymen Tahir',
                createdAt: _now,
              ),
            ),
            width: width,
          );
          await tester.tap(find.byKey(const Key('bulk_store_select')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Store').last);
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('item_search_field')));
          await tester.enterText(
            find.byKey(const Key('item_search_field')),
            'duk',
          );
          await tester.pumpAndSettle();
          final press = await tester.startGesture(
            tester.getCenter(find.byKey(const ValueKey('item_search_result_0'))),
            kind: kind,
          );
          for (var i = 0; i < 8; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await press.up();
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('bulk_row_total_0')), findsOneWidget);
        }, variant: TargetPlatformVariant.only(platform));
      }
    }
  }
}
