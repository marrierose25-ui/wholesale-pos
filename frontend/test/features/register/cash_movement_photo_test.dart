import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/history/history.dart';
import 'package:wholesale_pos_app/core/theme/ui_kit/ui_kit.dart';
import 'package:wholesale_pos_app/features/register/register_kit.dart';

// Optional proof photos on register cash movements (mainly debits: "upload
// proof the cash left the drawer"). Covers the storage round-trip through the
// repository and the history card / preview UI: a Photo chip only on
// movements that carry a proof, and a Photo tab in the preview.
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
    final stamp = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'u-owner',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'y',
      'role': 'OWNER',
      'created_at': stamp,
    });
    await db.insert('shifts', {
      'id': 'shift-1',
      'cashier_id': 'u-owner',
      'opening_cash_minor_units': 0,
      'status': 'OPEN',
      'opened_at': stamp,
    });
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'a movement stores its optional proof photo and reads it back',
    () async {
      final shift = await SqfliteShiftRepository(db).ensureActiveShift('u-owner');
      await SqfliteShiftRepository(db).addCashMovement(
        shift.id, 'DEPOSIT', 20000, 'Cash in', userId: 'u-owner',
      );
      await SqfliteShiftRepository(db).addCashMovement(
        shift.id,
        'WITHDRAWAL',
        20000,
        'Bank drop',
        userId: 'u-owner',
        photo: base64Encode(utf8.encode('proof-bytes')),
      );
      // A movement without a photo stays null — the column is optional.
      await SqfliteShiftRepository(db).addCashMovement(
        shift.id,
        'DEPOSIT',
        5000,
        'Float top-up',
        userId: 'u-owner',
      );

      final movements = await SqfliteShiftRepository(db).getCashMovements();
      final byReason = {for (final m in movements) m.reason: m};
      expect(
        byReason['Bank drop']!.photo,
        base64Encode(utf8.encode('proof-bytes')),
      );
      expect(byReason['Float top-up']!.photo, isNull);

      // The model round-trips the field through its map form too.
      final row = (await db.query(
        'cash_movements',
        where: 'id = ?',
        whereArgs: [movements.first.id],
      )).first;
      expect(CashMovement.fromMap(row).photo, movements.first.photo);
    },
  );

  // A valid 1x1 PNG. The card chip is driven purely by the photo being
  // non-null and never decodes; only the preview decodes it.
  const photoBase64 =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8'
      'BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';

  CashMovement mv({
    required String id,
    required String type,
    required int amount,
    required String reason,
    String? photo,
  }) => CashMovement(
    id: id,
    shiftId: 'shift-1',
    type: type,
    amountMinorUnits: amount,
    reason: reason,
    createdAt: DateTime(2026, 8, 8, 10),
    photo: photo,
  );

  Widget cardHost(CashMovement movement) => MaterialApp(
    home: Scaffold(
      body: HistoryCard(
        entry: CashMovementHistorySource.entryFor(movement),
      ),
    ),
  );

  testWidgets('a Photo chip shows only on movements with a proof', (
    tester,
  ) async {
    await tester.pumpWidget(
      cardHost(
        mv(
          id: 'm1',
          type: 'WITHDRAWAL',
          amount: 20000,
          reason: 'Bank drop',
          photo: photoBase64,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Bank drop'), findsOneWidget);
    expect(find.text('Photo'), findsOneWidget);

    await tester.pumpWidget(
      cardHost(
        mv(
          id: 'm2',
          type: 'DEPOSIT',
          amount: 5000,
          reason: 'Float top-up',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Float top-up'), findsOneWidget);
    expect(find.text('Photo'), findsNothing);

    expect(tester.takeException(), isNull);
  });

  testWidgets('a proof chip lays out at phone width without overflowing', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      cardHost(
        mv(
          id: 'm1',
          type: 'WITHDRAWAL',
          amount: 20000,
          reason: 'Long withdrawal reason that must ellipsize on a narrow phone screen',
          photo: photoBase64,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Photo'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets('a proof movement preview offers its photo tab', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CashMovementPreviewScreen(
          movement: mv(
            id: 'm1',
            type: 'WITHDRAWAL',
            amount: 20000,
            reason: 'Bank drop',
            photo: photoBase64,
          ),
          shifts: SqfliteShiftRepository(db),
          currentUser: owner,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Bank drop'), findsOneWidget);
    await tester.tap(
      find.descendant(
        of: find.byType(AppSegmented),
        matching: find.text('Photo'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);

    expect(tester.takeException(), isNull);
  });
}
