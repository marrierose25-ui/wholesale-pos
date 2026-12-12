import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:wholesale_pos_app/main.dart';

/// UI-03: a licence check that throws used to leave a permanent spinner.
void main() {
  testWidgets('a failing licence check shows Retry, not a spinner', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final db = await LocalDatabase.openInMemory();
      // A closed database makes every settings read throw, standing in for a
      // corrupt or locked file at startup.
      await db.close();
      await tester.pumpWidget(
        MaterialApp(
          home: LicenseWrapper(
            db: db,
            productRepository: SqfliteProductRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            userRepository: SqfliteUserRepository(db),
            shiftRepository: SqfliteShiftRepository(db),
            financeRepository: SqfliteFinanceRepository(db),
            deviceId: 'device-1',
            isDarkMode: false,
            onToggleTheme: () {},
          ),
        ),
      );
      for (var i = 0; i < 200; i++) {
        if (find.text('Retry').evaluate().isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(
        find.text("Could not check this device's licence."),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  });
}
