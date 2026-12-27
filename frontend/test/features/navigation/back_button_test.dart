import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/sales/sales_screen.dart';

import '../../helpers/sale_fixtures.dart';

// Nav-tab screens hide the back button (showBack: false), while pushed
// screens show AppTopBar's RoundIconButton back and pop cleanly on system back
// without recording anything.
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

      // The POS tab has no back button.
      expect(find.text('New sale'), findsOneWidget);
      final tabBar = tester.widget<AppTopBar>(find.byType(AppTopBar));
      expect(tabBar.showBack, isFalse);

      // A swap opens as its own page: it shows the back button.
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => SalesScreen(
            saleRepository: SqfliteSaleRepository(db),
            shiftRepository: SqfliteShiftRepository(db),
            inventoryRepository: inventory,
            creditRepository: SqfliteCreditRepository(db),
            deviceId: 'test-device',
            currentUser: owner,
            swap: SaleSwapRequest(
              saleId: 'waiting',
              cancelMilliunits: const {},
              refundMinor: 0,
              customerId: 'c-1',
              customerName: 'Selam',
              pickups: SqflitePickupRepository(db),
            ),
          ),
        ),
      );
      await pumpFrames();
      final pushedBar = tester.widget<AppTopBar>(find.byType(AppTopBar).last);
      expect(pushedBar.showBack, isTrue);

      // Platform back pops the pushed route without recording any sale.
      await navigator.maybePop();
      await tester.pumpAndSettle();
      await pumpFrames(4);

      expect(find.text('New sale'), findsOneWidget);
      expect(await db.query('sales'), isEmpty);
      expect(await db.query('sale_items'), isEmpty);
    });
  });
}
