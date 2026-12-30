import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/warehouse/picklist_detail_screen.dart';

/// A list that asks for 1.5 kg and has 0.5 kg given shows 1.5, 0.5 and 1 on a
/// computer and on a phone — never 1500 and never 1.500.

class _FakePicklistRepo implements PicklistRepository {
  _FakePicklistRepo(this.items);

  List<PicklistItem> items;

  @override
  Future<List<PicklistCustomer>> getCustomers() async => const [];

  @override
  Future<List<PicklistItem>> getItems(String picklistId) async => items;

  @override
  Future<List<Picklist>> getPicklists({String? status}) async => const [];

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
  }) async {}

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
  }) async {}
}

Picklist _picklist() => Picklist(
  id: 'p1',
  customerName: 'Aymen',
  status: Picklist.statusPartial,
  createdBy: 'u1',
  createdAt: DateTime(2026, 11, 6),
  updatedAt: DateTime(2026, 11, 6),
);

PicklistItem _item() => PicklistItem(
  id: 'i1',
  picklistId: 'p1',
  productName: 'Rice',
  requestedQty: 1500,
  takenQty: 500,
  qtyScale: 1000,
  unit: 'kg',
  updatedAt: DateTime(2026, 11, 6),
);

Future<void> _pump(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.dark(),
      home: PicklistDetailScreen(
        repository: _FakePicklistRepo([_item()]),
        picklist: _picklist(),
      ),
    ),
  );
  await tester.pump();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('1.5 kg with 0.5 given reads 1.5, 0.5 and 1 on a wide screen', (
    tester,
  ) async {
    await _pump(tester, const Size(1280, 800));

    expect(find.text('1.5 kg'), findsOneWidget);
    expect(find.text('0.5'), findsOneWidget);
    expect(find.text('1'), findsWidgets);
    expect(find.text('1 left'), findsOneWidget);
    expect(find.textContaining('1500'), findsNothing);
    expect(find.textContaining('1.500'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('1.5 kg with 0.5 given reads 0.5 of 1.5 kg given, 1 left on a phone', (
    tester,
  ) async {
    await _pump(tester, const Size(440, 900));

    expect(find.text('0.5 of 1.5 kg given · 1 left'), findsOneWidget);
    expect(find.textContaining('1500'), findsNothing);
    expect(find.textContaining('1.500'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
