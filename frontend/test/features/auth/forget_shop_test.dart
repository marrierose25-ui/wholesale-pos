import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/features/auth/login_screen.dart';

/// Owner decision 2026-12-13: the web build keeps remembering the shop code,
/// with a "Forget this shop" button on the login screen for shared computers.
void main() {
  late Database db;
  late UserRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteUserRepository(db);
  });

  tearDown(() => db.close());

  Future<void> pumpLogin(
    WidgetTester tester, {
    Future<void> Function()? onForgetShop,
  }) async {
    await tester.runAsync(() async {
      await repository.createFirstOwner('0911111111', 'long-strong-password');
      await tester.pumpWidget(
        MaterialApp(
          home: LoginScreen(
            userRepository: repository,
            onLoginSuccess: (_) {},
            onForgetShop: onForgetShop,
          ),
        ),
      );
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 20));
        if (find.text('Sign In').evaluate().isNotEmpty) break;
      }
    });
  }

  testWidgets('native login has no Forget this shop button', (tester) async {
    await pumpLogin(tester);
    expect(find.text('Sign In'), findsOneWidget);
    expect(find.text('Forget this shop'), findsNothing);
  });

  testWidgets('Forget this shop asks first, then forgets', (tester) async {
    var forgotten = 0;
    await pumpLogin(tester, onForgetShop: () async => forgotten++);

    await tester.ensureVisible(find.text('Forget this shop'));
    await tester.tap(find.text('Forget this shop'));
    await tester.pumpAndSettle();
    expect(find.text('Forget this shop?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(forgotten, 0);

    await tester.tap(find.text('Forget this shop'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Forget'));
    await tester.pumpAndSettle();
    expect(forgotten, 1);
  });
}
