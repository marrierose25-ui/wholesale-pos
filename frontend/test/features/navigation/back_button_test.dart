import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';
import 'package:wholesale_pos_app/features/warehouse/create_picklist_screen.dart';

import '../../helpers/sale_fixtures.dart';

// The system back button is a second navigation path that no widget test was
// exercising: every guard lived on an AppBar button, and back bypassed it.
// These tests drive the platform's popRoute directly.
void main() {
  late Database db;
  late User owner;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('devices', {
      'id': 'test-device',
      'name': 'Till',
      'platform': 'Windows',
    });
    owner = User(
      id: 'u-1',
      username: 'owner',
      passwordHash: 'x',
      salt: 'y',
      role: 'OWNER',
    );
  });

  tearDown(() async {
    await db.close();
  });

  testWidgets('system back leaves the sale form without recording anything', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Future<void> pumpFrames([int n = 10]) async {
      for (var i = 0; i < n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    final inventory = FakePosInventoryRepository()
      ..stores = [PosSellableStore(id: 's-1', name: 'Main Store')];

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Scaffold(
            body: SalesScreen(
              saleRepository: SqfliteSaleRepository(db),
              shiftRepository: SqfliteShiftRepository(db),
              inventoryRepository: inventory,
              creditRepository: SqfliteCreditRepository(db),
              deviceId: 'test-device',
              currentUser: owner,
              onSaleCompleted: () {},
            ),
          ),
        ),
      );
      await pumpFrames();

      await tester.tap(find.byIcon(CupertinoIcons.plus));
      await pumpFrames();
      expect(find.text('New Sale'), findsOneWidget);

      // Half-fill the form: pick the store and type a quantity.
      await tester.tap(find.byIcon(CupertinoIcons.house).first);
      await pumpFrames(10);
      await tester.tap(find.text('Main Store').last);
      await pumpFrames(5);
      await tester.enterText(
        find.widgetWithText(TextField, '0.0').first,
        '5',
      );
      await tester.pump();

      // The checkout is a full route now, so the platform back button pops it
      // like any other screen — and nothing may be recorded on the way out.
      await Navigator.of(
        tester.element(find.text('New Sale')),
      ).maybePop();
      await tester.pumpAndSettle();
      await pumpFrames(4);

      expect(find.text('New Sale'), findsNothing);
      expect(find.text('Point of Sale'), findsOneWidget);
      expect(await db.query('sales'), isEmpty);
      expect(await db.query('sale_items'), isEmpty);
    });
  });

  testWidgets('system back on step 2 returns to step 1, not out of the flow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Future<void> pumpFrames([int n = 8]) async {
      for (var i = 0; i < n; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        await tester.pump(const Duration(milliseconds: 40));
      }
    }

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark(),
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => CreatePicklistScreen(
                        repository: SqflitePicklistRepository(db),
                        currentUser: owner,
                      ),
                    ),
                  ),
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );
      await pumpFrames(3);

      await tester.tap(find.text('open'));
      await pumpFrames();
      expect(find.text('Step 1 of 2'), findsOneWidget);

      // Step 1 -> step 2.
      await tester.enterText(find.byType(TextField).first, 'Abebe Kebede');
      await tester.pump();
      await tester.tap(find.text('Next'));
      await pumpFrames();
      expect(find.text('Step 2 of 2'), findsOneWidget);

      await tester.state<NavigatorState>(find.byType(Navigator).first).maybePop();
      await pumpFrames(12);

      expect(
        find.text('Step 1 of 2'),
        findsOneWidget,
        reason: 'back on step 2 must return to the customer step',
      );
      expect(find.text('New List'), findsOneWidget);
    });
  });
}
