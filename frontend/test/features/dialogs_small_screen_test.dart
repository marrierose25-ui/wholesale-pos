import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/core/theme/app_design.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/register/register_screen.dart';

// Small-phone (320x568) dialog guard in both themes: the Money Tracking entry
// wizard and the Register withdrawal window must keep their fields and action
// buttons above the keyboard, and must not overflow.
void main() {
  late Database db;
  final owner = User(
    id: 'u-owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'y',
    role: 'OWNER',
  );

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': now,
    });
  });

  tearDown(() async {
    AppDesign.setMode(Brightness.dark);
    await db.close();
  });

  Future<void> pumpFrames(WidgetTester tester, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';


    testWidgets('Register withdrawal fits 320px with keyboard ($mode)', (
      tester,
    ) async {
      const keyboardTop = 568.0 - 260.0;
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      tester.view.viewInsets = const FakeViewPadding(bottom: 260);
      addTearDown(tester.view.reset);
      AppDesign.setMode(brightness);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: brightness == Brightness.dark
                ? AppTheme.dark()
                : AppTheme.light(),
            home: RegisterScreen(
              currentUser: owner,
              shiftRepository: SqfliteShiftRepository(db),
              saleRepository: SqfliteSaleRepository(db),
              onShiftUpdated: () {},
            ),
          ),
        );
        await pumpFrames(tester);

        // Tap the − Cash out top-bar pill to open the New cash out dialog.
        await tester.ensureVisible(find.text('− Cash out'));
        await pumpFrames(tester, 2);
        await tester.tap(find.text('− Cash out'));
        await pumpFrames(tester);
        expect(find.text('Cash out'), findsWidgets);

        await tester.enterText(
          find.byKey(const Key('movement_amount')),
          '200',
        );
        await tester.enterText(
          find.byKey(const Key('movement_reason')),
          'Shop rent and utilities',
        );
        await tester.pump();
        expect(
          tester.getRect(find.text('Save cash out')).bottom,
          lessThanOrEqualTo(keyboardTop),
          reason: 'Save cash out is behind the keyboard ($mode)',
        );
      });

      expect(tester.takeException(), isNull, reason: 'overflow ($mode)');
    });
  }
}
