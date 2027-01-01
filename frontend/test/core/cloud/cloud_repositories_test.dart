import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/inventory.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_cloud_engine/pos_cloud_engine.dart';

const url = 'https://example.supabase.co/functions/v1/pos-api';

/// Records the last decoded request body + headers so tests can assert the
/// exact action/payload the client sends, and returns a canned server reply.
class _Recorder {
  Map<String, dynamic>? body;
  Map<String, String>? headers;
  http.Response Function(Map<String, dynamic> body) reply = (_) =>
      http.Response('{"ok":true}', 200);
}

CloudApiClient _clientWith(_Recorder rec, {String activation = 'MERCA-1'}) {
  final mock = MockClient((req) async {
    rec.body = jsonDecode(req.body) as Map<String, dynamic>;
    rec.headers = req.headers;
    return rec.reply(rec.body!);
  });
  return CloudApiClient(url: url, client: mock, activationCode: activation);
}

Product _product({String id = 'p1', bool active = true}) => Product(
  id: id,
  name: 'Sugar 50kg',
  code: 'SGR50',
  unit: 'bag',
  sellingPriceMinorUnits: 45000,
  isActive: active,
  createdAt: DateTime.parse('2026-01-01T00:00:00.000'),
  updatedAt: DateTime.parse('2026-01-01T00:00:00.000'),
);

