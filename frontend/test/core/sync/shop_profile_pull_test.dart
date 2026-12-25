import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'is_active': 1,
      'permissions': '[]',
      'is_demo': 0,
      'created_at': now,
    });
  });

  tearDown(() async => db.close());

  Map<String, Object?> profileRow({String? name, String updatedAt = '2026-12-10T10:00:00+00:00'}) => {
    'id': 'shop',
    'name': name ?? 'Abebe Shop',
    'phone': '+251911000111',
    'address': 'Addis Ababa',
    'tin': '0012345',
    'footer_note': 'Thank you',
    'logo_base64': null,
    'updated_at': updatedAt,
    'updated_by': 'owner-1',
  };

  test('pull applies the shop_profile row', () async {
    final report = await SyncPullApplier(db).apply(
      SyncPullResult(changes: {'shop_profile': [profileRow()]}),
    );
    expect(report.shopProfile, 1);
    final row = (await db.query('shop_profile')).single;
    expect(row['id'], 'shop');
    expect(row['name'], 'Abebe Shop');
    expect(row['tin'], '0012345');
  });

  test('the last server row wins, but not over an unsent change', () async {
    final applier = SyncPullApplier(db);
    await applier.apply(
      SyncPullResult(changes: {'shop_profile': [profileRow(name: 'Old')]}),
    );
    await applier.apply(
      SyncPullResult(
        changes: {
          'shop_profile': [
            profileRow(name: 'New', updatedAt: '2026-12-11T10:00:00+00:00'),
          ],
        },
      ),
    );
    expect((await db.query('shop_profile')).single['name'], 'New');
    await applier.apply(
      SyncPullResult(
        changes: {
          'shop_profile': [
            // From a device whose clock is behind: it still counts.
            profileRow(name: 'Last', updatedAt: '2026-12-09T10:00:00+00:00'),
          ],
        },
      ),
    );
    expect((await db.query('shop_profile')).single['name'], 'Last');
    await db.insert('sync_outbox', {
      'id': 'unsent',
      'entity_type': 'shop_profile',
      'entity_id': 'shop',
      'operation': 'UPSERT',
      'payload': '{}',
      'created_at': '2026-12-12T09:00:00.000',
    });
    await applier.apply(
      SyncPullResult(
        changes: {
          'shop_profile': [profileRow(name: 'Other')],
        },
      ),
    );
    expect((await db.query('shop_profile')).single['name'], 'Last');
  });
}
