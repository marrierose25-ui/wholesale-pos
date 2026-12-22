import 'package:flutter_test/flutter_test.dart';
import 'package:pos_core/pos_core.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Database db;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    // Round 5 B1: a new database queues its Berari row; start empty.
    await db.delete('sync_outbox');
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
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'is_active': 1,
      'permissions': '["pos"]',
      'is_demo': 0,
      'created_at': now,
    });
  });

  tearDown(() async => db.close());

  test('owner saves the profile and queues one shop_profile outbox row', () async {
    final repo = SqfliteShopProfileRepository(db);
    expect(await repo.get(), isNull);
    await repo.save(
      ShopProfile(
        name: '  Abebe Shop ',
        phone: '+251911000111',
        address: '',
        tin: '0012345',
        footerNote: 'Thank you',
        updatedAt: DateTime.now(),
      ),
      userId: 'owner-1',
    );
    final saved = await repo.get();
    expect(saved, isNotNull);
    expect(saved!.name, 'Abebe Shop');
    expect(saved.address, isNull);
    expect(saved.tin, '0012345');
    expect(saved.updatedBy, 'owner-1');

    final outbox = await db.query(
      'sync_outbox',
      where: "entity_type = 'shop_profile'",
    );
    expect(outbox, hasLength(1));
    expect(outbox.single['entity_id'], 'shop');
    expect(outbox.single['payload'] as String, contains('"shop_profile"'));
  });

  test('non-owner save is refused and writes nothing', () async {
    final repo = SqfliteShopProfileRepository(db);
    await expectLater(
      repo.save(
        ShopProfile(name: 'Nope', updatedAt: DateTime.now()),
        userId: 'cashier-1',
      ),
      throwsA(isA<Exception>()),
    );
    expect(await repo.get(), isNull);
    expect(await db.query('sync_outbox'), isEmpty);
  });
}