void main() {
  group('CloudApiClient', () {
    test(
      'a revoked session drops the token and tells the shell (WEB-03)',
      () async {
        var notified = 0;
        final api =
            CloudApiClient(
                url: 'https://example.invalid/pos-api',
                client: MockClient(
                  (req) async => http.Response(
                    jsonEncode({
                      'ok': false,
                      'error': 'Session no longer valid.',
                    }),
                    403,
                  ),
                ),
              )
              ..token = 'tok'
              ..onSessionInvalid = () => notified++;
        await expectLater(
          api.call('list_products'),
          throwsA(
            isA<CloudApiException>().having(
              (e) => e.isSessionInvalid,
              'isSessionInvalid',
              true,
            ),
          ),
        );
        expect(notified, 1);
        expect(api.token, isNull);
      },
    );

    test('other refusals keep the session (WEB-03)', () async {
      var notified = 0;
      final api =
          CloudApiClient(
              url: 'https://example.invalid/pos-api',
              client: MockClient(
                (req) async => http.Response(
                  jsonEncode({'ok': false, 'error': 'Owner access required.'}),
                  403,
                ),
              ),
            )
            ..token = 'tok'
            ..onSessionInvalid = () => notified++;
      await expectLater(
        api.call('void_sale'),
        throwsA(isA<CloudApiException>()),
      );
      expect(notified, 0);
      expect(api.token, 'tok');
    });

    test('call returns the decoded body on ok:true', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"value":"x"}', 200);
      final api = _clientWith(rec);
      final res = await api.call('get_setting', {'key': 'theme'});
      expect(res['value'], 'x');
      expect(rec.body!['action'], 'get_setting');
      expect(rec.body!['key'], 'theme');
    });

    test('call throws CloudApiException carrying the server error', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":false,"error":"Nope."}', 400);
      final api = _clientWith(rec);
      await expectLater(
        api.call('login'),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.message, 'message', 'Nope.')
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.response?['error'], 'response error', 'Nope.'),
        ),
      );
    });

    test('attaches the bearer token once signed in', () async {
      final rec = _Recorder();
      final api = _clientWith(rec);
      api.token = 'jwt-abc';
      await api.call('list_users');
      expect(rec.headers!['Authorization'], 'Bearer jwt-abc');
    });
  });

  group('CloudProductRepository', () {
    test('getAllActive maps server rows to Products', () async {
      final serverRow = _product().toMap()
        ..remove('is_active')
        ..['is_active'] = 1;
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'products': [serverRow],
          }),
          200,
        );
      final repo = CloudProductRepository(_clientWith(rec));
      final products = await repo.getAllActive();
      expect(products, hasLength(1));
      expect(products.first.id, 'p1');
      expect(products.first.sellingPriceMinorUnits, 45000);
      expect(products.first.isActive, isTrue);
      expect(rec.body!['action'], 'list_products');
    });

    test('getAllInactive sends the inactive flag', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"products":[]}', 200);
      final repo = CloudProductRepository(_clientWith(rec));
      await repo.getAllInactive();
      expect(rec.body!['action'], 'list_products');
      expect(rec.body!['inactive'], true);
    });

    test('save posts the product map verbatim', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"id":"p1"}', 200);
      final repo = CloudProductRepository(_clientWith(rec));
      await repo.save(_product());
      expect(rec.body!['action'], 'save_product');
      expect(
        (rec.body!['product'] as Map<String, dynamic>)['name'],
        'Sugar 50kg',
      );
    });
  });

  group('CloudUserRepository', () {
    test(
      'authenticate stores the session token and returns the user',
      () async {
        final rec = _Recorder()
          ..reply = (_) => http.Response(
            jsonEncode({
              'ok': true,
              'token': 'jwt-1',
              'user_id': 'u1',
              'username': 'owner',
              'role': 'OWNER',
              'permissions': ['pos', 'history'],
            }),
            200,
          );
        final api = _clientWith(rec);
        final repo = CloudUserRepository(api);
        final user = await repo.authenticate(
          '+251 912 345 678',
          'long-strong-password',
        );
        expect(user?.id, 'u1');
        expect(user?.role, 'OWNER');
        // The hash/salt never reach the client.
        expect(user?.passwordHash, isEmpty);
        // login carries the permission list through to the User.
        expect(user?.permissions, ['pos', 'history']);
        expect(api.token, 'jwt-1');
        expect(rec.body!['action'], 'login');
        expect(rec.body!['activation_code'], 'MERCA-1');
        // The typed spelling is folded to the canonical phone before it ships.
        expect(rec.body!['username'], '0912345678');
      },
    );

    test('authenticate returns null when the server refuses', () async {
      final rec = _Recorder()
        ..reply = (_) =>
            http.Response('{"ok":false,"error":"Invalid credentials."}', 401);
      final api = _clientWith(rec);
      final repo = CloudUserRepository(api);
      expect(await repo.authenticate('owner', 'wrong'), isNull);
      expect(api.token, isNull);
    });

    test(
      'getAllUsers maps active boolean rows without leaking secrets',
      () async {
        final rec = _Recorder()
          ..reply = (_) => http.Response(
            jsonEncode({
              'ok': true,
              'users': [
                {
                  'id': 'u1',
                  'username': 'owner',
                  'role': 'OWNER',
                  'active': true,
                },
                {
                  'id': 'u2',
                  'username': 'sam',
                  'role': 'CASHIER',
                  'active': false,
                  'permissions': ['pos', 'register'],
                },
              ],
            }),
            200,
          );
        final repo = CloudUserRepository(_clientWith(rec));
        final users = await repo.getAllUsers();
        expect(users, hasLength(2));
        expect(users.first.isActive, isTrue);
        expect(users.last.isActive, isFalse);
        expect(users.last.passwordHash, isEmpty);
        expect(users.last.permissions, ['pos', 'register']);
      },
    );

    test('createUser posts the role/password contract', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"id":"u9"}', 200);
      final repo = CloudUserRepository(_clientWith(rec));
      await repo.createUser(
        '+251 912 345 678',
        'secret1234',
        'CASHIER',
        permissions: ['pos', 'history'],
      );
      expect(rec.body!['action'], 'create_user');
      expect(rec.body!['username'], '0912345678');
      expect(rec.body!['role'], 'CASHIER');
      expect(rec.body!['permissions'], ['pos', 'history', 'rights:2']);
    });

    test('setUserPermissions sends the set_user_permissions action', () async {
      final rec = _Recorder()..reply = (_) => http.Response('{"ok":true}', 200);
      final repo = CloudUserRepository(_clientWith(rec));
      await repo.setUserPermissions('u9', ['pos', 'reports']);
      expect(rec.body!['action'], 'set_user_permissions');
      expect(rec.body!['target_user_id'], 'u9');
      expect(rec.body!['permissions'], ['pos', 'reports', 'rights:2']);
    });

    test('setUserPhone posts the canonical phone to set_user_phone', () async {
      final rec = _Recorder()..reply = (_) => http.Response('{"ok":true}', 200);
      final repo = CloudUserRepository(_clientWith(rec));
      await repo.setUserPhone(
        userId: 'u9',
        phone: '0933-333-333',
        actingUserId: 'u1',
      );
      expect(rec.body!['action'], 'set_user_phone');
      expect(rec.body!['target_user_id'], 'u9');
      expect(rec.body!['phone'], '0933333333');
    });

    test('createUser refuses a non-phone identifier locally', () async {
      final rec = _Recorder();
      final repo = CloudUserRepository(_clientWith(rec));
      await expectLater(
        repo.createUser('sam', 'secret1234', 'CASHIER'),
        throwsA(predicate((e) => e.toString().contains('valid phone number'))),
      );
      expect(rec.body, isNull);
    });

    test('deleteUser posts the target to delete_user', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"retained":false}', 200);
      final repo = CloudUserRepository(_clientWith(rec));
      await repo.deleteUser(targetUserId: 'u9', actingUserId: 'u1');
      expect(rec.body!['action'], 'delete_user');
      expect(rec.body!['target_user_id'], 'u9');
    });
  });

  group('CloudShiftRepository', () {
    test('getShiftSummary casts server numbers to int', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'summary': {
              'cash_sales': 5000,
              'bank_sales': 1200,
              'expected_cash': 6200,
            },
          }),
          200,
        );
      final repo = CloudShiftRepository(_clientWith(rec));
      final shift = Shift.fromMap(const {
        'id': 's1',
        'cashier_id': 'u1',
        'opening_cash_minor_units': 0,
        'status': 'OPEN',
        'opened_at': '2026-01-01T00:00:00.000',
      });
      final summary = await repo.getShiftSummary(shift);
      expect(summary['expected_cash'], 6200);
      expect(summary['cash_sales'], isA<int>());
      expect(rec.body!['action'], 'shift_summary');
      expect(rec.body!['shift_id'], 's1');
    });

    test(
      'closeShift posts the counted cash under the tenant shift id',
      () async {
        final rec = _Recorder()
          ..reply = (_) => http.Response('{"ok":true}', 200);
        final repo = CloudShiftRepository(_clientWith(rec));
        final shift = Shift.fromMap(const {
          'id': 's9',
          'cashier_id': 'u1',
          'opening_cash_minor_units': 100,
          'status': 'OPEN',
          'opened_at': '2026-01-01T00:00:00.000',
        });
        await repo.closeShift(shift, 900000);
        expect(rec.body!['action'], 'close_shift');
        expect(rec.body!['shift_id'], 's9');
        expect(rec.body!['closing_cash_minor_units'], 900000);
      },
    );

    test('getActiveShift returns null when none is open', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"shift":null}', 200);
      final repo = CloudShiftRepository(_clientWith(rec));
      expect(await repo.getActiveShift(), isNull);
    });

    test('implements the shared ShiftRepository interface type', () {
      final repo = CloudShiftRepository(_clientWith(_Recorder()));
      expect(repo, isA<ShiftRepository>());
    });
  });

  group('CloudSaleRepository', () {
    // A hydrated server row = a sales-table row + items + the two display-only
    // join fields pos-api adds (cashier_name, has_pending_void_request).
    Map<String, dynamic> saleRow({
      String id = 's1',
      String? voidedShiftId,
      String shiftId = 'sh1',
      String status = 'COMPLETED',
      bool pendingVoid = false,
      List<Map<String, dynamic>> items = const [],
    }) => {
      'id': id,
      'receipt_number': 'REC-20260101-0001',
      'cashier_id': 'u1',
      'device_id': 'dev-1',
      'shift_id': shiftId,
      'customer_name': 'Walk-in',
      'payment_method': 'CASH',
      'subtotal_minor_units': 45000,
      'discount_minor_units': 0,
      'total_minor_units': 45000,
      'amount_paid_minor_units': 45000,
      'change_minor_units': 0,
      'status': status,
      'void_reason': null,
      'voided_at': null,
      'voided_by': null,
      'voided_shift_id': voidedShiftId,
      'created_at': '2026-01-01T09:00:00.000',
      'synced_at': null,
      'cashier_name': 'owner',
      'has_pending_void_request': pendingVoid,
      'items': items,
    };

    test('saveSale posts the sale aggregate', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response('{"ok":true,"id":"s1"}', 200);
      final repo = CloudSaleRepository(_clientWith(rec));
      final sale = Sale(
        id: 's1',
        receiptNumber: 'REC-20260101-0001',
        cashierId: 'u1',
        deviceId: 'dev-1',
        shiftId: 'sh1',
        subtotalMinorUnits: 45000,
        discountMinorUnits: 0,
        totalMinorUnits: 45000,
        amountPaidMinorUnits: 45000,
        changeMinorUnits: 0,
        createdAt: DateTime.parse('2026-01-01T09:00:00.000'),
        items: [
          SaleItem(
            id: 'i1',
            saleId: 's1',
            productId: 'p1',
            stockStoreId: 'store-1',
            productNameSnapshot: 'Sugar 50kg',
            unitPriceSnapshotMinorUnits: 45000,
            quantityText: '1',
            billingQuantityMilliunits: 1000,
            lineTotalMinorUnits: 45000,
          ),
        ],
      );
      await repo.saveSale(sale);
      expect(rec.body!['action'], 'insert_sale');
      expect((rec.body!['sale'] as Map<String, dynamic>)['id'], 's1');
      final items = rec.body!['items'] as List;
      expect(items, hasLength(1));
      expect(
        (items.first as Map<String, dynamic>)['product_name_snapshot'],
        'Sugar 50kg',
      );
      expect(
        (items.first as Map<String, dynamic>)['stock_store_id'],
        'store-1',
      );
    });

    Sale webSale(String id) => Sale(
      id: id,
      receiptNumber: 'REC-20260101-0002',
      cashierId: 'u1',
      deviceId: 'dev-1',
      shiftId: 'sh1',
      subtotalMinorUnits: 1000,
      discountMinorUnits: 0,
      totalMinorUnits: 1000,
      amountPaidMinorUnits: 1000,
      changeMinorUnits: 0,
      createdAt: DateTime.parse('2026-01-01T09:00:00.000'),
      items: [
        SaleItem(
          id: 'i-$id',
          saleId: id,
          productId: 'p1',
          productNameSnapshot: 'Rice',
          unitPriceSnapshotMinorUnits: 1000,
          quantityText: '1',
          billingQuantityMilliunits: 1000,
          lineTotalMinorUnits: 1000,
        ),
      ],
    );

    /// A server that books every new sale id once, then (optionally) drops
    /// the connection before answering, and answers get_sale truthfully.
    CloudSaleRepository serverThatDrops({
      required Set<String> booked,
      required List<String> actions,
      bool dropAfterBooking = true,
      bool refuse = false,
    }) {
      final mock = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final action = body['action'] as String;
        actions.add(action);
        if (action == 'insert_sale') {
          if (refuse) {
            return http.Response(
              jsonEncode({'ok': false, 'error': 'Invalid payment method.'}),
              400,
            );
          }
          final id = (body['sale'] as Map<String, dynamic>)['id'] as String;
          final duplicate = !booked.add(id);
          if (dropAfterBooking && !duplicate) {
            throw http.ClientException('connection reset');
          }
          return http.Response(
            jsonEncode({'ok': true, 'id': id, 'duplicate': duplicate}),
            200,
          );
        }
        if (action == 'get_sale') {
          final id = body['sale_id'] as String;
          return http.Response(
            jsonEncode(
              booked.contains(id)
                  ? {'ok': true, 'found': true, 'id': id}
                  : {'ok': true, 'found': false},
            ),
            200,
          );
        }
        return http.Response('{"ok":false,"error":"unexpected"}', 400);
      });
      return CloudSaleRepository(
        CloudApiClient(url: 'https://example.invalid/pos-api', client: mock),
      );
    }

    test(
      'a sale booked before the connection dropped counts as saved (WEB-01)',
      () async {
        final booked = <String>{};
        final actions = <String>[];
        final repo = serverThatDrops(booked: booked, actions: actions);

        await repo.saveSale(webSale('s-web'));
        // The dropped request is sent once more, and the server answers that
        // it has the sale. So is a retry of the same draft.
        expect(actions, ['insert_sale', 'insert_sale']);
        await repo.saveSale(webSale('s-web'));

        expect(booked, {'s-web'});
        expect(actions, ['insert_sale', 'insert_sale', 'insert_sale']);
      },
    );

    test('a lost sale still reports the connection failure (WEB-01)', () async {
      final booked = <String>{};
      final actions = <String>[];
      final mock = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        actions.add(body['action'] as String);
        if (body['action'] == 'insert_sale') {
          throw http.ClientException('connection reset');
        }
        return http.Response(jsonEncode({'ok': true, 'found': false}), 200);
      });
      final repo = CloudSaleRepository(
        CloudApiClient(url: 'https://example.invalid/pos-api', client: mock),
      );

      await expectLater(
        repo.saveSale(webSale('s-lost')),
        throwsA(isA<CloudApiTimeoutException>()),
      );
      expect(booked, isEmpty);
      expect(actions, ['insert_sale', 'insert_sale', 'get_sale']);
    });

    test('the same press after a lost answer carries the same key', () async {
      final keys = <Object?>[];
      var lost = true;
      final shifts = CloudShiftRepository(
        CloudApiClient(
          url: 'https://example.invalid/pos-api',
          client: MockClient((req) async {
            keys.add((jsonDecode(req.body) as Map)['request_key']);
            if (lost) throw http.ClientException('connection reset');
            return http.Response('{"ok":true}', 200);
          }),
        ),
      );
      Future<void> press(int amount) =>
          shifts.addCashMovement('sh', 'DEPOSIT', amount, 'tea', userId: 'u');
      await expectLater(press(100), throwsA(isA<CloudApiTimeoutException>()));
      lost = false;
      await press(200);
      await press(100);
      await press(100);
      expect(keys, everyElement(isNotNull));
      expect(keys[1], keys[0], reason: 'sent again by itself');
      expect(keys[3], keys[0], reason: 'pressed again');
      expect({keys[0], keys[2], keys[4]}, hasLength(3), reason: 'new ones');
    });

    test('a give and a faktur say what the screen started from', () async {
      final rec = _Recorder();
      final api = _clientWith(rec);
      final item = PicklistItem(
        id: 'i1',
        picklistId: 'p1',
        productName: 'Sugar',
        requestedQty: 10,
        takenQty: 3,
        updatedAt: DateTime(2027),
      );
      await CloudPicklistRepository(api).updateItemQuantities('p1', [
        item.copyWith(takenQty: 7).copyWith(updatedAt: DateTime(2027, 1, 2)),
      ]);
      expect(rec.body!['items'], [
        {'id': 'i1', 'taken_qty': 7, 'was': 3, 'qty_scale': 1},
      ]);
      expect(rec.body!['request_key'], isNotNull);

      final seen = DateTime.utc(2027, 1, 1, 9);
      await CloudBulkOrderRepository(api).save(
        order: BulkOrder(
          id: 'f1',
          customerId: 'c1',
          storeId: 's1',
          createdBy: 'u1',
          createdAt: seen,
          updatedAt: seen,
        ).withDiscount(true),
        userId: 'u1',
      );
      final sent = rec.body!['bulk_order'] as Map;
      expect(DateTime.parse(sent['based_on'] as String), seen);
      expect(DateTime.parse(sent['updated_at'] as String).isAfter(seen), isTrue);
    });

    group('no answer from the server', () {
      late List<Map<String, dynamic>> sent;
      late Set<int> lost;
      late http.Response Function() reply;
      late CloudApiClient api;
      final missing = <bool>[];

      setUp(() {
        sent = [];
        lost = {};
        missing.clear();
        reply = () => http.Response('{"ok":true}', 200);
        api = CloudApiClient(
          url: 'https://example.invalid/pos-api',
          retryDelay: Duration.zero,
          client: MockClient((req) async {
            sent.add(jsonDecode(req.body) as Map<String, dynamic>);
            if (lost.contains(sent.length)) {
              throw http.ClientException('connection reset');
            }
            return reply();
          }),
        )..token = 't';
        api.onMissing = missing.add;
      });

      test('an id made here stays the same until it is answered', () async {
        lost = {1, 2};
        await expectLater(
          api.call('pay_workers', {'amount': 5}, 'movement_id'),
          throwsA(
            isA<CloudApiTimeoutException>().having(
              (e) => e.message,
              'message',
              contains('it counts only once'),
            ),
          ),
        );
        final json = await api.call('pay_workers', {
          'amount': 5,
        }, 'movement_id');
        await api.call('pay_workers', {'amount': 5}, 'movement_id');
        final ids = [for (final b in sent) b['movement_id']];
        expect(ids.sublist(0, 3).toSet(), hasLength(1));
        expect(json['movement_id'], ids.first);
        expect(ids[3], isNot(ids.first), reason: 'a new payment');
      });

      test('a change refused on the second try may already be saved', () async {
        lost = {1};
        reply = () => http.Response('{"ok":false,"error":"Changed."}', 400);
        final maybeSaved = isA<CloudApiException>().having(
          (e) => e.message,
          'message',
          allOf(startsWith('Changed.'), contains('may already be saved')),
        );
        await expectLater(api.call('edit_sale'), throwsA(maybeSaved));
        await expectLater(
          api.call('edit_sale'),
          throwsA(
            isA<CloudApiException>().having(
              (e) => e.message,
              'message',
              'Changed.',
            ),
          ),
        );
      });

      test('the shell hears what is missing until it is read', () async {
        lost = {1, 2};
        await expectLater(api.call('list_bulk_orders'), throwsException);
        expect(missing.last, isTrue);
        await api.call('list_stores');
        expect(missing.last, isTrue, reason: 'the fakturs are still missing');
        await api.call('list_bulk_orders');
        expect(missing.last, isFalse);

        lost = {5, 6};
        await expectLater(api.call('list_bulk_orders'), throwsException);
        api.startPage();
        expect(missing.last, isTrue, reason: 'no answer yet');
        await api.call('list_stores');
        expect(missing.last, isFalse, reason: 'another page');
      });
    });

    test('a worker who may not read the users still knows itself', () async {
      Map<String, dynamic> row(String id) => {
        'id': id,
        'username': '0912345678',
        'role': 'CASHIER',
        'active': true,
        'permissions': ['pos'],
      };
      final refused = http.Response(
        '{"ok":false,"error":"Not permitted for this account."}',
        403,
      );
      final rec = _Recorder()
        ..reply = (body) => body['action'] == 'me'
            ? http.Response(jsonEncode({'ok': true, 'user': row('w1')}), 200)
            : refused;
      final users = CloudUserRepository(_clientWith(rec));
      expect((await users.getById('w1'))!.permissions, ['pos']);
      expect(await users.getById('other'), isNull);
      // A server from before `me`: unknown, so the login screen.
      rec.reply = (_) => refused;
      expect(await users.getById('w1'), isNull);
    });

    test('a server refusal is shown, with no lookup (WEB-01)', () async {
      final actions = <String>[];
      final repo = serverThatDrops(
        booked: <String>{},
        actions: actions,
        refuse: true,
      );
      await expectLater(
        repo.saveSale(webSale('s-bad')),
        throwsA(
          isA<CloudApiException>()
              .having((e) => e.message, 'message', 'Invalid payment method.')
              .having((e) => e is CloudApiTimeoutException, 'timeout', false),
        ),
      );
      expect(actions, ['insert_sale']);
    });

    test(
      'saveSale surfaces a preserved inventory conflict from HTTP 409',
      () async {
        final rec = _Recorder()
          ..reply = (_) => http.Response(
            jsonEncode({
              'ok': false,
              'error': 'The sale was preserved, but its stock is conflicted.',
              'id': 's1',
              'inventory_status': 'CONFLICT',
              'conflict_ids': ['stock:i1:deduct'],
            }),
            409,
          );
        final repo = CloudSaleRepository(_clientWith(rec));
        final sale = Sale(
          id: 's1',
          receiptNumber: 'REC-20260101-0001',
          cashierId: 'u1',
          deviceId: 'dev-1',
          shiftId: 'sh1',
          subtotalMinorUnits: 45000,
          discountMinorUnits: 0,
          totalMinorUnits: 45000,
          amountPaidMinorUnits: 45000,
          changeMinorUnits: 0,
          createdAt: DateTime.parse('2026-01-01T09:00:00.000'),
          items: [
            SaleItem(
              id: 'i1',
              saleId: 's1',
              productId: 'p1',
              stockStoreId: 'store-1',
              productNameSnapshot: 'Sugar 50kg',
              unitPriceSnapshotMinorUnits: 45000,
              quantityText: '1',
              billingQuantityMilliunits: 1000,
              lineTotalMinorUnits: 45000,
            ),
          ],
        );
        await expectLater(
          repo.saveSale(sale),
          throwsA(
            isA<CloudInventoryConflictException>()
                .having((e) => e.saleId, 'saleId', 's1')
                .having((e) => e.inventoryStatus, 'inventoryStatus', 'CONFLICT')
                .having((e) => e.conflictIds, 'conflictIds', [
                  'stock:i1:deduct',
                ])
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.message, 'message', contains('preserved')),
          ),
        );
      },
    );

    test('saveSale refuses an unreconciled inventory response', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          '{"ok":true,"id":"s1","inventory_status":"UNRECONCILED"}',
          200,
        );
      final repo = CloudSaleRepository(_clientWith(rec));
      final sale = Sale(
        id: 's1',
        receiptNumber: 'REC-20260101-0001',
        cashierId: 'u1',
        deviceId: 'dev-1',
        shiftId: 'sh1',
        subtotalMinorUnits: 0,
        discountMinorUnits: 0,
        totalMinorUnits: 0,
        amountPaidMinorUnits: 0,
        changeMinorUnits: 0,
        createdAt: DateTime.parse('2026-01-01T09:00:00.000'),
        items: const [],
      );
      await expectLater(
        repo.saveSale(sale),
        throwsA(
          isA<CloudInventoryConflictException>().having(
            (e) => e.inventoryStatus,
            'inventoryStatus',
            'UNRECONCILED',
          ),
        ),
      );
    });

    test('nextReceiptNumber returns the server-issued number', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          '{"ok":true,"receipt_number":"REC-20260101-0007"}',
          200,
        );
      final repo = CloudSaleRepository(_clientWith(rec));
      expect(await repo.nextReceiptNumber(), 'REC-20260101-0007');
    });

    test('getSales rebuilds the hydrated Sale aggregate', () async {
      final row = saleRow(
        items: [
          {
            'id': 'i1',
            'sale_id': 's1',
            'product_id': 'p1',
            'product_name_snapshot': 'Sugar 50kg',
            'unit_price_snapshot_minor_units': 45000,
            'quantity_text': '1',
            'billing_quantity_milliunits': 1000,
            'line_discount_minor_units': 0,
            'line_total_minor_units': 45000,
            'notes': null,
          },
        ],
      );
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'sales': [row],
          }),
          200,
        );
      final repo = CloudSaleRepository(_clientWith(rec));
      final sales = await repo.getSales(searchQuery: ' sugar', status: 'ALL');
      expect(sales, hasLength(1));
      expect(sales.first.cashierName, 'owner');
      expect(sales.first.totalMinorUnits, 45000);
      expect(sales.first.items, hasLength(1));
      expect(sales.first.items.first.lineTotalMinorUnits, 45000);
      // 'ALL' status and blank-trimmed query behaviour: status ALL is dropped,
      // the trimmed query is forwarded lower-cased source untouched.
      expect(rec.body!.containsKey('status'), isFalse);
      expect(rec.body!['search_query'], 'sugar');
    });

    test('a month of more than 1000 sales comes in whole, each once', () async {
      final rows = [for (var i = 0; i < 1500; i++) saleRow()..['id'] = 's$i'];
      final rec = _Recorder()
        ..reply = (body) {
          final from = body['offset'] as int? ?? 0;
          // A sale rung up meanwhile pushes the pages one row further.
          final start = from == 0 ? 0 : from - 1;
          return http.Response(
            jsonEncode({
              'ok': true,
              'sales': rows.skip(start).take(1000).toList(),
            }),
            200,
          );
        };
      final sales = await CloudSaleRepository(_clientWith(rec)).getSales();
      expect(sales.map((s) => s.id), [for (var i = 0; i < 1500; i++) 's$i']);
    });

    // The server's `customer_id` is the TENANT; the debtor
    // of a loan sale is `credit_customer_id`.
    test('getSales maps the debtor from credit_customer_id', () async {
      final row = saleRow()
        ..['customer_id'] = '00000000-0000-0000-0000-00000000aaaa'
        ..['credit_customer_id'] = 'c-1'
        ..['payment_method'] = 'LOAN';
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'sales': [row],
          }),
          200,
        );
      final repo = CloudSaleRepository(_clientWith(rec));
      final sales = await repo.getSales(status: 'ALL');
      expect(sales.single.customerId, 'c-1');
    });

    test('getDashboardStats casts server numbers to int', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'stats': {
              'revenue': 120000,
              'sales_count': 3,
              'cash_revenue': 90000,
              'bank_revenue': 30000,
              'average_sale': 40000,
              'expected_cash': 90000,
              'is_shift_open': 1,
              'void_count': 0,
              'pending_void_requests': 2,
            },
          }),
          200,
        );
      final repo = CloudSaleRepository(_clientWith(rec));
      final stats = await repo.getDashboardStats();
      expect(stats['revenue'], 120000);
      expect(stats['revenue'], isA<int>());
      expect(stats['pending_void_requests'], 2);
      // Defaults to today's range when the caller passes none.
      expect(rec.body!['action'], 'dashboard_summary');
      expect(rec.body!['period_start'], isA<String>());
    });

    test(
      'getProductSalesSummary renames server keys to the native shape',
      () async {
        final rec = _Recorder()
          ..reply = (_) => http.Response(
            jsonEncode({
              'ok': true,
              'product_summary': [
                {
                  'product_name_snapshot': 'Sugar 50kg',
                  'qty': 1500,
                  'lines': 2,
                  'revenue': 67500,
                },
              ],
              'cashier_performance': [
                {'username': 'owner', 'total_sales': 2, 'total_revenue': 67500},
              ],
            }),
            200,
          );
        final repo = CloudSaleRepository(_clientWith(rec));
        final summary = await repo.getProductSalesSummary();
        expect(summary.first['product_name_snapshot'], 'Sugar 50kg');
        expect(summary.first['total_qty_milliunits'], 1500);
        expect(summary.first['line_count'], 2);
        expect(summary.first['total_revenue'], 67500);
        final perf = await repo.getCashierPerformance();
        expect(perf.first['username'], 'owner');
        expect(perf.first['total_revenue'], 67500);
      },
    );

    test(
      'getVoidedSalesForShift filters the local void-scoping rule',
      () async {
        final rows = [
          saleRow(id: 'a', voidedShiftId: 'sh1', status: 'VOIDED'),
          saleRow(
            id: 'b',
            voidedShiftId: null,
            shiftId: 'sh1',
            status: 'VOIDED',
          ),
          saleRow(
            id: 'c',
            voidedShiftId: 'sh2',
            shiftId: 'sh2',
            status: 'VOIDED',
          ),
        ];
        final rec = _Recorder()
          ..reply = (_) =>
              http.Response(jsonEncode({'ok': true, 'sales': rows}), 200);
        final repo = CloudSaleRepository(_clientWith(rec));
        final voids = await repo.getVoidedSalesForShift('sh1');
        expect(voids.map((s) => s.id).toSet(), {'a', 'b'});
        expect(rec.body!['status'], 'VOIDED');
      },
    );
  });


  group('CloudInventoryRepository', () {
    test(
      'createProductWithStock sends the selected image to pos-api',
      () async {
        final rec = _Recorder()
          ..reply = (_) => http.Response('{"ok":true,"product_id":"p1"}', 200);
        final repo = CloudInventoryRepository(_clientWith(rec));
        final product = Product(
          id: 'p1',
          name: 'Sugar 50kg',
          code: 'SGR50',
          unit: 'bag',
          sellingPriceMinorUnits: 45000,
          boughtPriceMinorUnits: 30000,
          imageData: 'aGVsbG8=',
          createdAt: DateTime.parse('2026-01-01T00:00:00.000'),
          updatedAt: DateTime.parse('2026-01-01T00:00:00.000'),
        );

        await repo.createProductWithStock(
          product: product,
          storeId: 'store-1',
          onHandMilliunits: 10000,
          reorderMilliunits: 2000,
        );

        expect(rec.body!['action'], 'create_inventory_product');
        final sent = rec.body!['product'] as Map<String, dynamic>;
        expect(sent['image_data'], 'aGVsbG8=');
        expect(sent['bought_price_minor_units'], 30000);
      },
    );
  });

  group('CloudStockOperationsRepository (web parity 2026-12-13)', () {
    Map<String, dynamic> aggregate(String status) => {
      'stock_operation': {
        'id': 'op-1',
        'kind': 'STOCKTAKE',
        'status': status,
        'store_id': 's1',
        'to_store_id': null,
        'notes': 'count',
        'created_by': 'u1',
        'created_at': '2026-12-13T05:00:00.000+00:00',
        'posted_at': status == 'POSTED'
            ? '2026-12-13T05:01:00.000+00:00'
            : null,
      },
      'stocktake_lines': [
        {
          'product_id': 'p1',
          'counted_milliunits': 12500,
          'system_milliunits': 10000,
        },
      ],
      'stock_movements': [
        if (status == 'POSTED')
          {
            'id': 'op-1:mv:0',
            'operation_id': 'op-1',
            'kind': 'STOCKTAKE_IN',
            'store_id': 's1',
            'product_id': 'p1',
            'quantity_milliunits': 2500,
            'occurred_at': '2026-12-13T05:01:00.000+00:00',
            'created_at': '2026-12-13T05:01:00.000+00:00',
            'status': 'APPLIED',
          },
      ],
    };

    test('adjust and transfer send the ledger actions', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({'ok': true, 'operation': aggregate('POSTED')}),
          200,
        );
      final repo = CloudStockOperationsRepository(_clientWith(rec));
      await repo.postAdjustment(
        storeId: 's1',
        productId: 'p1',
        deltaMilliunits: -3000,
        reason: 'Damaged',
        userId: 'ignored',
      );
      expect(rec.body!['action'], 'stock_adjust');
      expect(rec.body!['delta_milliunits'], -3000);
      expect(rec.body!['reason'], 'Damaged');
      expect(rec.body!.containsKey('user_id'), isFalse);

      await repo.transfer(
        fromStoreId: 's1',
        toStoreId: 's2',
        productId: 'p1',
        quantityMilliunits: 4000,
        userId: 'ignored',
      );
      expect(rec.body!['action'], 'stock_transfer');
      expect(rec.body!['to_store_id'], 's2');
      expect(rec.body!.containsKey('reason'), isFalse);
      await expectLater(
        repo.transfer(
          fromStoreId: 's1',
          toStoreId: 's1',
          productId: 'p1',
          quantityMilliunits: 1,
          userId: 'u',
        ),
        throwsException,
      );
    });

    test('stocktake start and confirm parse the aggregate', () async {
      final rec = _Recorder();
      final repo = CloudStockOperationsRepository(_clientWith(rec));
      rec.reply = (_) => http.Response(
        jsonEncode({'ok': true, 'operation': aggregate('DRAFT')}),
        200,
      );
      final draft = await repo.startStocktake(
        storeId: 's1',
        countedMilliunits: {'p1': 12500},
        userId: 'u1',
      );
      expect(rec.body!['action'], 'stocktake_start');
      expect(rec.body!['counted_milliunits'], {'p1': 12500});
      expect(draft.status, StockOperationStatus.draft);
      expect(draft.lines.single.deltaMilliunits, 2500);

      rec.reply = (_) => http.Response(
        jsonEncode({'ok': true, 'operation': aggregate('POSTED')}),
        200,
      );
      final posted = await repo.confirmStocktake(
        operationId: 'op-1',
        userId: 'u1',
      );
      expect(rec.body!['action'], 'stocktake_confirm');
      expect(posted.status, StockOperationStatus.posted);
      expect(posted.movements.single.signedDeltaMilliunits, 2500);
    });

    test('movements send an inclusive day range', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({'ok': true, 'movements': []}),
          200,
        );
      final repo = CloudStockOperationsRepository(_clientWith(rec));
      await repo.getMovements(
        productId: 'p1',
        to: DateTime(2026, 12, 13, 9),
      );
      expect(rec.body!['action'], 'list_stock_movements');
      expect(
        DateTime.parse(rec.body!['to'] as String).toLocal(),
        DateTime(2026, 12, 14),
      );
      expect(rec.body!.containsKey('store_id'), isFalse);
    });

    test('low stock maps products and store rows', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'items': [
              {
                'product': _product().toMap(),
                'stocks': [
                  {
                    'store_id': 's1',
                    'store_name': 'Main',
                    'on_hand_milliunits': 1000,
                    'reorder_milliunits': 5000,
                  },
                ],
              },
            ],
          }),
          200,
        );
      final items = await CloudStockOperationsRepository(
        _clientWith(rec),
      ).getLowStock();
      expect(items.single.product.id, 'p1');
      expect(items.single.stocks.single.storeName, 'Main');
    });
  });
  group('Cloud procurement repositories (web parity 2026-12-13)', () {
    final orderJson = {
      'id': 'po-1',
      'supplier_id': 'sup-1',
      'store_id': 's1',
      'status': 'PARTIALLY_RECEIVED',
      'notes': null,
      'created_by': 'u1',
      'created_at': '2026-12-13T05:00:00+00:00',
      'updated_at': '2026-12-13T05:00:00+00:00',
      'submitted_at': '2026-12-13T05:01:00+00:00',
      'cancelled_at': null,
      'completed_at': null,
      'lines': [
        {
          'id': 'l2',
          'order_id': 'po-1',
          'product_id': 'p2',
          'line_no': 2,
          'description': null,
          'ordered_milliunits': 1000,
          'received_milliunits': 0,
          'unit_cost_minor_units': 300,
        },
        {
          'id': 'l1',
          'order_id': 'po-1',
          'product_id': 'p1',
          'line_no': 1,
          'description': null,
          'ordered_milliunits': 2000,
          'received_milliunits': 1000,
          'unit_cost_minor_units': 500,
        },
      ],
    };

    test('suppliers: create, restating update, archive', () async {
      final rec = _Recorder()
        ..reply = (_) => http.Response(
          jsonEncode({
            'ok': true,
            'supplier': {
              'id': 'sup-1',
              'name': 'Acme',
              'phone': '0911',
              'archived_at': null,
              'created_by': 'u1',
              'created_at': '2026-12-13T05:00:00+00:00',
              'updated_at': '2026-12-13T05:00:00+00:00',
            },
          }),
          200,
        );
      final repo = CloudSupplierRepository(_clientWith(rec));
      final created = await repo.createSupplier(
        name: '  Acme ',
        phone: '0911',
        userId: 'ignored',
      );
      expect(rec.body!['action'], 'save_supplier');
      expect(rec.body!.containsKey('id'), isFalse);
      expect((rec.body!['supplier'] as Map)['name'], 'Acme');
      expect(created.name, 'Acme');
      expect(created.createdAt.isUtc, isFalse);

      await repo.updateSupplier(id: 'sup-1', phone: '1', userId: 'u');
      final sent = rec.body!['supplier'] as Map;
      expect(rec.body!['id'], 'sup-1');
      expect(sent.containsKey('name'), isFalse);
      expect(sent.containsKey('email'), isTrue);

      await repo.archiveSupplier(id: 'sup-1', userId: 'u');
      expect(rec.body!['action'], 'set_supplier_archived');
      expect(rec.body!['archived'], isTrue);
      await expectLater(
        repo.createSupplier(name: ' ', userId: 'u'),
        throwsA(isA<Exception>()),
      );
    });

    test('purchase orders: hydrate lines in order, send line inputs',
        () async {
      final rec = _Recorder()
        ..reply = (_) =>
            http.Response(jsonEncode({'ok': true, 'order': orderJson}), 200);
      final repo = CloudPurchaseOrderRepository(_clientWith(rec));
      final order = await repo.createOrder(
        supplierId: 'sup-1',
        storeId: 's1',
        lines: const [
          PurchaseOrderLineInput(
            productId: 'p1',
            orderedMilliunits: 2000,
            unitCostMinorUnits: 500,
          ),
        ],
        userId: 'u',
      );
      expect(rec.body!['action'], 'save_purchase_order');
      expect((rec.body!['lines'] as List).single, {
        'product_id': 'p1',
        'ordered_milliunits': 2000,
        'unit_cost_minor_units': 500,
      });
      expect(order.status, PurchaseOrderStatus.partiallyReceived);
      expect(order.lines.map((l) => l.id), ['l1', 'l2']);
      expect(order.totalMinorUnits, 1300);

      await repo.updateDraftOrder(id: 'po-1', notes: 'x', userId: 'u');
      expect(rec.body!['id'], 'po-1');
      expect(rec.body!.containsKey('lines'), isFalse);

      await repo.cancelOrder(id: 'po-1', reason: 'late', userId: 'u');
      expect(rec.body!['action'], 'cancel_purchase_order');
      expect(rec.body!['reason'], 'late');

      rec.reply = (_) => http.Response(
        jsonEncode({
          'ok': true,
          'orders': [orderJson],
        }),
        200,
      );
      await repo.getOrders(status: PurchaseOrderStatus.partiallyReceived);
      expect(rec.body!['status'], 'PARTIALLY_RECEIVED');
    });

    test('receipts and direct purchases post with idempotency keys',
        () async {
      final rec = _Recorder()
        ..reply = (body) => http.Response(
          jsonEncode(
            body['action'] == 'post_purchase_receipt'
                ? {
                    'ok': true,
                    'receipt': {
                      'id': 'rcpt-1',
                      'order_id': 'po-1',
                      'store_id': 's1',
                      'received_by': 'u1',
                      'received_at': '2026-12-13T05:02:00+00:00',
                      'lines': [
                        {
                          'id': 'rl1',
                          'receipt_id': 'rcpt-1',
                          'order_line_id': 'l1',
                          'product_id': 'p1',
                          'quantity_milliunits': 1000,
                          'unit_cost_minor_units': 500,
                        },
                      ],
                    },
                  }
                : {
                    'ok': true,
                    'purchase': {
                      'id': body['purchase_id'],
                      'store_id': 's1',
                      'payment_method': 'CASH',
                      'status': 'POSTED',
                      'purchased_by': 'u1',
                      'purchased_at': '2026-12-13T05:03:00+00:00',
                      'created_at': '2026-12-13T05:03:00+00:00',
                      'lines': [
                        {
                          'id': 'dl1',
                          'purchase_id': body['purchase_id'],
                          'line_no': 1,
                          'product_id': 'p1',
                          'product_name': 'Sugar',
                          'unit': 'bag',
                          'quantity_milliunits': 2000,
                          'unit_cost_minor_units': 1000,
                          'unit_factor_milliunits': 1000,
                        },
                      ],
                    },
                  },
          ),
          200,
        );
      final client = _clientWith(rec);
      final receipt = await CloudPurchaseReceiptRepository(client).postReceipt(
        orderId: 'po-1',
        storeId: 's1',
        lines: const [
          ReceiptLineInput(orderLineId: 'l1', quantityMilliunits: 1000),
        ],
        userId: 'u',
      );
      expect(rec.body!['action'], 'post_purchase_receipt');
      expect(rec.body!.containsKey('receipt_id'), isFalse);
      expect(receipt.lines.single.orderLineId, 'l1');

      final purchases = CloudDirectPurchaseRepository(client);
      final purchase = await purchases.createPurchase(
        storeId: 's1',
        paymentMethod: 'CASH',
        lines: const [
          DirectPurchaseLineInput(
            productId: 'p1',
            quantityMilliunits: 2000,
            unitCostMinorUnits: 1000,
          ),
        ],
        userId: 'u',
      );
      expect(rec.body!['action'], 'create_direct_purchase');
      expect(rec.body!['purchase_id'], isA<String>());
      expect(purchase.id, rec.body!['purchase_id']);
      expect(purchase.totalMinorUnits, 2000);
      final recovery = await purchases.recoverPendingPurchases();
      expect(recovery.pending, isEmpty);
    });

    test('lastUnitCostPerSmallestUnitMm parses the cost_mm action',
        () async {
      final rec = _Recorder()
        ..reply = (body) => http.Response(
          jsonEncode({
            'ok': true,
            'cost_mm': body['product_id'] == 'p-none' ? null : 10833333,
          }),
          200,
        );
      final repo = CloudDirectPurchaseRepository(_clientWith(rec));

      expect(await repo.lastUnitCostPerSmallestUnitMm('p1'), 10833333);
      expect(rec.body!['action'], 'last_purchase_cost');
      expect(rec.body!['product_id'], 'p1');

      expect(await repo.lastUnitCostPerSmallestUnitMm('p-none'), isNull);
      expect(rec.body!['product_id'], 'p-none');
    });
  });
}
