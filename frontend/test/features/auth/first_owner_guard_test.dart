import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:wholesale_pos_app/features/auth/login_screen.dart';

/// WEB-02: a licensed till whose first download failed must not offer
/// "create the first owner" — it may belong to an existing shop.
void main() {
  late Database db;
  late UserRepository repository;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    repository = SqfliteUserRepository(db);
  });

  tearDown(() => db.close());

  Future<void> waitFor(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 400 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      await tester.pump(const Duration(milliseconds: 25));
    }
  }

  testWidgets('a failed first download blocks owner setup, Retry recovers', (
    tester,
  ) async {
    var online = false;
    var attempts = 0;
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: LoginScreen(
            userRepository: repository,
            onLoginSuccess: (_) {},
            confirmCloudChecked: () async {
              attempts++;
              if (!online) return false;
              // The shop's owner arrives with the download.
              await repository.createFirstOwner(
                '0911111111',
                'long-strong-password',
              );
              return true;
            },
          ),
        ),
      );
      await waitFor(
        tester,
        () => find
            .textContaining('Connect to the internet')
            .evaluate()
            .isNotEmpty,
      );
      expect(find.text('Create Account'), findsNothing);
      expect(
        find.text('Connect to the internet to finish setting up this till.'),
        findsOneWidget,
      );

      online = true;
      await tester.tap(find.text('Retry'));
      await waitFor(tester, () => find.text('Sign In').evaluate().isNotEmpty);
      expect(find.text('Sign In'), findsOneWidget);
      expect(find.text('Create Account'), findsNothing);
    });
    expect(attempts, 2);
  });

  testWidgets('a reachable cloud with no accounts still offers setup', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: LoginScreen(
            userRepository: repository,
            onLoginSuccess: (_) {},
            confirmCloudChecked: () async => true,
          ),
        ),
      );
      await waitFor(
        tester,
        () => find.text('Create Account').evaluate().isNotEmpty,
      );
      expect(find.text('Create Account'), findsOneWidget);
    });
  });
}
