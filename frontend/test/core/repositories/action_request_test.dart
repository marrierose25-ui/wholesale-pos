import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;
  late SqfliteActionRequestRepository requests;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    for (final (id, role, rights) in [
      ('owner', 'OWNER', '[]'),
      ('dawit', 'CASHIER', '["history","sale_lower:ask","rights:2"]'),
      ('abel', 'CASHIER', '["history","sale_lower:no","rights:2"]'),
      ('sara', 'CASHIER', '["history","approve_requests:yes","sale_lower:yes","rights:2"]'),
      ('musa', 'CASHIER', '["inventory","approve_requests:yes","rights:2"]'),
    ]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'y',
        'role': role,
        'permissions': rights,
        'is_demo': 0,
        'created_at': '2026-12-31T08:00:00',
      });
    }
    requests = SqfliteActionRequestRepository(db);
  });
  tearDown(() => db.close());

  Future<void> ask(String userId) => requests.ask(
    action: 'sale_lower',
    targetId: 'sale-1',
    wanted: {'sale_id': 'sale-1', 'kind': 'EDIT'},
    line: 'Sale of Abebe',
    userId: userId,
  );

  Future<List<SyncOutboxEntry>> queued() async => [
    for (final e in await SqfliteSyncOutboxRepository(db).pending())
      if (e.entityType == SyncEntities.actionRequest) e,
  ];

  test('asking queues only the request, once per sale, and can be taken back',
      () async {
    await ask('dawit');
    final sent = (await queued()).single;
    expect(sent.entityType, SyncEntities.actionRequest);
    final row = sent.payload['action_request'] as Map;
    expect(row['wanted'], {'sale_id': 'sale-1', 'kind': 'EDIT'});
    expect(row['asked_by'], 'dawit');

    await expectLater(ask('dawit'), throwsA(predicate((e) => '$e'.contains('already'))));
    await expectLater(ask('abel'), throwsA(predicate((e) => '$e'.contains('may not'))));

    final mine = (await requests.list('dawit')).single;
    expect((mine.line, mine.open, mine.askedByName), ('Sale of Abebe', true, 'dawit'));
    expect(await requests.list('owner'), hasLength(1));
    expect(await requests.list('abel'), isEmpty);
    expect(await requests.list('sara'), hasLength(1));
    // May answer requests, but not this kind.
    expect(await requests.list('musa'), isEmpty);
    await expectLater(
      requests.takeBack(mine.id, 'owner'),
      throwsA(anything),
    );
    await requests.takeBack(mine.id, 'dawit');
    expect((await requests.list('dawit')).single.status, 'TAKEN_BACK');
    expect(await requests.list('owner'), isEmpty);
    await ask('dawit');
  });

  test('a yes offline is refused and changes nothing', () async {
    await ask('dawit');
    final id = (await requests.list('owner')).single.id;
    await expectLater(
      requests.decide(id, yes: true, userId: 'owner'),
      throwsA(predicate((e) => '$e'.contains('Answering needs internet'))),
    );
    expect((await requests.list('owner')).single.status, 'PENDING');
    expect(await queued(), hasLength(1));
  });

  test('the server answer arrives and the wanted change stays', () async {
    await ask('dawit');
    final row = (await db.query('action_requests')).single;
    for (final entry in await queued()) {
      await SqfliteSyncOutboxRepository(db).markSynced([entry.id]);
    }
    await SyncPullApplier(db).apply(
      SyncPullResult(
        changes: {
          'action_requests': [
            {
              'id': row['id'],
              'action': 'sale_lower',
              'target_type': 'sale',
              'target_id': 'sale-1',
              'line': 'Sale of Abebe, 10 bags to 8',
              'asked_by': 'dawit',
              'asked_at': '2026-12-31T08:00:00Z',
              'status': 'REJECTED',
              'decided_by': 'owner',
              'note': 'No',
            },
          ],
        },
      ),
    );
    final after = (await db.query('action_requests')).single;
    expect(after['wanted'], row['wanted']);
    final request = (await requests.list('dawit')).single;
    expect(
      (request.status, request.decidedByName, request.note, request.line),
      ('REJECTED', 'owner', 'No', 'Sale of Abebe, 10 bags to 8'),
    );
  });
}
