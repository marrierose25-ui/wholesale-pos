import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/register.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/features/register/register_screen.dart';

/// Two devices can each pay the same workers' balance while apart. The owner
/// is told, and can put the warning away.
void main() {
  const warning = 'The workers may have been paid twice: 100 Br';
  final owner = User(
    id: 'owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'x',
    role: 'OWNER',
  );

  Map<String, Object?> row(
    String id,
    String kind,
    int amount,
    int minute, [
    String? source,
  ]) => {
    'id': id,
    'kind': kind,
    'source_id': source ?? id,
    'amount_minor_units': amount,
    'created_by': 'owner',
    'created_at': DateTime(2026, 12, 20, 9, minute).toIso8601String(),
  };
  final earned = row('e', 'PURCHASE', 10000, 0);
  final first = row('wp:pay:a', 'PAYOUT', -10000, 10, 'a');
  final second = row('wp:pay:b', 'PAYOUT', -10000, 11, 'b');

  Future<Database> open(List<Map<String, Object?>> rows) async {
    final db = await LocalDatabase.openInMemory();
    addTearDown(db.close);
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'created_at': '2026-12-20T09:00:00',
    });
    for (final r in rows) {
      await db.insert('workers_pay_entries', r);
    }
    return db;
  }

  /// Database work needs real time; the loading spinner never settles by itself.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> show(WidgetTester tester, Database db) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        home: Scaffold(
          body: RegisterScreen(
            currentUser: owner,
            getSetting: (k) => LocalDatabase.getSetting(db, k),
            setSetting: (k, v) => LocalDatabase.setSetting(db, k, v),
            shiftRepository: SqfliteShiftRepository(db),
            saleRepository: SqfliteSaleRepository(db),
            workersPayRepository: SqfliteWorkersPayRepository(db),
            onShiftUpdated: () {},
          ),
        ),
      ),
    );
    await settle(tester);
  }

  testWidgets('warns, can be put away, and warns again for a new pair', (
    tester,
  ) async {
    late Database db;
    await tester.runAsync(() async => db = await open([earned, first, second]));
    expect(
      (await tester.runAsync(
        () => SqfliteWorkersPayRepository(db).balance(),
      ))!,
      -10000,
    );
    await show(tester, db);
    expect(find.textContaining(warning), findsOneWidget);
    expect(find.textContaining('owner · Dec 20'), findsNWidgets(2));
    await tester.tap(find.text('Put away'));
    await settle(tester);
    expect(find.textContaining(warning), findsNothing);
    // As after a restart.
    await show(tester, db);
    expect(find.textContaining(warning), findsNothing);
    await tester.runAsync(() async {
      for (final r in [
        row('f', 'PURCHASE', 20000, 20),
        row('wp:pay:c', 'PAYOUT', -10000, 30, 'c'),
        row('wp:pay:d', 'PAYOUT', -10000, 31, 'd'),
      ]) {
        await db.insert('workers_pay_entries', r);
      }
    });
    await show(tester, db);
    expect(find.textContaining(warning), findsOneWidget);
  });

  testWidgets('a voided purchase or payout does not warn', (tester) async {
    for (final rows in [
      [earned, first, row('p', 'PURCHASE_EDIT', -10000, 20)],
      [earned, first, second, row('v', 'PAYOUT_VOID', 10000, 20, 'b')],
    ]) {
      late Database db;
      await tester.runAsync(() async => db = await open(rows));
      await show(tester, db);
      expect(find.textContaining('paid twice'), findsNothing);
      await tester.runAsync(db.close);
    }
  });
}
