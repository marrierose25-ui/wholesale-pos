import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/bulk_orders/bulk_order_editor_screen.dart';

/// Round 5 A1/A3: faktur lines carry the product's workers' price through
/// searchProducts, and a quantity above store stock disables Create.
void main() {
  late Database db;
  late SqfliteInventoryRepository inventory;
  final now = DateTime.now().toIso8601String();

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    inventory = SqfliteInventoryRepository(db);
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner-1',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'permissions': '[]',
      'created_at': now,
    });
    await db.insert('stores', {
      'id': 'store-1',
      'name': 'Store',
      'pos_direct_deduction': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('products', {
      'id': 'prod-1',
      'name': 'Sugar',
      'code': 'SG',
      'unit': 'kuntal',
      'pack_units_json': jsonEncode([
        {'unit': 'kg', 'factor_milliunits': 100000},
      ]),
      'selling_price_minor_units': 5000,
      'workers_price_minor_units': 30,
      'avg_cost_mm': 1000,
      'is_active': 1,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('store_inventory', {
      'id': 'stock-1',
      'store_id': 'store-1',
      'product_id': 'prod-1',
      'on_hand_milliunits': 500000,
      'created_at': now,
      'updated_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  test('searchProducts returns workers price and faktur line uses it', () async {
    final matches = await inventory.searchProducts(
      storeId: 'store-1',
      query: 'sug',
    );
    expect(matches, hasLength(1));
    final product = matches.first.product;
    expect(product.workersPriceMinorUnits, 30);
    expect(product.workersPriceForUnitIndex(0), 30);

    final line = BulkOrderLine(
      id: 'line-1',
      orderId: 'bo-1',
      lineNo: 1,
      productId: product.id,
      productNameSnapshot: product.name,
      quantityMilliunits: 50000,
      cancelledMilliunits: 0,
      listPriceMinorUnits: product.priceForUnitIndex(0),
      unitPriceMinorUnits: product.priceForUnitIndex(0),
      workersPriceMinorUnits: product.workersPriceForUnitIndex(0),
      unitLabel: product.unitLabelAt(0),
      unitFactorMilliunits: product.unitFactorMilliunitsAt(0),
      createdAt: now.isEmpty ? DateTime.now() : DateTime.parse(now),
      updatedAt: now.isEmpty ? DateTime.now() : DateTime.parse(now),
    );
    expect(BulkOrderMath.lineWorkersTotal(line), 1500);
  });

  testWidgets('qty above stock disables Create and shows the red caption', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final owner = User(
      id: 'owner-1',
      username: 'owner',
      passwordHash: 'x',
      salt: 'x',
      role: 'OWNER',
      permissions: const [],
    );
    await tester.runAsync(() async {
      Future<void> frames([int n = 10]) async {
        for (var i = 0; i < n; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump(const Duration(milliseconds: 30));
        }
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: BulkOrderEditorScreen(
              repository: SqfliteBulkOrderRepository(db),
              creditRepository: SqfliteCreditRepository(db),
              posInventory: inventory,
              currentUser: owner,
              customer: PosCustomer(
                id: 'c-1',
                name: 'Almaz',
                createdAt: DateTime.parse(now),
              ),
            ),
          ),
        ),
      );
      await frames(20);
      // Pick the store.
      await tester.tap(find.byKey(const Key('bulk_store_select')));
      await frames();
      await tester.tap(find.text('Store').last);
      await frames();
      // Search and pick Sugar.
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('bulk_search_store-1')),
          matching: find.byType(TextField),
        ),
        'Sugar',
      );
      await frames(12);
      await tester.tap(find.text('Sugar').last);
      await frames();
      await tester.tap(find.text('Pick unit'));
      await frames();
      await tester.tap(find.text('kuntal').last);
      await frames();
      BusyButton saveButton() =>
          tester.widget<BusyButton>(find.byKey(const Key('bulk_save')));
      // Empty qty (hint 0): not ready.
      expect(saveButton().onPressed, isNull);
      // 6 kuntal is more than the 5 in stock.
      await tester.enterText(find.byKey(const ValueKey('bulk_qty_0')), '6');
      await tester.pump();
      expect(saveButton().onPressed, isNull);
      expect(find.textContaining('Only '), findsWidgets);
      // 2 kuntal fits.
      await tester.enterText(find.byKey(const ValueKey('bulk_qty_0')), '2');
      await tester.pump();
      expect(saveButton().onPressed, isNotNull);
    });
  });
}
