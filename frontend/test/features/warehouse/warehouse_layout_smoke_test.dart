import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/auth/features.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/warehouse/picklist_detail_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_history_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/warehouse_screen.dart';

// Layout and behaviour guard for the Round 4 Warehouse flow (F1 "Give"): the
// To give list with history-style cards, the Give quantity sheet starting at
// zero, the item table with Ordered | Given | Left | [Give] plus the row ⋮
// (Give/Edit/Delete) and the detail ⋮ (Give all / Print list / Delete list),
// and the history screen's cards and preview. Renders at a real phone width
// and a desktop width and fails on any RenderFlex overflow.
class _FakeRepo implements PicklistRepository {
  _FakeRepo({this.picklists = const [], this.items = const []});

  final List<Picklist> picklists;
  List<PicklistItem> items;
  bool failGetItems = false;
  int quantityUpdates = 0;
  List<PicklistItem>? lastQuantityUpdate;
  Picklist? createdHeader;
  List<PicklistItem>? createdItems;
  PicklistItem? updatedItem;
  String? deletedItemId;
  String? deletedPicklistId;

  @override
  Future<List<PicklistCustomer>> getCustomers() async => const [];

  @override
  Future<List<PicklistItem>> getItems(String picklistId) async {
    if (failGetItems) throw StateError('Could not load picklist items.');
    return items;
  }

  @override
  Future<List<Picklist>> getPicklists({String? status}) async => picklists;

  @override
  Future<void> addCustomer(PicklistCustomer customer) async {}

  @override
  Future<void> createPicklist(
    Picklist picklist,
    List<PicklistItem> items,
  ) async {
    createdHeader = picklist;
    createdItems = items;
    this.items = items;
  }

  @override
  Future<void> updateItemQuantities(
    String picklistId,
    List<PicklistItem> updatedItems,
  ) async {
    quantityUpdates++;
    lastQuantityUpdate = updatedItems;
    items = [
      for (final old in items)
        updatedItems.firstWhere((n) => n.id == old.id, orElse: () => old),
    ];
  }

  @override
  Future<void> toggleItemTaken(
    String picklistId,
    String itemId,
    bool isTaken,
  ) async {
    items = [
      for (final i in items)
        if (i.id == itemId)
          i.copyWith(takenQty: isTaken ? i.requestedQty : 0)
        else
          i,
    ];
  }

  @override
  Future<void> updatePicklistItem(PicklistItem item) async {
    updatedItem = item;
    items = [
      for (final i in items)
        if (i.id == item.id) item else i,
    ];
  }

  @override
  Future<void> deletePicklistItem(String picklistId, String itemId) async {
    deletedItemId = itemId;
    items = [
      for (final i in items)
        if (i.id != itemId) i,
    ];
  }

  @override
  Future<void> deletePicklist(String picklistId) async {
    deletedPicklistId = picklistId;
  }
}

Picklist _picklist({
  String id = 'p1',
  String customer = 'Aymen',
  String status = Picklist.statusPending,
  DateTime? created,
}) => Picklist(
  id: id,
  customerName: customer,
  status: status,
  createdBy: 'u1',
  createdAt: created ?? DateTime(2026, 11, 6),
  updatedAt: created ?? DateTime(2026, 11, 6),
);

PicklistItem _item({
  String id = 'i1',
  String product = 'Sugar',
  int requested = 5,
  int taken = 0,
  String unit = 'Karton',
  int price = 4550,
}) => PicklistItem(
  id: id,
  picklistId: 'p1',
  productName: product,
  requestedQty: requested,
  takenQty: taken,
  unit: unit,
  unitPriceMinorUnits: price,
  lineTotalMinorUnits: price * requested,
  updatedAt: DateTime(2026, 11, 6),
);

User _user() => User(
  id: 'u1',
  username: 'owner',
  passwordHash: 'x',
  salt: 'y',
  role: 'OWNER',
);

