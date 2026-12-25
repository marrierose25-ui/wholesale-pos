import 'package:flutter_test/flutter_test.dart';
import 'package:pos_contracts/pos_contracts.dart';
import 'package:pos_local_engine/pos_local_engine.dart';
import 'package:sqflite/sqflite.dart';

/// Round 5 C3: faktur cities (owner adds/renames/deletes, one city per
/// faktur customer; a customer can be moved).
void main() {
  late Database db;
  late SqfliteBulkOrderRepository bulk;

  setUp(() async {
    db = await LocalDatabase.openInMemory();
    bulk = SqfliteBulkOrderRepository(db);
    final now = DateTime.now().toIso8601String();
    await db.insert('users', {
      'id': 'owner-1',
      'username': 'owner',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'OWNER',
      'created_at': now,
    });
    await db.insert('users', {
      'id': 'cashier-1',
      'username': 'cashier',
      'password_hash': 'x',
      'salt': 'x',
      'role': 'CASHIER',
      'permissions': '["bulk_orders"]',
      'created_at': now,
    });
    await db.insert('pos_customers', {
      'id': 'c-1',
      'name': 'Almaz',
      'created_at': now,
      'updated_at': now,
    });
  });

  tearDown(() async => db.close());

  Future<String> cityOutboxCount() async {
    final rows = await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [SyncEntities.fakturCity],
    );
    return '${rows.length}';
  }

  test('owner creates, renames, refuses duplicates, cashier refused', () async {
    final city = await bulk.saveCity(name: ' Jigjiga ', userId: 'owner-1');
    expect(city.name, 'Jigjiga');
    expect(await bulk.listCities(), hasLength(1));
    expect(await cityOutboxCount(), '1');
    final out = await db.query(
      'sync_outbox',
      where: 'entity_type = ?',
      whereArgs: [SyncEntities.fakturCity],
    );
    expect((out.first['payload'] as String).contains('"faktur_city"'), isTrue);

    final renamed = await bulk.saveCity(
      id: city.id,
      name: 'Dire Dawa',
      userId: 'owner-1',
    );
    expect(renamed.name, 'Dire Dawa');
    expect((await bulk.listCities()).single.name, 'Dire Dawa');
    expect(await cityOutboxCount(), '2');

    await expectLater(
      bulk.saveCity(name: 'dire dawa', userId: 'owner-1'),
      throwsA(isA<Exception>().having(
        (e) => e.toString(),
        'message',
        contains('A city with this name already exists.'),
      )),
    );
    await expectLater(
      bulk.saveCity(name: 'Harar', userId: 'cashier-1'),
      throwsA(isA<Exception>()),
    );
  });

  test('delete refused while a customer is in the city; move then delete',
      () async {
    final jigjiga = await bulk.saveCity(name: 'Jigjiga', userId: 'owner-1');
    final harar = await bulk.saveCity(name: 'Harar', userId: 'owner-1');
    await bulk.addBulkCustomer(
      'c-1',
      cityId: jigjiga.id,
      userId: 'owner-1',
    );
    final customers = await bulk.listBulkCustomers();
    expect(customers.single.cityId, jigjiga.id);

    await expectLater(
      bulk.deleteCity(jigjiga.id, userId: 'owner-1'),
      throwsA(isA<Exception>().having(
        (e) => e.toString(),
        'message',
        contains("Move this city's customers first."),
      )),
    );

    await bulk.moveBulkCustomer('c-1', cityId: harar.id, userId: 'owner-1');
    expect((await bulk.listBulkCustomers()).single.cityId, harar.id);
    await bulk.deleteCity(jigjiga.id, userId: 'owner-1');
    expect((await bulk.listCities()).single.name, 'Harar');

    // A deleted customer cannot be moved, so it does not hold the city.
    await db.update('pos_customers', {
      'deleted_at': DateTime.now().toIso8601String(),
    }, where: "id = 'c-1'");
    await bulk.deleteCity(harar.id, userId: 'owner-1');
    expect(await bulk.listCities(), isEmpty);
  });

  test('addBulkCustomer refuses walk-in and unknown cities', () async {
    final city = await bulk.saveCity(name: 'Jigjiga', userId: 'owner-1');
    await expectLater(
      bulk.addBulkCustomer('walk-in', cityId: city.id, userId: 'owner-1'),
      throwsA(isA<Exception>().having(
        (e) => e.toString(),
        'message',
        contains('Berari cannot be on the faktur list.'),
      )),
    );
    await expectLater(
      bulk.addBulkCustomer('c-1', cityId: 'nope', userId: 'owner-1'),
      throwsA(isA<Exception>().having(
        (e) => e.toString(),
        'message',
        contains('Choose a city.'),
      )),
    );
  });
}
