import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/theme/app_theme.dart';
import 'package:wholesale_pos_app/features/audit/audit_log_screen.dart';

void main() {
  late Database db;
  final now = DateTime.now();
  final owner = User(
    id: 'owner',
    username: 'owner',
    passwordHash: 'x',
    salt: 'x',
    role: 'OWNER',
  );

  Future<void> log(String id, String action, String details, DateTime at) =>
      db.insert('audit_logs', {
        'id': id,
        'user_id': 'owner',
        'action': action,
        'details': details,
        'created_at': at.toIso8601String(),
      });

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await db.insert('users', {
      'id': 'owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now.toIso8601String(),
    });
    await db.delete('audit_logs');
    await log('a', 'BULK_ORDER_RELEASED', 'F-00001', now);
    await log('b', 'STOCK_ADJUSTMENT', 'Sugar 5 kg', now);
    await log(
      'c',
      'CASH_MOVEMENT_ADDED',
      'Lunch',
      now.subtract(const Duration(days: 40)),
    );
  });
  tearDown(() async => db.close());

  Future<void> open(WidgetTester tester, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(),
        home: AuditLogScreen(
          saleRepository: SqfliteSaleRepository(db),
          currentUser: owner,
        ),
      ),
    );
    for (var i = 0; i < 15; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  testWidgets('cents are written as money, without internal words', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await log('d', 'CASH_MOVEMENT_ADDED', 'cash movement DEPOSIT 150000', now);
      await log('e', 'PURCHASE_EDITED', 'Purchase edited: total 1000 -> 2550', now);
      await open(tester, const Size(1200, 900));
      expect(find.textContaining('cash in 1,500 Br', findRichText: true), findsOneWidget);
      expect(find.textContaining('10 Br to 25.50 Br', findRichText: true), findsOneWidget);
      expect(find.textContaining('150000', findRichText: true), findsNothing);
    });
  });

  testWidgets('days, category pills and the full text of an entry', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await open(tester, const Size(1200, 900));
      expect(find.byType(HistoryDayCard), findsOneWidget); // this week only
      expect(find.text('2 entries'), findsOneWidget);
      expect(find.text('FAKTUR'), findsOneWidget);
      expect(find.text('BULK ORDER'), findsNothing);
      await tester.tap(find.text('Stock'));
      await tester.pump();
      expect(find.byType(HistoryCard), findsOneWidget);
      expect(find.text('Sugar 5 kg'), findsOneWidget);
      await tester.tap(find.byType(HistoryCard));
      await tester.pumpAndSettle();
      expect(find.byType(HistoryPreviewScaffold), findsOneWidget);
      expect(find.text('Sugar 5 kg'), findsOneWidget);
    });
  });

  testWidgets('phone: a day opens as its own page', (tester) async {
    await tester.runAsync(() async {
      await open(tester, const Size(390, 844));
      expect(find.byType(HistoryCard), findsNothing);
      await tester.tap(find.byType(HistoryDayCard));
      await tester.pumpAndSettle();
      expect(find.byType(HistoryCard), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    });
  });
}
