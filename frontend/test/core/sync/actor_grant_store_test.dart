import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_service.dart';
import 'package:wholesale_pos_app/core/sync/actor_grant_store.dart';

/// regression: a queued row must never borrow another user's
/// grant. A creates a sale offline; B signs in later; only B holds a grant.
/// The sale's primary actor must resolve to NOTHING (deferred server-side),
/// never to B.
void main() {
  late Database db;
  late ActorGrantStore store;

  SyncOutboxEntry entry(
    String type,
    String id,
    Map<String, dynamic> payload,
  ) => SyncOutboxEntry(
    id: 'out-$id',
    entityType: type,
    entityId: id,
    operation: 'UPSERT',
    payloadJson: jsonEncode(payload),
    createdAt: DateTime(2026),
  );

  setUp(() async {
    sqfliteFfiInit();
    db = await LocalDatabase.openInMemory();
    store = ActorGrantStore(db);
  });

  tearDown(() async => db.close());

  test('sale by A defers when only B has a grant', () async {
    await store.save('user-a', grant: 'grant-a');
    await store.clear('user-a'); // A never signed in on this device
    await store.save('user-b', grant: 'grant-b');
    store.currentUserId = 'user-b';

    final sale = entry(SyncEntities.sale, 'sale-1', {
      'sale': {'id': 'sale-1', 'cashier_id': 'user-a'},
      'items': [],
    });
    final grants = await store.grantsForEntry(sale);
    expect(grants, isNotNull);
    expect(
      grants!.primary,
      isNull,
      reason: 'B\'s grant must never stand in as A\'s primary actor',
    );
    expect(grants.byActor.containsKey('user-a'), isFalse);
  });

  test('cash movement by A defers when only B has a grant', () async {
    await store.save('user-b', grant: 'grant-b');
    store.currentUserId = 'user-b';

    final movement = entry(SyncEntities.cashMovement, 'cm-1', {
      'cash_movement': {'id': 'cm-1', 'user_id': 'user-a', 'type': 'DEPOSIT'},
    });
    final grants = await store.grantsForEntry(movement);
    expect(grants, isNotNull);
    expect(grants!.primary, isNull);
  });

  test('sale resolves its own actor grant when present', () async {
    await store.save('user-a', grant: 'grant-a');
    await store.save('user-b', grant: 'grant-b');
    store.currentUserId = 'user-b';

    final sale = entry(SyncEntities.sale, 'sale-2', {
      'sale': {'id': 'sale-2', 'cashier_id': 'user-a'},
      'items': [],
    });
    final grants = await store.grantsForEntry(sale);
    expect(grants!.primary, 'grant-a');
  });

  test('an item changed by the owner goes out as the owner later on', () async {
    addTearDown(() => store.currentUserId = null);
    await store.save('owner', grant: 'grant-owner');
    await store.save('cashier', grant: 'grant-cashier');
    store.currentUserId = 'owner';
    await db.transaction(
      (txn) => SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.posCustomer,
        entityId: 'c1',
        row: {'id': 'c1', 'name': 'Aymen'},
      ),
    );
    store.currentUserId = 'cashier';
    final queued = (await SqfliteSyncOutboxRepository(db).pending())
        .singleWhere((e) => e.entityId == 'c1');
    expect((await store.grantsForEntry(queued))!.primary, 'grant-owner');
  });

  test('faktur payment selects the writer grant while a cashier is signed in', () async {
    await store.save('owner', grant: 'grant-owner');
    await store.save('cashier', grant: 'grant-cashier');
    store.currentUserId = 'cashier';
    final payment = entry(SyncEntities.bulkOrderPayment, 'payment', {
      'actor_id': 'owner',
      'bulk_order_payment': {'id': 'payment', 'created_by': 'owner'},
    });
    final grants = await store.grantsForEntry(payment);
    expect(grants!.primary, 'grant-owner');
    expect(grants.byActor.keys, contains('owner'));
  });

  test('an owner sends what a switched-off worker left, others do not', () async {
    addTearDown(() => store.currentUserId = null);
    for (final (id, role, active) in [
      ('owner', 'OWNER', 1),
      ('cashier', 'CASHIER', 1),
      ('gone', 'CASHIER', 0),
      ('away', 'CASHIER', 1),
    ]) {
      await db.insert('users', {
        'id': id,
        'username': id,
        'password_hash': 'x',
        'salt': 'x',
        'role': role,
        'is_active': active,
        'created_at': '2026-01-01T00:00:00Z',
      });
    }
    await store.save('owner', grant: 'grant-owner');
    await store.save('cashier', grant: 'grant-cashier');
    Future<String?> sentAs(String signedIn, String seller) async {
      store.currentUserId = signedIn;
      return (await store.grantsForEntry(
        entry(SyncEntities.sale, 'sale-$seller', {
          'sale': {'id': 'sale-$seller', 'cashier_id': seller},
          'items': [],
        }),
      ))!.primary;
    }

    expect(await sentAs('owner', 'gone'), 'grant-owner');
    expect(await sentAs('cashier', 'gone'), isNull);
    expect(await sentAs('owner', 'away'), isNull);
  });

  test('a refused grant is gone and a new one sends at once', () async {
    await store.save('a', grant: 'grant-a');
    await store.save('b', grant: 'grant-b');
    await store.forget('grant-a');
    expect(await store.grantFor('a'), isNull);
    expect(await store.grantFor('b'), 'grant-b');

    await db.transaction(
      (txn) => SyncOutbox.upsertRow(
        txn,
        entityType: SyncEntities.posCustomer,
        entityId: 'c1',
        row: {'id': 'c1', 'name': 'Aymen'},
      ),
    );
    await db.update('sync_outbox', {'next_attempt_at': '2099-01-01T00:00:00Z'});
    await store.save('a', grant: 'grant-new');
    // The two customers every shop starts with wait there too.
    expect(
      [for (final r in await db.query('sync_outbox')) r['next_attempt_at']],
      [null, null, null],
    );
  });

  test('a password change asks the cloud with the grant', () async {
    final sent = <Map<String, dynamic>>[];
    final service = ActorGrantService(
      store: store,
      apiUrl: 'https://example.test/pos-api',
      licenseProvider: () async => 'license',
      client: MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        sent.add({...body, 'auth': req.headers['authorization']});
        return http.Response(
          jsonEncode({'ok': true, 'token': 'short', 'grant': 'grant-new'}),
          200,
        );
      }),
    );
    final user = User(
      id: 'a',
      username: '0911111111',
      passwordHash: '',
      salt: '',
      role: 'CASHIER',
    );
    Future<bool> change() => service.changePassword(
      actingUserId: 'a',
      target: user,
      currentPassword: 'old-password',
      newPassword: 'new-password',
    );
    await expectLater(change(), throwsException, reason: 'no grant here');
    expect(sent, isEmpty);

    await store.save('a', grant: 'grant-a');
    expect(await change(), isTrue);
    expect(
      [for (final b in sent) b['action']],
      ['password_session', 'change_password', 'issue_actor_grant'],
    );
    expect(sent[0]['grant'], 'grant-a');
    expect(sent[1]['auth'], 'Bearer short');
    expect(await store.grantFor('a'), 'grant-new');
  });

  test('a password change whose answer was lost is settled', () async {
    var cloud = 'old-password';
    var lost = false;
    var staysLost = true;
    final service = ActorGrantService(
      store: store,
      apiUrl: 'https://example.test/pos-api',
      licenseProvider: () async => 'license',
      client: MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        http.Response answer(bool ok) => http.Response(
          jsonEncode(
            ok
                ? {'ok': true, 'token': 'for-$cloud', 'grant': 'grant-$cloud'}
                : {'ok': false, 'error': 'Invalid credentials.'},
          ),
          ok ? 200 : 401,
        );
        if (lost) throw http.ClientException('no internet');
        switch (body['action']) {
          case 'password_session':
            return answer(body['grant'] == 'grant-$cloud');
          case 'change_password':
            if (req.headers['authorization'] != 'Bearer for-$cloud') {
              return http.Response(
                jsonEncode({'ok': false, 'error': 'Session no longer valid.'}),
                403,
              );
            }
            if (body['current_password'] != cloud) return answer(false);
            cloud = body['new_password'] as String;
            lost = staysLost;
            throw http.ClientException('cut off');
          default:
            return answer(body['password'] == cloud);
        }
      }),
    );
    Future<bool> change(
      String to, {
      String current = 'old-password',
    }) => service.changePassword(
      actingUserId: 'a',
      target: User(
        id: 'a',
        username: '0911111111',
        passwordHash: '',
        salt: '',
        role: 'CASHIER',
      ),
      currentPassword: current,
      newPassword: to,
    );
    await store.save('a', grant: 'grant-old-password');
    await expectLater(change('new-password'), throwsException);
    lost = false;
    await expectLater(change('another-one'), throwsException);
    expect(await change('new-password'), isTrue);
    expect(await store.grantFor('a'), 'grant-new-password');
    // Only the first answer is lost; the same request again is refused.
    staysLost = false;
    expect(
      await change('third-password', current: 'new-password'),
      isTrue,
    );
    expect(await store.grantFor('a'), 'grant-third-password');
  });

  test('a reset whose answer was lost keeps no sign-in of that person', () async {
    final service = ActorGrantService(
      store: store,
      apiUrl: 'https://example.test/pos-api',
      licenseProvider: () async => 'license',
      client: MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        if (body['action'] == 'reset_password') {
          throw http.ClientException('cut off');
        }
        return http.Response(
          jsonEncode({'ok': true, 'token': 'short', 'grant': 'grant-new'}),
          200,
        );
      }),
    );
    await store.save('a', grant: 'grant-a');
    expect(
      await service.changePassword(
        actingUserId: 'a',
        target: User(
          id: 'b',
          username: '0922222222',
          passwordHash: '',
          salt: '',
          role: 'CASHIER',
        ),
        newPassword: 'new-password',
      ),
      isTrue,
    );
    expect(await store.grantFor('b'), isNull);
    expect(await store.grantFor('a'), 'grant-a');
  });
}
