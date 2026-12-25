import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/inventory/item_detail_screen.dart';

import '../../helpers/sale_fixtures.dart';

void main() {
  late Database db;
  final now = DateTime.now();
  final noon = DateTime(now.year, now.month, now.day, 12);

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await seedSellableStock(db, storeId: 'store', productId: 'p'); // 100 piece
  });
  tearDown(() async => db.close());

  Future<void> move(String id, String kind, int qty, DateTime at) =>
      db.insert('stock_movements', {
        'id': id,
        'kind': kind,
        'store_id': 'store',
        'product_id': 'p',
        'quantity_milliunits': qty * 1000,
        'occurred_at': at.toIso8601String(),
        'created_at': at.toIso8601String(),
      });

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> openHistory(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1300, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final product = (await SqfliteProductRepository(db).getById('p'))!;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: ItemDetailScreen(
          product: product,
          repository: SqfliteInventoryRepository(db),
          stockOperationsRepository: SqfliteStockOperationsRepository(db),
          currentUser: User(
            id: 'owner',
            username: 'owner',
            passwordHash: 'x',
            salt: 'x',
            role: 'OWNER',
          ),
        ),
      ),
    );
    await frames(tester);
    await tester.tap(find.text('Sold items'));
    await frames(tester);
  }

  testWidgets('Before and After stay right when a filter hides newer rows', (
    tester,
  ) async {
    await tester.runAsync(() async {
      // 80 -> purchase 30 -> 110 -> adjustment 10 -> 100 on hand now.
      final day = noon.subtract(const Duration(days: 1));
      await move('buy', 'PURCHASE_RECEIPT', 30, day);
      await move('out', 'ADJUSTMENT_OUT', 10, noon);
      await openHistory(tester);
      // Round 6: the ledger is one table.
      expect(find.byType(LinesTable), findsOneWidget);
      expect(find.text('−10 piece'), findsOneWidget);
      expect(find.text('110 piece'), findsNWidgets(2)); // Round 6: adjacent balances
      expect(find.text('100 piece'), findsOneWidget); // after

      await tester.tap(find.text('All').first);
      await frames(tester);
      await tester.tap(find.text('Purchases').last);
      await frames(tester);
      expect(find.byType(LinesTable), findsOneWidget);
      expect(find.text('80 piece'), findsOneWidget); // before
      expect(find.text('+30 piece'), findsOneWidget);
      expect(find.text('110 piece'), findsOneWidget); // after
    });
  });

  testWidgets('Round 6 sold items fit a phone', (tester) async {
    await tester.runAsync(() async {
      await move('buy', 'PURCHASE_RECEIPT', 30, noon);
      await openHistory(tester);
      tester.view.physicalSize = const Size(400, 844);
      await frames(tester);
      expect(find.textContaining('+30 piece'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('a day shows only once all its rows are loaded', (tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 90; i++) {
        await move('t$i', 'PURCHASE_RECEIPT', 1, noon);
      }
      for (var i = 0; i < 30; i++) {
        await move(
          'y$i',
          'PURCHASE_RECEIPT',
          1,
          noon.subtract(const Duration(days: 1)),
        );
      }
      await openHistory(tester);
      expect(find.text('+1 piece'), findsNWidgets(90));
      expect(find.byType(LinesTable), findsOneWidget);
      final older = find.text('Show older days');
      await tester.ensureVisible(older);
      await tester.tap(older, warnIfMissed: false); // scrolling may load it
      await frames(tester);
      expect(find.text('+1 piece'), findsNWidgets(120));
      expect(older, findsNothing);
    });
  });
}
