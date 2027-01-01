import 'dart:convert';

import 'package:cryptography/cryptography.dart' as cryptography;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_core/pos_core.dart';
import 'package:wholesale_pos_app/core/sync/sync_service.dart';

/// Derives a credential exactly the way `pos-api` does for a browser account:
/// PBKDF2-HMAC-SHA256 over the DECODED salt bytes, stored as
/// `<iterations>$<base64>`.
Future<String> cloudCredential(
  String password,
  List<int> saltBytes, {
  int iterations = 2000,
}) async {
  final algorithm = cryptography.Pbkdf2(
    macAlgorithm: cryptography.Hmac(cryptography.Sha256()),
    iterations: iterations,
    bits: 256,
  );
  final key = await algorithm.deriveKey(
    secretKey: cryptography.SecretKey(utf8.encode(password)),
    nonce: saltBytes,
  );
  final bytes = await key.extractBytes();
  return '$iterations\$${base64.encode(bytes)}';
}

/// Backend double that serves pre-loaded rows one table at a time.
///
/// It paginates exactly like the gateway: the cursor is `{received_at, id}`
/// where `id` is the index of the last row served, and `has_more` is true while
/// rows remain. That makes the client's paging and cursor bookkeeping testable
/// without a network.
class PagingBackend implements SyncBackend {
  final Map<String, List<Map<String, dynamic>>> rows;
  final List<List<String>?> requestedTables = [];
  int pullCalls = 0;

  PagingBackend(this.rows);

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome(acked: entries.map((e) => e.id).toSet());

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    pullCalls++;
    requestedTables.add(tables);
    final table = tables!.single;
    final all = rows[table] ?? const <Map<String, dynamic>>[];
    final start = cursor == null ? 0 : int.parse(cursor['id']!);
    final page = all.skip(start).take(limit).toList();
    if (page.isEmpty) return const SyncPullResult.empty();
    final served = start + page.length;
    return SyncPullResult(
      changes: {table: page},
      nextCursor: {'received_at': 'stamp-$served', 'id': '$served'},
      hasMore: served < all.length,
    );
  }
}

/// Backend double that answers one scripted page per call and records the
/// cursor it was handed, so tests can prove the puller round-trips opaque
/// cursor shapes (like `{received_at, k:{…}}`) without flattening them.
class _KeysetCursorBackend implements SyncBackend {
  final SyncPullResult Function(Map<String, dynamic>?, String table) onPull;
  final Map<String, List<Map<String, dynamic>?>> _calls = {};

  _KeysetCursorBackend({required this.onPull});

  List<Map<String, dynamic>?> callsFor(String table) =>
      _calls[table] ?? const [];

  @override
  bool get isConfigured => true;

  @override
  Future<SyncPushOutcome> push(List<SyncOutboxEntry> entries) async =>
      SyncPushOutcome(acked: entries.map((e) => e.id).toSet());

  @override
  Future<SyncPullResult> pull({
    Map<String, dynamic>? cursor,
    int limit = 1000,
    List<String>? tables,
  }) async {
    final table = tables!.single;
    _calls.putIfAbsent(table, () => []).add(cursor);
    return onPull(cursor, table);
  }
}

Map<String, dynamic> cloudUser({
  String id = 'user-1',
  String username = '0700000001',
  String role = 'CASHIER',
  bool active = true,
  bool isDemo = false,
  String? pwSalt,
  String? pwHash,
  List<String> permissions = const ['pos'],
}) => {
  'id': id,
  'username': username,
  'role': role,
  'active': active,
  'pw_salt': pwSalt ?? 'salt-$id',
  'pw_hash': pwHash ?? 'hash-$id',
  'permissions': permissions,
  'is_demo': isDemo,
  'deleted_at': null,
  'created_at': '2026-10-28T08:00:00+00:00',
};

Map<String, dynamic> cloudShift({
  String id = 'shift-1',
  String cashierId = 'user-1',
  String deviceId = 'device-1',
  String status = 'CLOSED',
}) => {
  'id': id,
  'cashier_id': cashierId,
  'device_id': deviceId,
  'opening_cash_minor_units': 100000,
  'closing_cash_minor_units': null,
  'expected_cash_minor_units': null,
  'status': status,
  'opened_at': '2026-10-28T08:00:00+00:00',
  'closed_at': null,
};

Map<String, dynamic> cloudSale({
  String id = 'sale-1',
  String receipt = 'REC-20261028-0001',
  String cashierId = 'user-1',
  String deviceId = 'device-1',
  String shiftId = 'shift-1',
  String status = 'COMPLETED',
  String? voidReason,
  String createdAt = '2026-10-28T10:15:00+00:00',
}) => {
  'id': id,
  'receipt_number': receipt,
  'cashier_id': cashierId,
  'device_id': deviceId,
  'shift_id': shiftId,
  'customer_name': null,
  'payment_method': 'CASH',
  'subtotal_minor_units': 500,
  'discount_minor_units': 0,
  'total_minor_units': 500,
  'amount_paid_minor_units': 500,
  'change_minor_units': 0,
  'status': status,
  'void_reason': voidReason,
  'voided_at': status == 'VOIDED' ? '2026-10-28T11:00:00+00:00' : null,
  'voided_by': null,
  'voided_shift_id': null,
  'created_at': createdAt,
};