User _staff(List<String> permissions) => User(
  id: 'u2',
  username: 'staff',
  passwordHash: 'x',
  salt: 'y',
  role: 'CASHIER',
  permissions: permissions,
);

Future<void> _pump(WidgetTester tester, Widget home, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(theme: AppTheme.dark(), home: home));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Success result cards auto-close after 1.6 s; give the fake async clock
/// that time before asserting the underlying screen.
Future<void> _closeResult(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 2));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('completed list shows the Done chip and hides money', (
    tester,
  ) async {
    final repo = _FakeRepo(items: [_item(taken: 5)]);
    await _pump(
      tester,
      PicklistDetailScreen(
        repository: repo,
        picklist: _picklist(status: Picklist.statusCompleted),
      ),
      const Size(390, 844),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Done'), findsOneWidget);
    expect(find.text('Items given'), findsOneWidget);
    expect(find.text('1 of 1'), findsOneWidget);
    // Phone rows carry the same quantities without prices.
    expect(find.textContaining('5 of 5 Karton given'), findsOneWidget);
    expect(find.textContaining('Br'), findsNothing);

    expect(tester.takeException(), isNull);
  });

  testWidgets('Give opens the quantity sheet at zero and saves the pick', (
    tester,
  ) async {
    final repo = _FakeRepo(items: [_item()]);
    await _pump(
      tester,
      PicklistDetailScreen(repository: repo, picklist: _picklist()),
      const Size(1280, 800),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('5 Karton'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);
    expect(find.textContaining('Br'), findsNothing);

    // The row's green Give button opens the sheet, which starts at 0.
    await tester.tap(find.byKey(const ValueKey('give_i1')));
    await tester.pumpAndSettle();
    expect(find.text('Give Sugar'), findsOneWidget);
    expect(find.text('Up to 5 Karton'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('take_qty_field')), '5');
    await tester.pump();
    await tester.tap(find.byKey(const Key('take_confirm')));
    await tester.pumpAndSettle();
    await _closeResult(tester);

    expect(repo.quantityUpdates, 1);
    expect(repo.lastQuantityUpdate!.single.takenQty, 5);
    expect(find.text('Done'), findsOneWidget);
    expect(find.text('Done ✓'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('warehouse queue is the To give list', (tester) async {
    final repo = _FakeRepo(
      picklists: [_picklist(id: 'p1', customer: 'Open Order')],
      items: [_item()],
    );
    await _pump(
      tester,
      WarehouseScreen(
        repository: repo,
        currentUser: _staff([FeatureDef.warehouse]),
      ),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();

    // Manual creation is gone: no + button, no mode switch — just the queue.
    expect(find.text('Orders'), findsOneWidget); // Round 5: E1
    expect(find.text('Faktur'), findsOneWidget); // Round 5: E1
    expect(find.text('Open Order'), findsOneWidget);
    expect(find.textContaining('Sugar'), findsOneWidget);
    expect(find.textContaining('5 Karton'), findsOneWidget);
    expect(find.text('1 item left'), findsOneWidget); // Round 5: A11
    expect(find.byIcon(CupertinoIcons.plus), findsNothing);
    expect(find.text('New List'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('picklist item load failures are visible, not shown as empty', (
    tester,
  ) async {
    final repo = _FakeRepo(
      picklists: [_picklist(id: 'p1', customer: 'Open Order')],
    )..failGetItems = true;
    await _pump(
      tester,
      WarehouseScreen(
        repository: repo,
        currentUser: _staff([FeatureDef.warehouseFill]),
      ),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Could not load picklist items.'),
      findsOneWidget,
    );
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text('Open Order'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('fill worker sees the queue only; cards stay quantities-only', (
    tester,
  ) async {
    final repo = _FakeRepo(
      picklists: [
        _picklist(id: 'p1', customer: 'Open Order'),
        _picklist(
          id: 'p2',
          customer: 'Finished Order',
          status: Picklist.statusCompleted,
        ),
      ],
      items: [_item(id: 'i1', product: 'Sugar')],
    );
    await _pump(
      tester,
      WarehouseScreen(
        repository: repo,
        currentUser: _staff([FeatureDef.warehouseFill]),
      ),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();

    expect(find.text('Orders'), findsOneWidget); // Round 5: E1
    expect(find.text('Open Order'), findsOneWidget);
    expect(find.textContaining('Sugar'), findsOneWidget);
    expect(find.text('Finished Order'), findsNothing);
    expect(find.textContaining('Br'), findsNothing);
    // History lives in the app-bar overflow menu now.
    expect(find.text('Warehouse history'), findsNothing);
    await tester.tap(find.byTooltip('Warehouse options'));
    await tester.pumpAndSettle();
    expect(find.text('Warehouse history'), findsOneWidget); // Round 6: D2
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail carries no money; history keeps the list total', (
    tester,
  ) async {
    final repo = _FakeRepo(
      picklists: [_picklist(id: 'p1', customer: 'Aymen')],
      items: [_item(taken: 5)],
    );
    await _pump(
      tester,
      WarehouseScreen(
        repository: repo,
        currentUser: _staff([FeatureDef.warehouseFill]),
      ),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();

    // Open the queue card: the detail is quantities-only, never money.
    await tester.tap(find.text('Aymen'));
    await tester.pumpAndSettle();
    expect(find.text('Total'), findsNothing);
    expect(find.textContaining('Br'), findsNothing);
    expect(find.textContaining('5 of 5 Karton given'), findsOneWidget);

    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();

    // History is opened with money on for a fill-only worker too.
    await tester.tap(find.byTooltip('Warehouse options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Warehouse history')); // Round 6: D2
    await tester.pumpAndSettle();
      await tester.tap(find.text('This month')); // Round 5: G0
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last month'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('6 Nov').first); // Round 5: G0
    await tester.pumpAndSettle();
    expect(find.textContaining('227.50'), findsWidgets);
    await tester.tap(find.text('Aymen'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Br'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('owner sees the same To give queue', (tester) async {
    final repo = _FakeRepo(
      picklists: [_picklist(id: 'p1', customer: 'Open Order')],
      items: [_item()],
    );
    await _pump(
      tester,
      WarehouseScreen(repository: repo, currentUser: _user()),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();

    expect(find.text('Orders'), findsOneWidget); // Round 5: E1
    expect(find.text('Open Order'), findsOneWidget);
    expect(find.byIcon(CupertinoIcons.plus), findsNothing);
    expect(find.text('New List'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('history drills day -> customer -> what was asked', (
    tester,
  ) async {
    final repo = _FakeRepo(
      picklists: [
        _picklist(id: 'p1', customer: 'Aymen'),
        _picklist(id: 'p2', customer: 'Semir'),
        _picklist(
          id: 'p3',
          customer: 'Qoder',
          status: Picklist.statusCompleted,
          created: DateTime(2026, 11, 5),
        ),
      ],
      items: [
        _item(id: 'i1', product: 'Chew', requested: 50, taken: 50),
        _item(id: 'i2', product: 'Flour', requested: 30, taken: 10),
      ],
    );
    await _pump(
      tester,
      WarehouseHistoryScreen(repository: repo),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();
      await tester.tap(find.text('This month')); // Round 5: G0
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last month'));
      await tester.pumpAndSettle();

    // Day headers group the cards; tapping a customer card opens the list.
      expect(find.textContaining('6 Nov'), findsOneWidget); // Round 5: G0
      expect(find.textContaining('5 Nov'), findsOneWidget);
      await tester.tap(find.textContaining('6 Nov')); // Round 5: G0
      await tester.pumpAndSettle();
    expect(find.text('Aymen'), findsOneWidget);
    expect(find.text('Semir'), findsOneWidget);

    await tester.tap(find.text('Aymen'));
    await tester.pumpAndSettle();
    // The read-only detail shows Ordered | Given | Left without prices.
    expect(find.textContaining('Chew'), findsOneWidget);
    expect(find.textContaining('50 Karton'), findsOneWidget);
    expect(find.textContaining('Flour'), findsOneWidget);
    expect(find.textContaining('30 Karton'), findsOneWidget);
    expect(find.textContaining('Br'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('history with money shows the list total on the cards', (
    tester,
  ) async {
    final repo = _FakeRepo(
      picklists: [_picklist(id: 'p1', customer: 'Aymen')],
      items: [
        _item(id: 'i1', product: 'Chew', requested: 50, taken: 50),
        _item(id: 'i2', product: 'Flour', requested: 30, taken: 10),
      ],
    );
    await _pump(
      tester,
      WarehouseHistoryScreen(repository: repo, showMoney: true),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();
      await tester.tap(find.text('This month')); // Round 5: G0
      await tester.pumpAndSettle();
      await tester.tap(find.text('Last month'));
      await tester.pumpAndSettle();

    // The customer card carries the list total.
      expect(find.textContaining('6 Nov'), findsOneWidget); // Round 5: G0
    // The source totals requested lines: 45.50 × (50 + 30).
      expect(find.textContaining('3,640 Br'), findsWidgets); // Round 5: G0
      await tester.tap(find.textContaining('6 Nov')); // Round 5: G0
      await tester.pumpAndSettle();

    await tester.tap(find.text('Aymen'));
    await tester.pumpAndSettle();
    // The detail stays quantities-only even when history has money on.
    expect(find.text('3,640 Br'), findsNothing);
    expect(find.textContaining('Br'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('per-item menu edits a line and saves it', (tester) async {
    final repo = _FakeRepo(items: [_item()]);
    await _pump(
      tester,
      PicklistDetailScreen(repository: repo, picklist: _picklist()),
      const Size(1280, 800),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Row options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit entry'));
    await tester.pumpAndSettle();

    expect(find.text('Edit entry'), findsWidgets);
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'Salt');
    await tester.enterText(fields.at(1), '3');
    await tester.enterText(fields.at(2), '10.00');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    await _closeResult(tester);

    expect(repo.updatedItem, isNotNull);
    expect(repo.updatedItem!.productName, 'Salt');
    expect(repo.updatedItem!.requestedQty, 3);
    expect(repo.updatedItem!.unitPriceMinorUnits, 1000);
    expect(repo.updatedItem!.lineTotalMinorUnits, 3000);
    expect(find.text('Salt'), findsOneWidget);
    expect(find.text('3 Karton'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('per-item menu deletes one line only', (tester) async {
    final repo = _FakeRepo(
      items: [
        _item(id: 'i1', product: 'Sugar'),
        _item(id: 'i2', product: 'Flour'),
      ],
    );
    await _pump(
      tester,
      PicklistDetailScreen(repository: repo, picklist: _picklist()),
      const Size(1280, 800),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Row options').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete entry'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete entry').last);
    await tester.pumpAndSettle();
    await _closeResult(tester);

    expect(repo.deletedItemId, 'i1');
    expect(find.text('Sugar'), findsNothing);
    expect(find.text('Flour'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail menu deletes the whole list', (tester) async {
    final repo = _FakeRepo(
      picklists: [_picklist(id: 'p1', customer: 'Open Order')],
      items: [_item()],
    );
    await _pump(
      tester,
      WarehouseScreen(repository: repo, currentUser: _user()),
      const Size(390, 844),
    );
    await tester.pumpAndSettle();

    // The To give card opens the detail; Delete list lives on its ⋮.
    await tester.tap(find.text('Open Order'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('List options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete list').last);
    await tester.pumpAndSettle();
    await _closeResult(tester);

    expect(repo.deletedPicklistId, 'p1');
    expect(tester.takeException(), isNull);
  });
}
