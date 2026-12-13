import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';
import 'package:wholesale_pos_app/features/settings/settings_screen.dart';

class _CountingBackend implements SyncBackend {
  int pushes = 0;
  int pulls = 0;

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async {
    pushes++;
    return SyncPushOutcome(acked: entries.map((e) => e.id).toSet());
  }

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    pulls++;
    return const SyncPullResult.empty();
  }
}

class _FakeSession implements SessionStore {
  bool cleared = false;

  @override
  Future<void> clear() async => cleared = true;

  @override
  Future<SessionData?> load() async => null;

  @override
  Future<void> save(SessionData session) async {}
}

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    await db.insert('sync_outbox', {
      'id': 'e1',
      'entity_type': SyncEntities.sale,
      'entity_id': 'sale-1',
      'operation': SyncOperations.upsert,
      'payload': jsonEncode({
        'sale': {'id': 'sale-1'},
      }),
      'created_at': DateTime.utc(2026).toIso8601String(),
      'synced_at': null,
    });
  });

  tearDown(() => db.close());

  test('a halted sync service never pushes again (UI-04)', () async {
    final backend = _CountingBackend();
    final service = SyncService(SqfliteSyncOutboxRepository(db), backend)
      ..halt();

    await service.syncNow(forcePull: true);

    expect(service.isHalted, isTrue);
    expect(backend.pushes, 0);
    expect(backend.pulls, 0);
  });

  testWidgets(
    'after restore: sync halts, session clears, blocker cannot be closed '
    '(UI-04)',
    (tester) async {
      final backend = _CountingBackend();
      final service = SyncService(SqfliteSyncOutboxRepository(db), backend);
      final session = _FakeSession();
      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          home: const Scaffold(body: Text('Settings')),
        ),
      );

      await tester.runAsync(
        () => lockAppAfterRestore(
          navigator: navKey.currentState!,
          session: session,
          syncService: service,
        ),
      );
      await tester.pumpAndSettle();

      expect(service.isHalted, isTrue);
      expect(session.cleared, isTrue);
      expect(
        find.text('Restore complete. Close and reopen the app.'),
        findsOneWidget,
      );
      expect(find.text('Settings'), findsNothing);

      // Back does not leave the blocker.
      await navKey.currentState!.maybePop();
      await tester.pumpAndSettle();
      expect(
        find.text('Restore complete. Close and reopen the app.'),
        findsOneWidget,
      );
    },
  );
}
