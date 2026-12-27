import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';
import 'package:wholesale_pos_app/core/sync/owner_action_reconciler.dart';

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
  });
  tearDown(() => db.close());

  group('PendingOwnerActions', () {
    test('record/load round-trips inside a transaction', () async {
      await db.transaction((txn) async {
        await PendingOwnerActions.record(
          txn,
          kind: PendingOwnerActions.voidSale,
          targetId: 'sale-1',
          localUserId: 'owner-1',
          reason: 'mistake',
        );
      });
      final pending = await PendingOwnerActions.load(db);
      expect(pending, hasLength(1));
      expect(pending.single.kind, 'void_sale');
      expect(pending.single.targetId, 'sale-1');
      expect(pending.single.reason, 'mistake');
    });

    test('re-recording the same target dedupes', () async {
      for (var i = 0; i < 2; i++) {
        await db.transaction((txn) => PendingOwnerActions.record(
              txn,
              kind: PendingOwnerActions.approveVoid,
              targetId: 'vr-1',
              localUserId: 'owner-1',
            ));
      }
      expect(await PendingOwnerActions.load(db), hasLength(1));
    });

    test('removeConfirmed keeps unconfirmed entries', () async {
      await db.transaction((txn) async {
        await PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.voidSale,
            targetId: 's1',
            localUserId: 'u');
        await PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.rejectVoid,
            targetId: 'r1',
            localUserId: 'u');
      });
      await PendingOwnerActions.removeConfirmed(db, {'void_sale:s1'});
      final rest = await PendingOwnerActions.load(db);
      expect(rest.single.kind, 'reject_void');
    });
  });

  group('OwnerActionReconciler', () {
    OwnerActionReconciler reconcilerWith(MockClient client) =>
        OwnerActionReconciler(
          db: db,
          api: CloudApiClient(
            url: 'http://test.local/pos-api',
            client: client,
            activationCode: 'ACT-1',
          ),
          activationCode: 'ACT-1',
        );

    Future<void> seedPending() => db.transaction((txn) async {
          await PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.voidSale,
            targetId: 'sale-1',
            localUserId: 'owner-1',
            reason: 'oops',
          );
        });

    test('confirmed actions are removed after server ok', () async {
      await seedPending();
      final client = MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt-1"}', 200);
        }
        if (body.contains('"void_sale"')) {
          return http.Response('{"ok":true}', 200);
        }
        if (body.contains('"search_sales"')) {
          return http.Response(
              '{"ok":true,"sales":[{"id":"sale-1","status":"COMPLETED"}]}',
              200);
        }
        // ignore: avoid_print
        print('UNMATCHED: $body');
        return http.Response('{"ok":false,"error":"unexpected"}', 400);
      });
      final result = await reconcilerWith(client).reconcile(
        username: '0912345678',
        password: 'secret-password',
      );
      expect(result.confirmed, 1);
      expect(result.stillPending, 0);
      expect(await PendingOwnerActions.load(db), isEmpty);
    });

    test('released with the grant of the owner who voided', () async {
      await seedPending();
      final asked = <Map<String, dynamic>>[];
      final reconciler = reconcilerWith(
        MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          asked.add(body);
          return http.Response(
            jsonEncode({
              'ok': true,
              if (body['action'] == 'owner_void_session') ...{
                'token': 'jwt-void',
                'user_id': 'owner-1',
              },
              if (body['action'] == 'search_sales')
                'sales': [
                  {'id': 'sale-1', 'status': 'COMPLETED'},
                ],
            }),
            200,
          );
        }),
      );
      // No grant on this device: nothing is asked and nothing is lost.
      await reconciler.releaseWithGrants(
        license: () async => 'license',
        grantFor: (_) async => null,
      );
      expect(asked, isEmpty);
      expect(await PendingOwnerActions.load(db), hasLength(1));

      final again = OwnerActionReconciler(
        db: db,
        api: reconciler.api,
        activationCode: 'ACT-1',
      );
      await again.releaseWithGrants(
        license: () async => 'license',
        grantFor: (user) async => 'grant-of-$user',
      );
      expect(asked.first['action'], 'owner_void_session');
      expect(asked.first['grant'], 'grant-of-owner-1');
      expect(asked.last['action'], 'void_sale');
      expect(await PendingOwnerActions.load(db), isEmpty);
    });

    test('a local time goes out as its real instant', () async {
      late String sent;
      final api = CloudApiClient(
        url: 'http://test.local/pos-api',
        client: MockClient((req) async {
          sent = req.body;
          return http.Response('{"ok":true}', 200);
        }),
      );
      final local = DateTime(2026, 12, 25, 18, 30);
      await api.call('x', {
        'rows': [
          {'at': local.toIso8601String(), 'day': '2026-12-25'},
        ],
      });
      final row = ((jsonDecode(sent) as Map)['rows'] as List).single as Map;
      expect(row['at'], local.toUtc().toIso8601String());
      expect(row['day'], '2026-12-25');
    });

    group('purchase void', () {
      Future<OwnerActionReconcileResult> run(
        String kind,
        String target, {
        required Map<String, Object?>? Function() cloud,
        http.Response Function()? decide,
        void Function(String id)? sentAgain,
      }) async {
        final now = DateTime.now().toIso8601String();
        await db.insert('users', {
          'id': 'owner-1',
          'username': 'owner',
          'password_hash': 'x',
          'salt': 'y',
          'role': 'OWNER',
          'permissions': '[]',
          'created_at': now,
        });
        await db.insert('stores', {
          'id': 'st',
          'name': 'Main',
          'code': 'M',
          'created_at': now,
          'updated_at': now,
        });
        await db.insert('direct_purchases', {
          'id': 'p1',
          'store_id': 'st',
          'payment_method': 'CASH',
          'purchased_by': 'owner-1',
          'purchased_at': now,
          'created_at': now,
          'edit_count': 1,
          'void_request_id': 'req-1',
          'status': 'VOIDED',
          'void_status': 'APPROVED',
        });
        await db.transaction(
          (txn) => PendingOwnerActions.record(
            txn,
            kind: kind,
            targetId: target,
            localUserId: 'owner-1',
            reason: 'wrong store',
          ),
        );
        final client = MockClient((req) async {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          if (body['action'] == 'send_again') sentAgain?.call('${body['id']}');
          return switch (body['action']) {
            'login' => http.Response('{"ok":true,"token":"jwt"}', 200),
            'get_direct_purchase' => http.Response(
              jsonEncode({'ok': true, 'purchase': cloud()}),
              200,
            ),
            'send_again' => http.Response('{"ok":true}', 200),
            _ => decide?.call() ?? http.Response('{"ok":true}', 200),
          };
        });
        return reconcilerWith(client).reconcile(username: 'o', password: 'p');
      }

      Map<String, Object?> posted({int edits = 1, String? status}) => {
        'id': 'p1',
        'status': 'POSTED',
        'edit_count': edits,
        'void_request_id': 'req-1',
        'void_status': status,
      };

      test('runs once the purchase and its edits are in the cloud', () async {
        final result = await run('void_purchase', 'p1', cloud: posted);
        expect(result.confirmed, 1);
        expect(await PendingOwnerActions.load(db), isEmpty);
      });

      test('waits while the edit is still in the queue', () async {
        final result = await run(
          'void_purchase',
          'p1',
          cloud: () => posted(edits: 0),
        );
        expect((result.confirmed, result.conflicts), (0, 0));
        expect(result.stillPending, 1);
      });

      test('goods sold on another till: the purchase stays, the owner is told', () async {
        final result = await run(
          'approve_purchase_void',
          'req-1',
          cloud: () => posted(status: 'PENDING'),
          decide: () => http.Response(
            '{"ok":false,"error":"This purchase can\'t be voided."}',
            409,
          ),
        );
        // Every device shows the cloud's version (docs/CLOUD_SYNC.md), so the
        // void made here is taken back and stands in the refused changes.
        expect((result.conflicts, result.stillPending), (1, 0));
        final p = (await db.query('direct_purchases')).single;
        expect((p['status'], p['void_status']), ('POSTED', null));
        final refused = await SqfliteSyncOutboxRepository(db).quarantined();
        expect(refused.single.entityType, 'purchase_void');
        expect(refused.single.lastError, contains("can't be voided"));
      });

      test('voided by somebody else before the request came: its row comes again', () async {
        final again = <String>[];
        final result = await run(
          'approve_purchase_void',
          'req-1',
          cloud: () => {...posted(), 'status': 'VOIDED', 'void_request_id': null},
          sentAgain: again.add,
        );
        expect(result.confirmed, 1);
        // The cloud never kept the request, so its id would find nothing.
        expect(again, ['p1']);
      });

      test('a lost answer is confirmed from the cloud state', () async {
        var voided = false;
        final result = await run(
          'approve_purchase_void',
          'req-1',
          cloud: () => voided
              ? {...posted(), 'status': 'VOIDED'}
              : posted(status: 'PENDING'),
          decide: () {
            voided = true;
            return http.Response('{"ok":false,"error":"timeout"}', 500);
          },
        );
        expect(result.confirmed, 1);
      });
    });

    test('failed login keeps everything pending', () async {
      await seedPending();
      final client = MockClient((req) async =>
          http.Response('{"ok":false,"error":"Invalid credentials."}', 401));
      final result = await reconcilerWith(client).reconcile(
        username: '0912345678',
        password: 'wrong',
      );
      expect(result.authFailed, isTrue);
      expect(result.confirmed, 0);
      expect(await PendingOwnerActions.load(db), hasLength(1));
    });

    test('non-owner refusal keeps entries pending', () async {
      await seedPending();
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        if (calls == 1) return http.Response('{"ok":true,"token":"jwt"}', 200);
        return http.Response('{"ok":false,"error":"Owner access required."}', 403);
      });
      final result = await reconcilerWith(client).reconcile(
        username: 'cashier',
        password: 'pw',
      );
      expect(result.confirmed, 0);
      expect(await PendingOwnerActions.load(db), hasLength(1));
    });

    String jsonFor(Map<String, dynamic> m) =>
        '{${m.entries.map((e) => '"${e.key}":"${e.value}"').join(',')}}';
    String jsonListFor(List<Map<String, dynamic>> l) =>
        '[${l.map(jsonFor).join(',')}]';

    /// Mock pos-api where login returns user 'owner-1' and each privileged
    /// call fails once (lost response) while reads report [saleJson] /
    /// [requestJson] as the authoritative state.
    MockClient lostResponseClient({
      required Map<String, dynamic>? sale,
      required List<Map<String, dynamic>> requests,
    }) {
      return MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt","user_id":"owner-1"}', 200);
        }
        if (body.contains('"search_sales"')) {
          return http.Response(
              '{"ok":true,"sales":${sale == null ? '[]' : '[${jsonFor(sale)}]'}}',
              200);
        }
        if (body.contains('"list_void_requests"')) {
          return http.Response(
              '{"ok":true,"void_requests":${jsonListFor(requests)}}', 200);
        }
        if (body.contains('"void_sale"') ||
            body.contains('"approve_void"') ||
            body.contains('"reject_void"')) {
          // First attempt "commits but response lost"; later attempts also
          // fail so the verdict path decides.
          return http.Response('{"ok":false,"error":"Connection reset."}', 503);
        }
        if (body.contains('"send_again"')) {
          return http.Response('{"ok":true}', 200);
        }
        // ignore: avoid_print
        print('UNMATCHED: $body');
        return http.Response('{"ok":false,"error":"unexpected"}', 400);
      });
    }

    test('already-applied void by same actor+reason confirms without re-call',
        () async {
      await seedPending();
      final client = lostResponseClient(sale: {
        'id': 'sale-1',
        'status': 'VOIDED',
        'voided_by': 'owner-1',
        'void_reason': 'oops',
      }, requests: const []);
      final result = await reconcilerWith(client).reconcile(
        username: '0912345678',
        password: 'secret-password',
      );
      expect(result.confirmed, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
    });

    // Voided is voided: the cloud's who and why stand on every device.
    test('void by different actor: the cloud keeps its own', () async {
      await seedPending();
      final client = lostResponseClient(sale: {
        'id': 'sale-1',
        'status': 'VOIDED',
        'voided_by': 'other-owner',
        'void_reason': 'oops',
      }, requests: const []);
      final result = await reconcilerWith(client).reconcile(
        username: '0912345678',
        password: 'secret-password',
      );
      expect(result.conflicts, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
    });

    test('same actor different reason: the cloud keeps its own', () async {
      await seedPending();
      final client = lostResponseClient(sale: {
        'id': 'sale-1',
        'status': 'VOIDED',
        'voided_by': 'owner-1',
        'void_reason': 'different reason',
      }, requests: const []);
      final result = await reconcilerWith(client).reconcile(
        username: '0912345678',
        password: 'secret-password',
      );
      expect(result.conflicts, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
    });

    test('missing sale stays pending (waiting for target)', () async {
      await seedPending();
      final client = lostResponseClient(sale: null, requests: const []);
      final result = await reconcilerWith(client).reconcile(
        username: '0912345678',
        password: 'secret-password',
      );
      expect(result.confirmed, 0);
      expect(result.stillPending, 1);
      expect(await PendingOwnerActions.load(db), hasLength(1));
    });

    test('approve confirmed when request APPROVED by same actor', () async {
      await db.transaction((txn) => PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.approveVoid,
            targetId: 'vr-1',
            localUserId: 'owner-1',
          ));
      var sentAgain = 0;
      final client = MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt","user_id":"owner-1"}', 200);
        }
        if (body.contains('"list_void_requests"')) {
          if (body.contains('APPROVED')) {
            return http.Response(
                '{"ok":true,"void_requests":[{"id":"vr-1","status":"APPROVED","decided_by":"owner-1"}]}',
                200);
          }
          return http.Response('{"ok":true,"void_requests":[]}', 200);
        }
        if (body.contains('"approve_void"')) {
          return http.Response('{"ok":false,"error":"lost"}', 503);
        }
        if (body.contains('"send_again"')) {
          sentAgain++;
          return http.Response('{"ok":true}', 200);
        }
        return http.Response('{"ok":false}', 400);
      });
      final result = await reconcilerWith(client).reconcile(
        username: 'u',
        password: 'p',
      );
      expect(sentAgain, 1);
      expect(result.confirmed, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
    });

    test('approved here, turned down there: the sale is voided', () async {
      await db.transaction((txn) => PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.approveVoid,
            targetId: 'vr-2',
            localUserId: 'owner-1',
          ));
      final asked = <Object?>[];
      final client = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        asked.add((body['action'], body['sale_id'] ?? body['id']));
        return http.Response(
          jsonEncode({
            'ok': true,
            'token': 'jwt',
            'user_id': 'owner-1',
            'void_requests': [
              if (body['status'] == 'REJECTED')
                {
                  'id': 'vr-2',
                  'sale_id': 'sale-2',
                  'status': 'REJECTED',
                  'decided_by': 'owner-1',
                },
            ],
          }),
          200,
        );
      });
      final result = await reconcilerWith(client).reconcile(
        username: 'u',
        password: 'p',
      );
      expect((result.conflicts, result.stillPending), (1, 0));
      expect(
        asked.sublist(asked.length - 2),
        [('void_sale', 'sale-2'), ('send_again', 'vr-2')],
      );
    });

    test('request decided the other way is a conflict', () async {
      await db.transaction((txn) => PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.approveVoid,
            targetId: 'vr-2',
            localUserId: 'owner-1',
          ));
      final client = MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt","user_id":"owner-1"}', 200);
        }
        if (body.contains('"list_void_requests"')) {
          if (body.contains('REJECTED')) {
            return http.Response(
                '{"ok":true,"void_requests":[{"id":"vr-2","status":"REJECTED","decided_by":"owner-2"}]}',
                200);
          }
          return http.Response('{"ok":true,"void_requests":[]}', 200);
        }
        if (body.contains('"approve_void"')) {
          return http.Response('{"ok":false,"error":"already decided"}', 409);
        }
        return http.Response('{"ok":false}', 400);
      });
      final result = await reconcilerWith(client).reconcile(
        username: 'u',
        password: 'p',
      );
      expect(result.conflicts, 1);
      expect(await PendingOwnerActions.load(db), hasLength(1));
    });

    test('no api url configured reports pending without network', () async {
      await seedPending();
      final reconciler = OwnerActionReconciler(
        db: db,
        api: CloudApiClient(url: ''),
        activationCode: '',
      );
      final result = await reconciler.reconcile(
        username: 'u',
        password: 'p',
      );
      expect(result.confirmed, 0);
      expect(result.stillPending, 1);
      expect(await PendingOwnerActions.load(db), hasLength(1));
    });

    test('stateful lost response: void commits, 503, retry confirms once',
        () async {
      await seedPending();
      var saleStatus = 'COMPLETED';
      var voidedBy = '';
      var voidCalls = 0;
      var sentAgain = 0;
      final client = MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt","user_id":"owner-1"}', 200);
        }
        if (body.contains('"search_sales"')) {
          final sale = saleStatus == 'COMPLETED'
              ? '{"id":"sale-1","status":"COMPLETED"}'
              : '{"id":"sale-1","status":"VOIDED","voided_by":"$voidedBy","void_reason":"oops"}';
          return http.Response('{"ok":true,"sales":[$sale]}', 200);
        }
        if (body.contains('"void_sale"')) {
          voidCalls++;
          // Commit the transition server-side, then lose the response.
          saleStatus = 'VOIDED';
          voidedBy = 'owner-1';
          return http.Response('{"ok":false,"error":"lost"}', 503);
        }
        if (body.contains('"send_again"')) {
          sentAgain++;
          return http.Response('{"ok":true}', 200);
        }
        return http.Response('{"ok":false}', 400);
      });
      final result = await OwnerActionReconciler(
          db: db,
          api: CloudApiClient(
            url: 'http://test.local/pos-api',
            client: client,
            activationCode: 'ACT-1',
          ),
          activationCode: 'ACT-1',
        ).reconcile(
        username: 'u',
        password: 'p',
      );
      expect(voidCalls, 1);
      expect(sentAgain, 1);
      expect(result.confirmed, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
      expect(saleStatus, 'VOIDED');
    });

    test('stateful lost response: approve commits, 503, retry confirms',
        () async {
      await db.transaction((txn) => PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.approveVoid,
            targetId: 'vr-9',
            localUserId: 'owner-1',
          ));
      var status = 'PENDING';
      var decidedBy = '';
      var approveCalls = 0;
      var sentAgain = 0;
      final client = MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt","user_id":"owner-1"}', 200);
        }
        if (body.contains('"list_void_requests"')) {
          final rows = status == 'PENDING'
              ? '{"id":"vr-9","status":"PENDING"}'
              : '{"id":"vr-9","status":"$status","decided_by":"$decidedBy"}';
          return http.Response('{"ok":true,"void_requests":[$rows]}', 200);
        }
        if (body.contains('"approve_void"')) {
          approveCalls++;
          status = 'APPROVED';
          decidedBy = 'owner-1';
          return http.Response('{"ok":false,"error":"lost"}', 503);
        }
        if (body.contains('"send_again"')) {
          sentAgain++;
          return http.Response('{"ok":true}', 200);
        }
        return http.Response('{"ok":false}', 400);
      });
      final result = await OwnerActionReconciler(
          db: db,
          api: CloudApiClient(
            url: 'http://test.local/pos-api',
            client: client,
            activationCode: 'ACT-1',
          ),
          activationCode: 'ACT-1',
        ).reconcile(
        username: 'u',
        password: 'p',
      );
      expect(approveCalls, 1);
      expect(sentAgain, 1);
      expect(result.confirmed, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
    });
  });

    test('stateful lost response: reject commits, 503, retry confirms',
        () async {
      await db.transaction((txn) => PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.rejectVoid,
            targetId: 'vr-r1',
            localUserId: 'owner-1',
          ));
      var status = 'PENDING';
      var decidedBy = '';
      var rejectCalls = 0;
      var sentAgain = 0;
      final client = MockClient((req) async {
        final body = req.body;
        if (body.contains('"login"')) {
          return http.Response(
              '{"ok":true,"token":"jwt","user_id":"owner-1"}', 200);
        }
        if (body.contains('"list_void_requests"')) {
          final rows = status == 'PENDING'
              ? '{"id":"vr-r1","status":"PENDING"}'
              : '{"id":"vr-r1","status":"$status","decided_by":"$decidedBy"}';
          return http.Response('{"ok":true,"void_requests":[$rows]}', 200);
        }
        if (body.contains('"reject_void"')) {
          rejectCalls++;
          status = 'REJECTED';
          decidedBy = 'owner-1';
          return http.Response('{"ok":false,"error":"lost"}', 503);
        }
        if (body.contains('"send_again"')) {
          sentAgain++;
          return http.Response('{"ok":true}', 200);
        }
        return http.Response('{"ok":false}', 400);
      });
      final result = await OwnerActionReconciler(
        db: db,
        api: CloudApiClient(
          url: 'http://test.local/pos-api',
          client: client,
          activationCode: 'ACT-1',
        ),
        activationCode: 'ACT-1',
      ).reconcile(username: 'u', password: 'p');
      expect(rejectCalls, 1);
      expect(sentAgain, 1);
      expect(result.confirmed, 1);
      expect(await PendingOwnerActions.load(db), isEmpty);
      expect(status, 'REJECTED');
    });

    test('concurrent removeConfirmed + record preserves the new action',
        () async {
      await db.transaction((txn) => PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.voidSale,
            targetId: 'old-1',
            localUserId: 'u',
          ));
      await Future.wait([
        PendingOwnerActions.removeConfirmed(db, {'void_sale:old-1'}),
        db.transaction((txn) => PendingOwnerActions.record(
              txn,
              kind: PendingOwnerActions.approveVoid,
              targetId: 'new-1',
              localUserId: 'u',
            )),
      ]);
      final rest = await PendingOwnerActions.load(db);
      expect(rest, hasLength(1));
      expect(rest.single.targetId, 'new-1');
    });

  group('PendingOwnerActions corruption safety', () {
    Future<void> writeRaw(String raw) => db.insert('settings', {
          'key': PendingOwnerActions.settingKey,
          'value': raw,
        }, conflictAlgorithm: ConflictAlgorithm.replace);

    test('invalid JSON throws and preserves raw', () async {
      await writeRaw('{not json');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
      expect(await PendingOwnerActions.corruptRaw(db), '{not json');
      // record/removeConfirmed must not overwrite the corrupt value.
      await expectLater(
        db.transaction((txn) => PendingOwnerActions.record(
              txn,
              kind: PendingOwnerActions.voidSale,
              targetId: 's',
              localUserId: 'u',
            )),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
      await expectLater(
        PendingOwnerActions.removeConfirmed(db, {'x'}),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
      expect(await PendingOwnerActions.corruptRaw(db), '{not json');
    });

    test('wrong top-level type throws and preserves raw', () async {
      await writeRaw('{"a":1}');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
      expect(await PendingOwnerActions.corruptRaw(db), '{"a":1}');
    });

    test('invalid entry (missing target) throws and preserves raw', () async {
      await writeRaw('[{"kind":"void_sale","local_user_id":"u",'
          '"created_at":"2026-01-01T00:00:00Z"}]');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
      expect(await PendingOwnerActions.corruptRaw(db), isNotNull);
    });

    test('unknown action kind throws and preserves raw', () async {
      await writeRaw('[{"kind":"bogus","target_id":"t",'
          '"local_user_id":"u","created_at":"2026-01-01T00:00:00Z"}]');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
      expect(await PendingOwnerActions.corruptRaw(db), isNotNull);
    });

    test('empty kind throws', () async {
      await writeRaw('[{"kind":"","target_id":"t",'
          '"local_user_id":"u","created_at":"2026-01-01T00:00:00Z"}]');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
    });

    test('empty user id throws', () async {
      await writeRaw('[{"kind":"void_sale","target_id":"t",'
          '"local_user_id":"","created_at":"2026-01-01T00:00:00Z"}]');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
    });

    test('invalid timestamp throws (no silent repair to now)', () async {
      await writeRaw('[{"kind":"void_sale","target_id":"t",'
          '"local_user_id":"u","created_at":"not-a-date"}]');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
    });

    test('non-string reason throws', () async {
      await writeRaw('[{"kind":"void_sale","target_id":"t",'
          '"local_user_id":"u","created_at":"2026-01-01T00:00:00Z",'
          '"reason":42}]');
      await expectLater(
        PendingOwnerActions.load(db),
        throwsA(isA<PendingOwnerActionsCorrupt>()),
      );
    });
  });

  group('PendingOwnerActions concurrency', () {
    test('concurrent records do not lose actions', () async {
      await Future.wait([
        for (var i = 0; i < 5; i++)
          db.transaction((txn) => PendingOwnerActions.record(
                txn,
                kind: PendingOwnerActions.voidSale,
                targetId: 'sale-$i',
                localUserId: 'u',
              )),
      ]);
      expect(await PendingOwnerActions.load(db), hasLength(5));
    });

    test('removeConfirmed removes only named keys', () async {
      await db.transaction((txn) async {
        for (var i = 0; i < 3; i++) {
          await PendingOwnerActions.record(
            txn,
            kind: PendingOwnerActions.approveVoid,
            targetId: 'r$i',
            localUserId: 'u',
          );
        }
      });
      await PendingOwnerActions.removeConfirmed(db, {'approve_void:r0'});
      final rest = await PendingOwnerActions.load(db);
      expect(rest.map((a) => a.targetId).toSet(), {'r1', 'r2'});
    });
  });
}