Map<String, dynamic> cloudItem({
  String id = 'item-1',
  String saleId = 'sale-1',
}) => {
  'id': id,
  'sale_id': saleId,
  'product_id': 'product-1',
  'product_name_snapshot': 'Sugar 1kg',
  'unit_price_snapshot_minor_units': 250,
  'quantity_text': '2',
  'billing_quantity_milliunits': null,
  'line_discount_minor_units': 0,
  'line_total_minor_units': 500,
  'notes': null,
};

SyncPullResult pageOf(String table, List<Map<String, dynamic>> rows) =>
    SyncPullResult(changes: {table: rows});

/// Seeds the reference rows a pre-existing LOCAL sale needs, so tests can put
/// one in place before a pull arrives.
Future<void> seedLocalSale(
  Database db, {
  required String saleId,
  required String receipt,
  String shiftStatus = 'CLOSED',
}) async {
  await db.insert('users', {
    'id': 'local-user',
    'username': '0711111111',
    'password_hash': 'pbkdf2-sha256\$v=1\$i=1000\$abc',
    'salt': 'localsalt',
    'role': 'OWNER',
    'is_active': 1,
    'permissions': '[]',
    'is_demo': 0,
    'deleted_at': null,
    'created_at': DateTime.now().toIso8601String(),
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
  await db.insert('devices', {
    'id': 'local-device',
    'name': 'Local',
    'platform': 'windows',
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
  await db.insert('shifts', {
    'id': 'local-shift',
    'cashier_id': 'local-user',
    'opening_cash_minor_units': 0,
    'closing_cash_minor_units': null,
    'expected_cash_minor_units': null,
    'status': shiftStatus,
    'opened_at': DateTime.now().toIso8601String(),
    'closed_at': null,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);
  await db.insert('sales', {
    'id': saleId,
    'receipt_number': receipt,
    'cashier_id': 'local-user',
    'device_id': 'local-device',
    'shift_id': 'local-shift',
    'payment_method': 'CASH',
    'subtotal_minor_units': 100,
    'discount_minor_units': 0,
    'total_minor_units': 100,
    'amount_paid_minor_units': 100,
    'change_minor_units': 0,
    'status': 'COMPLETED',
    'created_at': DateTime.now().toIso8601String(),
  });
}

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    // A new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
  });

  tearDown(() async {
    await db.close();
  });

  group('SyncPullApplier', () {
    test('lands a sale from another device with its foreign keys', () async {
      final applier = SyncPullApplier(db);

      await applier.apply(pageOf('users', [cloudUser()]));
      await applier.apply(pageOf('shifts', [cloudShift(status: 'CLOSED')]));
      final report = await applier.apply(pageOf('sales', [cloudSale()]));
      await applier.apply(pageOf('sale_items', [cloudItem()]));

      expect(report.sales, 1);
      expect(report.skipped, 0);

      final sale = (await db.query('sales')).single;
      expect(sale['cashier_id'], 'user-1');
      expect(sale['device_id'], 'device-1');
      expect((await db.query('devices')).single['id'], 'device-1');
      expect((await db.query('sale_items')).single['sale_id'], 'sale-1');

      // Local writes use local time with no zone suffix; a raw UTC string would
      // shift an evening sale into the wrong day for the date filters.
      expect(
        sale['created_at'],
        DateTime.parse('2026-10-28T10:15:00+00:00').toLocal().toIso8601String(),
      );
      expect('${sale['created_at']}'.contains('+'), isFalse);
    });

    test('the cloud corrects the day of a sale made with a wrong clock', () async {
      await seedLocalSale(db, saleId: 'sale-1', receipt: 'R-1');
      await SyncPullApplier(
        db,
      ).apply(pageOf('sales', [cloudSale()..['edit_count'] = 0]));

      expect(
        (await db.query('sales')).single['created_at'],
        DateTime.parse('2026-10-28T10:15:00+00:00').toLocal().toIso8601String(),
      );
    });

    test('lands a picklist line with its unit and price', () async {
      final applier = SyncPullApplier(db);

      await applier.apply(
        pageOf('picklists', [
          {
            'id': 'pl-1',
            'customer_name': 'Aymen',
            'status': 'PENDING',
            'created_by': 'user-1',
            'created_at': '2026-11-06T08:00:00+00:00',
            'updated_at': '2026-11-06T08:00:00+00:00',
          },
        ]),
      );
      await applier.apply(
        pageOf('picklist_items', [
          {
            'id': 'pi-1',
            'picklist_id': 'pl-1',
            'product_name': 'Sugar',
            'requested_qty': 5,
            'taken_qty': 0,
            'unit': 'Karton',
            'unit_price_minor_units': 4550,
            'line_total_minor_units': 22750,
            'updated_at': '2026-11-06T08:00:00+00:00',
          },
        ]),
      );

      final item = (await db.query('picklist_items')).single;
      expect(item['unit'], 'Karton');
      expect(item['unit_price_minor_units'], 4550);
      expect(item['line_total_minor_units'], 22750);
    });

    test('lands a soft-delete tombstone on a picklist and its lines', () async {
      final applier = SyncPullApplier(db);

      await applier.apply(
        pageOf('picklists', [
          {
            'id': 'pl-1',
            'customer_name': 'Aymen',
            'status': 'PENDING',
            'created_by': 'user-1',
            'created_at': '2026-11-06T08:00:00+00:00',
            'updated_at': '2026-11-11T09:00:00+00:00',
            'deleted_at': '2026-11-11T09:00:00+00:00',
          },
        ]),
      );
      await applier.apply(
        pageOf('picklist_items', [
          {
            'id': 'pi-1',
            'picklist_id': 'pl-1',
            'product_name': 'Sugar',
            'requested_qty': 5,
            'taken_qty': 0,
            'unit': 'Karton',
            'unit_price_minor_units': 4550,
            'line_total_minor_units': 22750,
            'updated_at': '2026-11-11T09:00:00+00:00',
            'deleted_at': '2026-11-11T09:00:00+00:00',
          },
        ]),
      );

      final header = (await db.query('picklists')).single;
      expect(header['deleted_at'], isNotNull);
      final item = (await db.query('picklist_items')).single;
      expect(item['deleted_at'], isNotNull);

      // The queue and fill screen never surface a tombstoned row.
      final repository = SqflitePicklistRepository(db);
      expect(await repository.getPicklists(), isEmpty);
      expect(await repository.getItems('pl-1'), isEmpty);
    });

    test('carries the account credential so the account can sign in', () async {
      await SyncPullApplier(db).apply(pageOf('users', [cloudUser()]));

      final user = (await db.query('users')).single;
      // The web POS hash lives in its own pair: it is a different format, and a
      // password set on this PC must not be silently overwritten by a pull.
      expect(user['password_hash'], SyncPullApplier.cloudAccountMarker);
      expect(user['cloud_pw_hash'], 'hash-user-1');
      expect(user['cloud_pw_salt'], 'salt-user-1');
      expect(user['permissions'], '["pos"]');
    });

    test('accepts the browser password for an account created on the web', () async {
      // An account added in the PWA: hashed by `pos-api` over the decoded salt
      // bytes. Before this it could never sign in on a till.
      const password = 'browser-password-1';
      final saltBytes = List<int>.generate(16, (i) => i * 7 % 256);
      await SyncPullApplier(db).apply(
        pageOf('users', [
          cloudUser(
            pwSalt: base64.encode(saltBytes),
            pwHash: await cloudCredential(password, saltBytes),
          ),
        ]),
      );

      final repository = SqfliteUserRepository(db);
      final signedIn = await repository.authenticate('0700000001', password);
      expect(signedIn, isNotNull);
      expect(signedIn!.role, 'CASHIER');
      expect(await repository.authenticate('0700000001', 'wrong-one'), isNull);
    });

    test('a new password in the cloud ends the old one on this device', () async {
      final repository = SqfliteUserRepository(db);
      final saltBytes = List<int>.generate(16, (i) => i + 1);
      Future<void> pull(String password) async => SyncPullApplier(db).apply(
        pageOf('users', [
          cloudUser(
            pwSalt: base64.encode(saltBytes),
            pwHash: await cloudCredential(password, saltBytes),
          ),
        ]),
      );
      Future<bool> opens(String password) async =>
          await repository.authenticate('0700000001', password) != null;

      await pull('first-password');
      // What a password change on this device leaves behind.
      await db.update('users', {
        'password_hash': await cloudCredential('first-password', saltBytes),
        'salt': base64.encode(saltBytes),
      });
      await pull('first-password');
      expect(
        (await db.query('users')).single['password_hash'],
        isNot(SyncPullApplier.cloudAccountMarker),
        reason: 'the same password again changes nothing',
      );

      await pull('second-password');
      expect(await opens('first-password'), isFalse);
      expect(await opens('second-password'), isTrue);
    });

    test('a page asked for before a password change keeps the new one', () async {
      final page = pageOf('users', [cloudUser(role: 'OWNER')]);
      await SyncPullApplier(db).apply(pageOf('users', [cloudUser()]));
      final before = await SyncPullApplier.passwordsNow(db);
      await db.update('users', {
        'password_hash': 'changed-here',
        'cloud_pw_hash': null,
      });
      await SyncPullApplier(db, passwordsBefore: before).apply(page);
      final user = (await db.query('users')).single;
      expect(user['password_hash'], 'changed-here');
      expect(user['cloud_pw_hash'], isNull);
      expect(user['role'], 'OWNER', reason: 'the rest of the row is taken');
    });

    test('merges the web demo credential onto this till\'s demo login', () async {
      // Every install seeds its own `demo` row; the browser seeds one too. Two
      // rows would mean the owner's browser password cannot open the demo here.
      await db.insert('users', {
        'id': 'local-demo',
        'username': 'demo',
        'password_hash': 'pbkdf2-sha256\$v=1\$i=2000\$never-matches',
        'salt': 'localdemo',
        'role': 'CASHIER',
        'is_active': 1,
        'permissions': '["pos"]',
        'is_demo': 1,
        'deleted_at': null,
        'created_at': DateTime.now().toIso8601String(),
      });

      const password = 'browser-demo-pw';
      final saltBytes = List<int>.generate(16, (i) => 200 - i);
      await SyncPullApplier(db).apply(
        pageOf('users', [
          cloudUser(
            id: 'cloud-demo',
            username: 'demo',
            isDemo: true,
            pwSalt: base64.encode(saltBytes),
            pwHash: await cloudCredential(password, saltBytes),
          ),
        ]),
      );

      final rows = await db.query('users');
      expect(rows, hasLength(1), reason: 'one demo login, not a demo# copy');
      expect(rows.single['id'], 'local-demo');
      expect(rows.single['cloud_pw_hash'], isNotNull);

      final signedIn = await SqfliteUserRepository(db)
          .authenticate('demo', password);
      expect(signedIn, isNotNull);
    });

    test('is idempotent: replaying the same page writes nothing', () async {
      final applier = SyncPullApplier(db);
      await applier.apply(pageOf('users', [cloudUser()]));
      await applier.apply(pageOf('shifts', [cloudShift()]));
      await applier.apply(pageOf('sales', [cloudSale()]));

      final replay = await applier.apply(pageOf('sales', [cloudSale()]));

      expect(replay.sales, 0);
      expect(await db.query('sales'), hasLength(1));
    });

    test('keeps a sale whose receipt number this till already used', () async {
      await seedLocalSale(db, saleId: 'local-sale', receipt: 'REC-1');

      final applier = SyncPullApplier(db);
      await applier.apply(pageOf('users', [cloudUser()]));
      await applier.apply(pageOf('shifts', [cloudShift()]));
      final report = await applier.apply(
        pageOf('sales', [cloudSale(receipt: 'REC-1')]),
      );

      expect(report.sales, 1);
      final receipts = (await db.query(
        'sales',
        columns: ['receipt_number'],
        orderBy: 'id ASC',
      )).map((r) => r['receipt_number']).toList();
      expect(receipts, contains('REC-1'));
      expect(receipts, contains('REC-1#device-1'));
      expect(await db.query('sales'), hasLength(2));
    });

    test('merges a local open shift into the cloud open shift on fresh sync', () async {
      await seedLocalSale(
        db,
        saleId: 'local-sale',
        receipt: 'REC-L',
        shiftStatus: 'OPEN',
      );
      await db.insert('cash_movements', {
        'id': 'local-cm',
        'shift_id': 'local-shift',
        'type': 'CREDIT',
        'amount_minor_units': 5000,
        'reason': 'Float',
        'created_at': DateTime.now().toIso8601String(),
        'user_id': 'local-user',
      });
      // A sale voided against the local shift exercises voided_shift_id merge.
      await db.insert('sales', {
        'id': 'voided-sale',
        'receipt_number': 'REC-V',
        'cashier_id': 'local-user',
        'device_id': 'local-device',
        'shift_id': 'local-shift',
        'payment_method': 'CASH',
        'subtotal_minor_units': 100,
        'discount_minor_units': 0,
        'total_minor_units': 100,
        'amount_paid_minor_units': 100,
        'change_minor_units': 0,
        'status': 'VOIDED',
        'voided_shift_id': 'local-shift',
        'created_at': DateTime.now().toIso8601String(),
      });

      final report = await SyncPullApplier(db).apply(
        pageOf('shifts', [cloudShift(id: 'cloud-shift', status: 'OPEN')]),
      );

      expect(report.shifts, 1);
      // The local empty/open shift was merged away.
      expect(
        await db.query('shifts', where: 'id = ?', whereArgs: ['local-shift']),
        isEmpty,
      );
      // The cloud shift is now the one true OPEN drawer.
      final cloud = (await db.query(
        'shifts',
        where: 'id = ?',
        whereArgs: ['cloud-shift'],
      )).single;
      expect(cloud['status'], 'OPEN');
      expect(await db.query('shifts', where: "status = 'OPEN'"), hasLength(1));
      // Sales and cash movements moved to the cloud shift.
      final sale = (await db.query(
        'sales',
        where: 'id = ?',
        whereArgs: ['local-sale'],
      )).single;
      expect(sale['shift_id'], 'cloud-shift');
      final voided = (await db.query(
        'sales',
        where: 'id = ?',
        whereArgs: ['voided-sale'],
      )).single;
      expect(voided['shift_id'], 'cloud-shift');
      expect(voided['voided_shift_id'], 'cloud-shift');
      final movement = (await db.query(
        'cash_movements',
        where: 'id = ?',
        whereArgs: ['local-cm'],
      )).single;
      expect(movement['shift_id'], 'cloud-shift');
    });

    test('a CLOSED shift arriving without a closing count is filled in', () async {
      // The cloud can send a closed shift with no figure (a till closed while
      // its outbox row carried none). Reports sum that column, so a null would
      // remove the whole session from the day's totals.
      await SyncPullApplier(db)
          .apply(pageOf('shifts', [cloudShift(id: 'cloud-shift')]));

      final shift = (await db.query(
        'shifts',
        where: 'id = ?',
        whereArgs: ['cloud-shift'],
      )).single;
      expect(shift['status'], 'CLOSED');
      // Falls back to the figure the cloud does have, then to zero.
      expect(shift['closing_cash_minor_units'], 0);
      expect(shift['closed_at'], isNotNull);
    });

    test('closing a drawer elsewhere keeps this till\'s own count', () async {
      await seedLocalSale(
        db,
        saleId: 'local-sale',
        receipt: 'REC-L',
        shiftStatus: 'OPEN',
      );
      // This register already counted its drawer.
      await db.update(
        'shifts',
        {'closing_cash_minor_units': 12345},
        where: 'id = ?',
        whereArgs: ['local-shift'],
      );

      await SyncPullApplier(db)
          .apply(pageOf('shifts', [cloudShift(id: 'local-shift')]));

      final shift = (await db.query(
        'shifts',
        where: 'id = ?',
        whereArgs: ['local-shift'],
      )).single;
      expect(shift['status'], 'CLOSED');
      expect(shift['closing_cash_minor_units'], 12345);
    });

    test('a void decided on another device reaches this one', () async {
      await seedLocalSale(db, saleId: 'local-sale', receipt: 'REC-L');
      final applier = SyncPullApplier(db);

      await applier.apply(
        pageOf('sales', [
          cloudSale(id: 'local-sale', status: 'VOIDED', voidReason: 'Damaged'),
        ]),
      );

      final sale = (await db.query(
        'sales',
        where: 'id = ?',
        whereArgs: ['local-sale'],
      )).single;
      expect(sale['status'], 'VOIDED');
      expect(sale['void_reason'], 'Damaged');
    });

    // The cloud can only void a sale it has: the answer to the push was lost.
    // Ignoring it left the sale paid on this till alone (Dec 25).
    test('a void lands though the sale is still queued here', () async {
      await seedLocalSale(db, saleId: 'local-sale', receipt: 'REC-L');
      await db.insert('sync_outbox', {
        'id': 'outbox-1',
        'entity_type': 'sale',
        'entity_id': 'local-sale',
        'operation': 'UPSERT',
        'payload': '{}',
        'created_at': DateTime.now().toIso8601String(),
        'synced_at': null,
      });

      await SyncPullApplier(db).apply(
        pageOf('sales', [
          cloudSale(id: 'local-sale', status: 'VOIDED', voidReason: 'Remote'),
        ]),
      );

      final sale = (await db.query(
        'sales',
        where: 'id = ?',
        whereArgs: ['local-sale'],
      )).single;
      expect(sale['status'], 'VOIDED');
    });

    test('lands a sale whose cashier and drawer exist only elsewhere', () async {
      // A cashier created on another till is never uploaded, so this device has
      // no such user; the cloud also mints the drawer when it applies a push.
      // All three of a sale's foreign keys are NOT NULL, so an unresolved one
      // used to make SQLite refuse the row and the sale vanished silently.
      final report = await SyncPullApplier(db).apply(
        pageOf('sales', [
          cloudSale(cashierId: 'till-only-user', shiftId: 'far-shift'),
        ]),
      );

      expect(report.sales, 1);
      expect(report.skipped, 0);

      final sale = (await db.query('sales')).single;
      expect(sale['cashier_id'], 'till-only-user');
      expect(sale['shift_id'], 'far-shift');
      expect(sale['device_id'], 'device-1');

      // The placeholder resolves the key but is inert: hidden from the Users
      // screen, inactive, and unable to sign in.
      final cashier = (await db.query(
        'users',
        where: 'id = ?',
        whereArgs: ['till-only-user'],
      )).single;
      expect(cashier['is_active'], 0);
      expect(cashier['deleted_at'], isNotNull);
      expect(await SqfliteUserRepository(db).getAllUsers(), isEmpty);

      final drawer = (await db.query(
        'shifts',
        where: 'id = ?',
        whereArgs: ['far-shift'],
      )).single;
      expect(drawer['status'], 'CLOSED');
    });

    test('a pulled drawer names its cashier even when the account is new', () async {
      // The drawer's cashier used to be copied verbatim (or written as an empty
      // string), so a shift whose operator this device had never seen left the
      // audit trail blank. The placeholder resolves the key and stays inert.
      final report = await SyncPullApplier(db)
          .apply(pageOf('shifts', [cloudShift(cashierId: 'till-only-user')]));
      expect(report.shifts, 1);

      final shift = (await db.query('shifts')).single;
      expect(shift['cashier_id'], 'till-only-user');
      final cashier = (await db.query(
        'users',
        where: 'id = ?',
        whereArgs: ['till-only-user'],
      )).single;
      expect(cashier['is_active'], 0);
      expect(cashier['deleted_at'], isNotNull);
    });

    test('a drawer closed in the cloud closes this one too', () async {
      await seedLocalSale(
        db,
        saleId: 'local-sale',
        receipt: 'REC-L',
        shiftStatus: 'CLOSED',
      );
      final applier = SyncPullApplier(db);

      // Pulled while another register still had it open: it lands as the only
      // OPEN row here, so this till could never start its own drawer again.
      await applier.apply(
        pageOf('shifts', [cloudShift(id: 'cloud-shift', status: 'OPEN')]),
      );
      expect(await db.query('shifts', where: "status = 'OPEN'"), hasLength(1));

      await applier.apply(
        pageOf('shifts', [
          {
            ...cloudShift(id: 'cloud-shift', status: 'CLOSED'),
            'closing_cash_minor_units': 90000,
            'expected_cash_minor_units': 95000,
            'closed_at': '2026-10-28T18:00:00+00:00',
          },
        ]),
      );

      final closed = (await db.query(
        'shifts',
        where: 'id = ?',
        whereArgs: ['cloud-shift'],
      )).single;
      expect(closed['status'], 'CLOSED');
      expect(closed['closing_cash_minor_units'], 90000);
      expect(closed['expected_cash_minor_units'], 95000);
      expect(closed['closed_at'], isNotNull);
      expect(
        await db.query('shifts', where: "status = 'OPEN'"),
        isEmpty,
        reason: 'the register can open a drawer again',
      );
    });

    test('a stale completed page never un-voids a sale', () async {
      await seedLocalSale(db, saleId: 'local-sale', receipt: 'REC-L');
      final applier = SyncPullApplier(db);

      await applier.apply(
        pageOf('sales', [
          cloudSale(id: 'local-sale', status: 'VOIDED', voidReason: 'Damaged'),
        ]),
      );
      // A page that was read before the void: the money must not reappear.
      await applier.apply(pageOf('sales', [cloudSale(id: 'local-sale')]));

      final sale = (await db.query(
        'sales',
        where: 'id = ?',
        whereArgs: ['local-sale'],
      )).single;
      expect(sale['status'], 'VOIDED');
      expect(sale['void_reason'], 'Damaged');
    });

    test('honours a cashier switched off in the browser', () async {
      const password = 'browser-password-2';
      final saltBytes = List<int>.generate(16, (i) => i + 3);
      final pwSalt = base64.encode(saltBytes);
      final pwHash = await cloudCredential(password, saltBytes);
      final applier = SyncPullApplier(db);
      final repository = SqfliteUserRepository(db);

      await applier.apply(
        pageOf('users', [cloudUser(pwSalt: pwSalt, pwHash: pwHash)]),
      );
      expect(await repository.authenticate('0700000001', password), isNotNull);

      // The tick list follows the browser too.
      await applier.apply(
        pageOf('users', [
          cloudUser(
            permissions: const ['pos', 'reports'],
            pwSalt: pwSalt,
            pwHash: pwHash,
          ),
        ]),
      );
      final reticked = (await db.query('users')).single;
      expect(reticked['permissions'], '["pos","reports"]');

      await applier.apply(
        pageOf('users', [
          cloudUser(active: false, pwSalt: pwSalt, pwHash: pwHash),
        ]),
      );
      expect(await repository.authenticate('0700000001', password), isNull);
    });

    test('a void request decided in the browser stops pending here', () async {
      await seedLocalSale(db, saleId: 'local-sale', receipt: 'REC-L');
      await db.insert('void_requests', {
        'id': 'vr-1',
        'sale_id': 'local-sale',
        'requested_by': 'local-user',
        'reason': 'Damaged',
        'status': 'PENDING',
        'created_at': DateTime.now().toIso8601String(),
      });

      await SyncPullApplier(db).apply(
        pageOf('void_requests', [
          {
            'id': 'vr-1',
            'sale_id': 'local-sale',
            'requested_by': 'local-user',
            'reason': 'Damaged',
            'status': 'REJECTED',
            'created_at': '2026-10-28T10:00:00+00:00',
            'decided_by': 'user-1',
            'decided_at': '2026-10-28T11:00:00+00:00',
          },
        ]),
      );

      final request = (await db.query('void_requests')).single;
      expect(request['status'], 'REJECTED');
      expect(request['decided_by'], 'user-1');
      // The deciding account is unknown to this till; the FK still resolves.
      expect(
        await db.query('users', where: 'id = ?', whereArgs: ['user-1']),
        hasLength(1),
      );
    });

    test('two people asked to void: the first one stands, also here', () async {
      await seedLocalSale(db, saleId: 'local-sale', receipt: 'REC-L');
      final now = DateTime.now().toIso8601String();
      await db.insert('void_requests', {
        'id': 'vr-1',
        'sale_id': 'local-sale',
        'requested_by': 'local-user',
        'reason': 'Damaged',
        'status': 'PENDING',
        'created_at': now,
      });
      // Our own request has not left this device yet.
      await db.insert('sync_outbox', {
        'entity_type': 'void_request',
        'entity_id': 'vr-1',
        'operation': 'UPSERT',
        'payload': '{}',
        'created_at': now,
      });

      await SyncPullApplier(db).apply(
        pageOf('void_requests', [
          {
            'id': 'vr-1',
            'sale_id': 'local-sale',
            'requested_by': 'user-1',
            'reason': 'Customer left',
            'status': 'PENDING',
            'created_at': '2026-10-28T10:00:00+00:00',
          },
        ]),
      );

      final request = (await db.query('void_requests')).single;
      expect(request['requested_by'], 'user-1');
      expect(request['reason'], 'Customer left');
    });
  });

  group('CloudSyncPuller', () {
    test(
      'pages one table at a time and remembers a cursor per table',
      () async {
        final backend = PagingBackend({
          'users': [
            cloudUser(id: 'user-1', username: '0700000001'),
            cloudUser(id: 'user-2', username: '0700000002'),
            cloudUser(id: 'user-3', username: '0700000003'),
          ],
          'sales': [cloudSale()],
        });
        final puller = CloudSyncPuller(backend: backend, db: db);

        final first = await puller.pullNow(pageSize: 2);

        expect(first.users, 3);
        // Every call asked for exactly one table.
        expect(backend.requestedTables.every((t) => t!.length == 1), isTrue);
        expect(
          await db.query('users'),
          hasLength(3),
          reason: 'a short page must still be drained to the end',
        );

        final stored = await db.query(
          'settings',
          where: 'key = ?',
          whereArgs: [CloudSyncPuller.cursorKeyFor('users')],
        );
        expect(stored, hasLength(1));
        expect(backend.pullCalls, greaterThan(1));

        // Second run resumes from the stored cursor: nothing new to apply.
        final second = await puller.pullNow(pageSize: 2);
        expect(second.users, 0);
        expect(await db.query('users'), hasLength(3));
      },
    );

    test('does nothing when the backend is not configured', () async {
      final puller = CloudSyncPuller(backend: const NoopSyncBackend(), db: db);
      expect((await puller.pullNow()).isEmpty, isTrue);
    });

    test('waits for a backlogged parent table before its children', () async {
      // More accounts than one run may page through: the walk has to stop
      // instead of reaching sales with the parent table half-delivered, where
      // every line item would be refused for a missing sale.
      final users = [
        for (var i = 0; i < CloudSyncPuller.maxPagesPerRun + 1; i++)
          cloudUser(id: 'u$i', username: '07000000$i'),
      ];
      final backend = PagingBackend({
        'users': users,
        'sales': [cloudSale()],
      });
      final puller = CloudSyncPuller(backend: backend, db: db);

      await puller.pullNow(pageSize: 1);

      expect(
        backend.requestedTables.every((t) => t!.single == 'users'),
        isTrue,
        reason: 'sales must not be asked for while users is incomplete',
      );
      expect(await db.query('sales'), isEmpty);

      // The next run finishes the accounts and then reaches the children.
      await puller.pullNow(pageSize: 1);
      expect(
        await db.query('users', where: 'cloud_pw_hash IS NOT NULL'),
        hasLength(users.length),
      );
      expect(await db.query('sales'), hasLength(1));
    });

    test(
      'round-trips a multi-key {received_at, k} cursor unchanged',
      () async {
        // product_images / stocktake_lines page by (received_at, keys) and
        // the server emits {received_at, k:{…}} — the puller must store and
        // resend it opaquely, never flattening it to {received_at, id}.
        // product_images orphan-stops without its product, so seed p-1.
        final now = DateTime.now().toIso8601String();
        await db.insert('products', {
          'id': 'p-1',
          'name': 'Sugar',
          'code': 'SUGAR',
          'category': null,
          'unit': 'Kg',
          'selling_price_minor_units': 5000,
          'bought_price_minor_units': 3000,
          'is_active': 1,
          'created_at': now,
          'updated_at': now,
        });
        final image = {
          'product_id': 'p-1',
          'image_id': 'img-1',
          'sort_order': 0,
          'image_data': base64Encode([1, 2, 3]),
          'created_at': '2026-12-01T00:00:00+00:00',
          'updated_at': '2026-12-01T00:00:00+00:00',
          'deleted_at': null,
        };
        final backend = _KeysetCursorBackend(
          onPull: (cursor, table) {
            if (table != 'product_images') return SyncPullResult.empty();
            if (cursor == null) {
              return SyncPullResult(
                changes: {table: [image]},
                nextCursor: const {
                  'received_at': '2026-12-01T00:00:01+00:00',
                  'k': {'product_id': 'p-1', 'image_id': 'img-1'},
                },
                hasMore: true,
              );
            }
            return const SyncPullResult.empty();
          },
        );
        final puller = CloudSyncPuller(backend: backend, db: db);

        await puller.pullNow();

        final imageCalls = backend.callsFor('product_images');
        expect(imageCalls, hasLength(2));
        expect(
          imageCalls[1],
          {
            'received_at': '2026-12-01T00:00:01+00:00',
            'k': {'product_id': 'p-1', 'image_id': 'img-1'},
          },
          reason: 'the second page must resend the k cursor verbatim',
        );

        // The stored cursor survives a restart: the next run's first
        // product_images call carries the same opaque object back.
        await puller.pullNow();
        expect(
          backend.callsFor('product_images').last,
          {
            'received_at': '2026-12-01T00:00:01+00:00',
            'k': {'product_id': 'p-1', 'image_id': 'img-1'},
          },
        );
      },
    );

    test('keeps every bank of a sale, and swaps in the ids of an edit',
        () async {
      Map<String, dynamic> bank(String id, String name, int amount) => {
        'id': id,
        'sale_id': 'sale-1',
        'method': 'BANK',
        'bank_name': name,
        'amount_minor_units': amount,
        'created_at': '2026-12-01T00:00:00+00:00',
      };
      final cloud = <Map<String, dynamic>>[];
      final puller = CloudSyncPuller(
        backend: PagingBackend({
          'users': [cloudUser(id: 'user-1')],
          'shifts': [cloudShift(id: 'shift-1', status: 'OPEN')],
          'sales': [
            {
              ...cloudSale(id: 'sale-1', shiftId: 'shift-1'),
              'payment_method': 'BANK',
              'total_minor_units': 1000,
              'amount_paid_minor_units': 1000,
            },
          ],
          'sale_payments': cloud,
        }),
        db: db,
      );
      Future<List<Object?>> pull(List<Map<String, dynamic>> payments) async {
        cloud.addAll(payments);
        await puller.pullNow();
        return [
          for (final p in await db.query('sale_payments', orderBy: 'id'))
            p['id'],
        ];
      }

      // One bank, then the other: a page can end between them.
      expect(await pull([bank('a', 'CBE', 400)]), ['a']);
      expect(await pull([bank('b', 'Awash', 600)]), ['a', 'b']);
      // The same payments under new ids.
      expect(
        await pull([bank('c', 'CBE', 400), bank('d', 'Awash', 600)]),
        ['c', 'd'],
      );
      // The sale moved to one other bank.
      expect(await pull([bank('e', 'Dashen', 1000)]), ['e']);
    });

    test(
      'pulls customers and sale payments in dependency order',
      () async {
        final backend = PagingBackend({
          'users': [cloudUser(id: 'user-1')],
          'shifts': [cloudShift(id: 'shift-1', status: 'OPEN')],
          'pos_customers': [
            {
              'id': 'cp-1',
              'name': 'Asha Trader',
              'phone': '0700000009',
              'notes': null,
              'created_at': '2026-12-01T00:00:00+00:00',
              'updated_at': '2026-12-01T00:00:00+00:00',
              'deleted_at': null,
            },
          ],
          'sales': [
            {
              ...cloudSale(id: 'sale-1', shiftId: 'shift-1'),
              'payment_method': 'MIXED',
              'total_minor_units': 1000,
              'amount_paid_minor_units': 1000,
            },
          ],
          'sale_payments': [
            {
              'id': 'sp-cash',
              'sale_id': 'sale-1',
              'method': 'CASH',
              'amount_minor_units': 200,
              'created_at': '2026-12-01T00:00:00+00:00',
            },
            {
              'id': 'sp-bank',
              'sale_id': 'sale-1',
              'method': 'BANK',
              'amount_minor_units': 300,
              'created_at': '2026-12-01T00:00:00+00:00',
            },
            {
              'id': 'sp-loan',
              'sale_id': 'sale-1',
              'method': 'LOAN',
              'amount_minor_units': 500,
              'created_at': '2026-12-01T00:00:00+00:00',
            },
          ],

        });
        final puller = CloudSyncPuller(backend: backend, db: db);

        await puller.pullNow();

        // Dependency order: the customer directory before sales, the tender
        // rows after the sale's lines, the repayment ledger after
        // cash_movements.
        final order = backend.requestedTables.map((t) => t!.single).toList();
        int idx(String table) => order.indexOf(table);
        expect(idx('pos_customers'), lessThan(idx('sales')));
        expect(idx('sale_payments'), greaterThan(idx('sale_items')));

        // All three landed locally.
        // Plus the seeded Berari row.
        expect(
          await db.query('pos_customers', where: "id NOT IN ('walk-in', 'giveaway')"),
          hasLength(1),
        );
        expect(await db.query('sale_payments'), hasLength(3));

        // Loan counts as a sale and never as drawer money.
        final shiftRow = (await db.query(
          'shifts',
          where: 'id = ?',
          whereArgs: ['shift-1'],
        )).single;
        final summary = await SqfliteShiftRepository(db).getShiftSummary(
          Shift.fromMap(shiftRow),
        );
        expect(summary['cash_sales'], 200);
        expect(summary['bank_sales'], 300);
        expect(summary['voids'], 0);
      },
    );
  });

  group('SyncService', () {
    test('pulls even when the outbox is empty', () async {
      final backend = PagingBackend({
        'users': [cloudUser()],
      });
      final service = SyncService(
        SqfliteSyncOutboxRepository(db),
        backend,
        puller: CloudSyncPuller(backend: backend, db: db),
      );

      final result = await service.syncNow();

      expect(result.pushed, 0);
      expect(result.applied, greaterThan(0));
      expect(await db.query('users'), hasLength(1));
    });

    test('reports no backend instead of pretending to sync', () async {
      final service = SyncService(
        SqfliteSyncOutboxRepository(db),
        const NoopSyncBackend(),
      );
      expect((await service.syncNow()).skipped, isTrue);
    });
  });
}
